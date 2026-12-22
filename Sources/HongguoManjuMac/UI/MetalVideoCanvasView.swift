import AppKit
import Metal
import MetalKit
import SwiftUI

/// Direct Apple Silicon Metal (`MTKView`) canvas rendering 100% UNCOMPRESSED `RGBA8888` frames
/// straight from shared memory (`mmap`) with ZERO H.264 blur, GPU rotation, and smart 16:9 full-screen pillar cropping!
final class MetalFrameRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private let textureLock = NSLock()

    private var sharedMmapBuffer: MTLBuffer?
    private var texture: MTLTexture?
    private var isAttached: Bool = false
    private var usingZeroCopyTexture: Bool = false
    private var lastCommandBuffer: MTLCommandBuffer?
    private var drawPending: Bool = false
    private var texWidth: Int = 0
    private var texHeight: Int = 0

    /// Android display rotation reported by SurfaceFlinger (`0`, `1` = 90° CCW, `2` = 180°, `3` = 270° CCW)
    private var _androidRotation: Int = 0
    var androidRotation: Int {
        get { textureLock.withLock { _androidRotation } }
        set { textureLock.withLock { _androidRotation = newValue } }
    }
    /// Whether the view is currently in macOS Full Screen with 16:10 full-bleed fill enabled
    var fillEntireScreen: Bool = false
    /// When landscape on an 18:9 canvas (2160×1080), crops the empty 120px left/right margins to exact 16:9 (1920×1080)!
    var autoCropLandscapeTo169: Bool = true

    weak var mtkView: MTKView?

    private struct Uniforms {
        var scaleX: Float
        var scaleY: Float
        var uvMinX: Float
        var uvMaxX: Float
        var uvMinY: Float
        var uvMaxY: Float
        var rotationMode: Int32 // 0 = 0°, 1 = 90° CW (for Android ROTATION_90), 2 = 180°, 3 = 270° CW
        var pad: Int32
    }

    override init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            fatalError("Apple Silicon Metal device unavailable")
        }
        self.device = dev
        self.commandQueue = queue

        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float scaleX;
            float scaleY;
            float uvMinX;
            float uvMaxX;
            float uvMinY;
            float uvMaxY;
            int rotationMode;
            int pad;
        };

        struct VertexOut {
            float4 position [[position]];
            float2 uv;
        };

        vertex VertexOut hg_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
            const float2 pos[4] = {
                float2(-1.0, -1.0),
                float2( 1.0, -1.0),
                float2(-1.0,  1.0),
                float2( 1.0,  1.0)
            };
            // Logical screen UV (0,0 = top-left, 1,1 = bottom-right)
            const float2 baseUV[4] = {
                float2(0.0, 1.0),
                float2(1.0, 1.0),
                float2(0.0, 0.0),
                float2(1.0, 0.0)
            };

            VertexOut out;
            out.position = float4(pos[vid].x * u.scaleX, pos[vid].y * u.scaleY, 0.0, 1.0);

            // Apply active logical crop (e.g. 16:9 crop inside 18:9 landscape)
            float2 logicalUV = float2(
                mix(u.uvMinX, u.uvMaxX, baseUV[vid].x),
                mix(u.uvMinY, u.uvMaxY, baseUV[vid].y)
            );

            // Map logical upright UV back into raw physical panel texture UV (verified against live MMAP RGBA8888)
            float2 texUV = logicalUV;
            if (u.rotationMode == 1) {
                // Android ROTATION_90: logical upright (0,0)=top-left lives at raw panel (1,0)=top-right
                texUV = float2(1.0 - logicalUV.y, logicalUV.x);
            } else if (u.rotationMode == 2) {
                texUV = float2(1.0 - logicalUV.x, 1.0 - logicalUV.y);
            } else if (u.rotationMode == 3) {
                // Android ROTATION_270: logical upright (0,0)=top-left lives at raw panel (0,1)=bottom-left
                texUV = float2(logicalUV.y, 1.0 - logicalUV.x);
            }
            out.uv = texUV;
            return out;
        }

        fragment float4 hg_fragment(VertexOut in [[stage_in]],
                                    texture2d<float> tex [[texture(0)]],
                                    sampler samp [[sampler(0)]]) {
            return tex.sample(samp, in.uv);
        }
        """

        let library = try! dev.makeLibrary(source: shaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "hg_vertex")
        desc.fragmentFunction = library.makeFunction(name: "hg_fragment")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.pipelineState = try! dev.makeRenderPipelineState(descriptor: desc)

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        self.samplerState = dev.makeSamplerState(descriptor: sampDesc)!

        super.init()
    }

    func configure(view: MTKView) {
        self.mtkView = view
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = self
    }

    /// Binds Apple Silicon Unified Memory directly onto QEMU's shared `mmap` framebuffer with ZERO copy (`0.00ms` upload!).
    func attachZeroCopyMmap(pointer: UnsafeMutableRawPointer, length: Int) {
        let buf = device.makeBuffer(bytesNoCopy: pointer, length: length, options: .storageModeShared, deallocator: nil)
        textureLock.withLock {
            self.sharedMmapBuffer = buf
            self.texture = nil
            self.isAttached = true
            self.usingZeroCopyTexture = false
            self.texWidth = 0
            self.texHeight = 0
        }
    }

    /// Safely releases zero-copy Metal textures and waits for any in-flight GPU frame BEFORE `munmap()`.
    func detachZeroCopyMmap() {
        let inflight: MTLCommandBuffer? = textureLock.withLock {
            self.isAttached = false
            self.texture = nil
            self.sharedMmapBuffer = nil
            self.usingZeroCopyTexture = false
            self.texWidth = 0
            self.texHeight = 0
            let cb = self.lastCommandBuffer
            self.lastCommandBuffer = nil
            return cb
        }
        inflight?.waitUntilCompleted()
    }

    /// Called on background gRPC thread whenever a new uncompressed RGBA8888 frame lands in shared `mmap`.
    /// On Apple Silicon unified memory, performs ZERO CPU `memcpy` — GPU samples directly from shared RAM!
    func uploadFrame(_ frame: MmapVideoFrame) {
        var needsSchedule = false
        textureLock.withLock {
            guard isAttached else { return }
            let needsRebuild = (texture == nil || texWidth != frame.width || texHeight != frame.height)
            if needsRebuild {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba8Unorm,
                    width: frame.width,
                    height: frame.height,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared

                let bytesPerRow = frame.width * 4
                let minAlign = device.minimumLinearTextureAlignment(for: .rgba8Unorm)
                if let buf = sharedMmapBuffer,
                   minAlign > 0,
                   bytesPerRow % minAlign == 0,
                   frame.byteCount <= buf.length,
                   let zeroCopyTex = buf.makeTexture(descriptor: desc, offset: 0, bytesPerRow: bytesPerRow) {
                    texture = zeroCopyTex
                    usingZeroCopyTexture = true
                } else {
                    texture = device.makeTexture(descriptor: desc)
                    usingZeroCopyTexture = false
                }
                texWidth = frame.width
                texHeight = frame.height
            }

            // Fallback path only if alignment prevented zero-copy texture binding
            if !usingZeroCopyTexture, let tex = texture {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, frame.width, frame.height),
                    mipmapLevel: 0,
                    withBytes: frame.bytes,
                    bytesPerRow: frame.width * 4
                )
            }

            if !drawPending {
                drawPending = true
                needsSchedule = true
            }
        }

        if needsSchedule {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.textureLock.withLock { self.drawPending = false }
                if let view = self.mtkView, !view.isHidden, view.window?.isVisible == true {
                    view.setNeedsDisplay(view.bounds)
                }
            }
        }
    }

    /// Computes exact logical display dimensions & UV crop window so BOTH rendering and hardware touch stay 100% aligned!
    func activeDisplayGeometry(viewBounds: CGRect) -> (
        rawWidth: Int,
        rawHeight: Int,
        logicalWidth: Int,
        logicalHeight: Int,
        uvMinX: CGFloat,
        uvMaxX: CGFloat,
        uvMinY: CGFloat,
        uvMaxY: CGFloat,
        drawRect: CGRect,
        rotationMode: Int32
    ) {
        textureLock.lock()
        let rawW = texWidth > 0 ? texWidth : 900
        let rawH = texHeight > 0 ? texHeight : 1800
        let rot = _androidRotation
        textureLock.unlock()

        // If raw buffer is already rotated (rawW > rawH), no GPU rotation needed;
        // if raw buffer is still portrait panel while Android rotated 90/270, GPU rotates it upright!
        let rotMode: Int32
        let logicalW: Int
        let logicalH: Int
        if rawW < rawH && (rot == 1 || rot == 3) {
            rotMode = Int32(rot)
            logicalW = rawH
            logicalH = rawW
        } else {
            rotMode = 0
            logicalW = rawW
            logicalH = rawH
        }

        // Smart 16:9 pillar crop in landscape: on 2160×1080 (18:9), Hongguo plays 16:9 video in center 1920×1080!
        var uvMinX: CGFloat = 0
        var uvMaxX: CGFloat = 1
        let uvMinY: CGFloat = 0
        let uvMaxY: CGFloat = 1

        let logicalAspect = CGFloat(logicalW) / CGFloat(logicalH)
        let isLandscape = logicalW > logicalH
        if isLandscape && autoCropLandscapeTo169 && logicalAspect > 1.82 {
            let target169Width = CGFloat(logicalH) * (16.0 / 9.0)
            let visibleFraction = min(1.0, target169Width / CGFloat(logicalW))
            let margin = (1.0 - visibleFraction) / 2.0
            uvMinX = margin
            uvMaxX = 1.0 - margin
        }

        let croppedAspect = (CGFloat(logicalW) * (uvMaxX - uvMinX)) / (CGFloat(logicalH) * (uvMaxY - uvMinY))
        let viewW = max(viewBounds.width, 1)
        let viewH = max(viewBounds.height, 1)
        let viewAspect = viewW / viewH

        let drawRect: CGRect
        if fillEntireScreen {
            if viewAspect > croppedAspect {
                let w = viewW
                let h = w / croppedAspect
                drawRect = CGRect(x: 0, y: (viewH - h) / 2, width: w, height: h)
            } else {
                let h = viewH
                let w = h * croppedAspect
                drawRect = CGRect(x: (viewW - w) / 2, y: 0, width: w, height: h)
            }
        } else {
            if viewAspect > croppedAspect {
                let h = viewH
                let w = h * croppedAspect
                drawRect = CGRect(x: (viewW - w) / 2, y: 0, width: w, height: h)
            } else {
                let w = viewW
                let h = w / croppedAspect
                drawRect = CGRect(x: 0, y: (viewH - h) / 2, width: w, height: h)
            }
        }

        return (rawW, rawH, logicalW, logicalH, uvMinX, uvMaxX, uvMinY, uvMaxY, drawRect, rotMode)
    }

    /// Maps normalized logical upright coordinates `(u, v) in [0,1]` to physical unrotated panel pixels `(px, py)`
    /// using the EXACT SAME inverse transform as `hg_vertex`!
    func panelPoint(fromLogicalU u: CGFloat, v: CGFloat) -> (x: Int, y: Int) {
        let (rawW, rawH, rot) = textureLock.withLock {
            (texWidth > 0 ? texWidth : 900, texHeight > 0 ? texHeight : 1800, _androidRotation)
        }

        let cu = max(0, min(1, u))
        let cv = max(0, min(1, v))
        let texU: CGFloat
        let texV: CGFloat
        switch (rawW < rawH ? rot : 0) {
        case 1:
            texU = 1.0 - cv
            texV = cu
        case 2:
            texU = 1.0 - cu
            texV = 1.0 - cv
        case 3:
            texU = cv
            texV = 1.0 - cu
        default:
            texU = cu
            texV = cv
        }
        return (
            x: max(0, min(rawW - 1, Int(texU * CGFloat(rawW)))),
            y: max(0, min(rawH - 1, Int(texV * CGFloat(rawH))))
        )
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let tex: MTLTexture? = textureLock.withLock { texture }

        guard let tex,
              let drawable = view.currentDrawable,
              let passDesc = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        let geom = activeDisplayGeometry(viewBounds: view.bounds)
        let scaleX = Float(geom.drawRect.width / max(view.bounds.width, 1))
        let scaleY = Float(geom.drawRect.height / max(view.bounds.height, 1))

        var uniforms = Uniforms(
            scaleX: scaleX,
            scaleY: scaleY,
            uvMinX: Float(geom.uvMinX),
            uvMaxX: Float(geom.uvMaxX),
            uvMinY: Float(geom.uvMinY),
            uvMaxY: Float(geom.uvMaxY),
            rotationMode: geom.rotationMode,
            pad: 0
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.size, index: 0)
        encoder.setFragmentTexture(tex, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        cmdBuf.present(drawable)
        textureLock.withLock { self.lastCommandBuffer = cmdBuf }
        cmdBuf.commit()
    }
}

struct MetalVideoCanvasView: NSViewRepresentable {
    let renderer: MetalFrameRenderer
    let videoClient: MetalMmapVideoClient
    let controlClient: ScrcpyAudioControlClient
    let androidRotation: Int
    let fillMode: Bool
    let autoCropLandscape: Bool
    let onSmartBack: () -> Void
    let onToggleFullScreen: () -> Void
    let onToggleAlwaysOnTop: () -> Void
    let onToggleFillMode: () -> Void
    let onPointerActivity: () -> Void

    func makeNSView(context: Context) -> InteractiveMetalView {
        let view = InteractiveMetalView(frame: .zero, device: nil)
        renderer.configure(view: view)
        applyProps(to: view)
        return view
    }

    func updateNSView(_ nsView: InteractiveMetalView, context: Context) {
        applyProps(to: nsView)
        nsView.setNeedsDisplay(nsView.bounds)
    }

    private func applyProps(to view: InteractiveMetalView) {
        renderer.androidRotation = androidRotation
        renderer.fillEntireScreen = fillMode
        renderer.autoCropLandscapeTo169 = autoCropLandscape
        view.frameRenderer = renderer
        view.videoClient = videoClient
        view.controlClient = controlClient
        view.onSmartBack = onSmartBack
        view.onToggleFullScreen = onToggleFullScreen
        view.onToggleAlwaysOnTop = onToggleAlwaysOnTop
        view.onToggleFillMode = onToggleFillMode
        view.onPointerActivity = onPointerActivity
    }
}

final class InteractiveMetalView: MTKView {
    weak var frameRenderer: MetalFrameRenderer?
    weak var videoClient: MetalMmapVideoClient?
    weak var controlClient: ScrcpyAudioControlClient?
    var onSmartBack: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onToggleAlwaysOnTop: (() -> Void)?
    var onToggleFillMode: (() -> Void)?
    var onPointerActivity: (() -> Void)?

    private var isMouseDragging = false
    private var isTrackpadSwiping = false
    private var trackpadU: CGFloat = 0.5
    private var trackpadV: CGFloat = 0.5
    private var lastWheelSwipeTime: TimeInterval = 0
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerActivity?()
    }

    /// Maps window coordinates to logical upright `(u, v)` in `[0,1]` using the EXACT same Metal geometry & UV crop!
    private func logicalUV(from windowPoint: NSPoint) -> (u: CGFloat, v: CGFloat)? {
        guard let renderer = frameRenderer else { return nil }
        let local = convert(windowPoint, from: nil)
        let geom = renderer.activeDisplayGeometry(viewBounds: bounds)
        guard geom.drawRect.width > 1, geom.drawRect.height > 1 else { return nil }

        let normX = (local.x - geom.drawRect.minX) / geom.drawRect.width
        let normY = 1.0 - ((local.y - geom.drawRect.minY) / geom.drawRect.height)
        guard normX >= -0.02, normX <= 1.02, normY >= -0.02, normY <= 1.02 else { return nil }

        let u = geom.uvMinX + max(0, min(1, normX)) * (geom.uvMaxX - geom.uvMinX)
        let v = geom.uvMinY + max(0, min(1, normY)) * (geom.uvMaxY - geom.uvMinY)
        return (u, v)
    }

    private func panelPoint(from windowPoint: NSPoint) -> (x: Int, y: Int)? {
        guard let renderer = frameRenderer, let uv = logicalUV(from: windowPoint) else { return nil }
        return renderer.panelPoint(fromLogicalU: uv.u, v: uv.v)
    }

    func sendHardwareSwipe(fromV: CGFloat, toV: CGFloat, durationMs: Int = 125) {
        guard let renderer = frameRenderer, let videoClient else { return }
        let steps = 9
        DispatchQueue.global(qos: .userInteractive).async {
            let start = renderer.panelPoint(fromLogicalU: 0.5, v: fromV)
            videoClient.sendPanelTouch(x: start.x, y: start.y, pressure: 512, identifier: 2)
            let stepUs = UInt32((durationMs * 1000) / steps)
            for s in 1...steps {
                usleep(stepUs)
                let t = CGFloat(s) / CGFloat(steps)
                let eased = 1.0 - (1.0 - t) * (1.0 - t)
                let v = fromV + (toV - fromV) * eased
                let pt = renderer.panelPoint(fromLogicalU: 0.5, v: v)
                videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 2)
            }
            let end = renderer.panelPoint(fromLogicalU: 0.5, v: toV)
            videoClient.sendPanelTouch(x: end.x, y: end.y, pressure: 0, identifier: 2)
        }
    }

    func sendHardwareTapCenter() {
        guard let renderer = frameRenderer, let videoClient else { return }
        DispatchQueue.global(qos: .userInteractive).async {
            let pt = renderer.panelPoint(fromLogicalU: 0.5, v: 0.5)
            videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 2)
            usleep(30_000)
            videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 2)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onPointerActivity?()
        guard let pt = panelPoint(from: event.locationInWindow) else { return }
        isMouseDragging = true
        videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 0)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isMouseDragging, let pt = panelPoint(from: event.locationInWindow) else { return }
        videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 0)
    }

    override func mouseUp(with event: NSEvent) {
        guard isMouseDragging else { return }
        isMouseDragging = false
        if let pt = panelPoint(from: event.locationInWindow) {
            videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 0)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onSmartBack?()
    }

    override func scrollWheel(with event: NSEvent) {
        guard let renderer = frameRenderer, let videoClient else { return }
        if !event.momentumPhase.isEmpty { return }

        if event.hasPreciseScrollingDeltas {
            let geom = renderer.activeDisplayGeometry(viewBounds: bounds)
            let du = (event.scrollingDeltaX * 2.6) / CGFloat(max(geom.logicalWidth, 1))
            let dv = (event.scrollingDeltaY * 3.2) / CGFloat(max(geom.logicalHeight, 1))

            switch event.phase {
            case .began:
                let startUV = logicalUV(from: event.locationInWindow) ?? (0.5, 0.5)
                trackpadU = startUV.u
                trackpadV = startUV.v
                isTrackpadSwiping = true
                let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
                videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 1)

            case .changed:
                if !isTrackpadSwiping {
                    let startUV = logicalUV(from: event.locationInWindow) ?? (0.5, 0.5)
                    trackpadU = startUV.u
                    trackpadV = startUV.v
                    isTrackpadSwiping = true
                    let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
                    videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 1)
                }
                trackpadU = max(0.01, min(0.99, trackpadU + du))
                trackpadV = max(0.01, min(0.99, trackpadV + dv))
                let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
                videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 1)

            case .ended, .cancelled:
                if isTrackpadSwiping {
                    let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
                    videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 1)
                    isTrackpadSwiping = false
                }
            default:
                break
            }
        } else {
            let now = Date().timeIntervalSinceReferenceDate
            guard now - lastWheelSwipeTime > 0.28, abs(event.scrollingDeltaY) > 0.1 else { return }
            lastWheelSwipeTime = now
            if event.scrollingDeltaY < 0 {
                sendHardwareSwipe(fromV: 0.78, toV: 0.22)
            } else {
                sendHardwareSwipe(fromV: 0.24, toV: 0.78)
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
                controlClient?.sendPasteClipboard(str)
            }
            return
        }
        if (mods == [.command, .control] && event.charactersIgnoringModifiers?.lowercased() == "f")
            || (mods == .command && (event.keyCode == 36 || event.keyCode == 76)) {
            onToggleFullScreen?()
            return
        }
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "t" {
            onToggleAlwaysOnTop?()
            return
        }
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "e" {
            onToggleFillMode?()
            return
        }
        if mods.contains(.command) {
            super.keyDown(with: event)
            return
        }

        switch event.keyCode {
        case 125: sendHardwareSwipe(fromV: 0.78, toV: 0.22)
        case 126: sendHardwareSwipe(fromV: 0.24, toV: 0.78)
        case 49: sendHardwareTapCenter()
        case 53: onSmartBack?()
        case 51: controlClient?.sendKeycode(67)
        case 36, 76: controlClient?.sendKeycode(66)
        default:
            if let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ $0.value >= 32 }) {
                controlClient?.sendText(chars)
            }
        }
    }
}
