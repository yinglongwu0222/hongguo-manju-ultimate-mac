import AppKit
import Metal
import MetalKit
import SwiftUI

/// Metal renderer for the emulator's single, continuously rewritten RGBA framebuffer.
/// Each upload snapshots one complete notification into reusable Metal-owned memory.
/// Only the newest pending frame is rendered, with at most two GPU commands in flight.
final class MetalFrameRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let pipelineStateBGR10: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private let superResolution: MetalSuperResolution?
    private let textureLock = NSLock()
    // nextDrawable may block for up to a second while AppKit reconfigures a
    // display. Never acquire a drawable on the event / input thread.
    private let presentationQueue = DispatchQueue(label: "dev.hongguomanju.present", qos: .userInteractive)
    private var drawQueued = false
    private var lastViewport = CGSize.zero
    private var lastSurface = CGSize.zero

    /// The emulator doesn't expose a fence to keep its next frame from overwriting
    /// the mmap while the display link or GPU still needs it. Never bind that memory
    /// directly. Use aligned, linear Metal buffers on Apple Silicon for fast copies.
    private final class FrameSlot {
        let texture: MTLTexture
        let buffer: MTLBuffer?
        let stride: Int
        var readers = 0

        init?(device: MTLDevice, width: Int, height: Int) {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false
            )
            desc.usage = .shaderRead
            desc.storageMode = .shared
            let row = width * 4
            let alignment = device.minimumLinearTextureAlignment(for: .rgba8Unorm)
            let multiple = max(1, alignment)
            stride = (row + multiple - 1) / multiple * multiple
            if let buffer = device.makeBuffer(length: height * stride, options: .storageModeShared),
               let texture = buffer.makeTexture(descriptor: desc, offset: 0, bytesPerRow: stride) {
                self.buffer = buffer
                self.texture = texture
            } else {
                guard let texture = device.makeTexture(descriptor: desc) else { return nil }
                self.buffer = nil
                self.texture = texture
            }
        }

        func copy(_ frame: MmapVideoFrame) {
            if let buffer {
                let row = frame.width * 4
                let pixels = buffer.contents()
                if row == stride {
                    memcpy(pixels, frame.bytes, frame.byteCount)
                } else {
                    for y in 0..<frame.height {
                        memcpy(pixels + y * stride, frame.bytes + y * row, row)
                    }
                }
            } else {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, frame.width, frame.height), mipmapLevel: 0,
                    withBytes: frame.bytes, bytesPerRow: frame.width * 4
                )
            }
        }
    }

    // uploadLock serializes upload and unmap only. The view and GPU completion
    // callbacks never wait for a frame copy. Acquire uploadLock before textureLock.
    private let uploadLock = NSLock()
    private var source: UnsafeRawPointer?
    private var sourceLength = 0
    private var slots: [FrameSlot] = []

    // Presentation state is accessed under textureLock.
    private var latest: FrameSlot?
    // Hold only a transient surface clear while the Android player rotates.
    // The latest image and its old orientation stay paired until the next live frame.
    private var transitionDeadline: CFTimeInterval = 0
    private var heldRotation: Int?
    private var deferredBlank: FrameSlot?
    private var generation: UInt64 = 0
    private var pending = false
    private var forceRedraw = false
    private var inFlight = 0
    private var presented = 0
    private var dropped = 0
    private var streamActive = false
    private var displayLinkIdlePaused = false
    private var lastActivityTime: CFTimeInterval = CACurrentMediaTime()
    private static let idlePauseDelay: CFTimeInterval = 1.0
    // Temporarily reveal the full 18:9 canvas when a right-edge drawer (e.g. 选集)
    // draws into the 16:9 margin, then return automatically to true fullscreen.
    private var sidePanelActive = false
    private var sidePanelOnStreak = 0
    private var sidePanelOffStreak = 0
    private var texWidth: Int { latest?.texture.width ?? 0 }
    private var texHeight: Int { latest?.texture.height ?? 0 }

    /// Counters reset on attach. Presented includes redraws. Dropped counts
    /// invalid frames, no free slot, frames superseded before a draw and GPU failures.
    func stats() -> (presented: Int, dropped: Int, width: Int, height: Int) {
        textureLock.withLock { (presented, dropped, texWidth, texHeight) }
    }

    /// Android display rotation reported by SurfaceFlinger (`0`, `1` = 90° CCW, `2` = 180°, `3` = 270° CCW)
    private var _androidRotation: Int = 0
    var androidRotation: Int {
        get { textureLock.withLock { _androidRotation } }
        set {
            textureLock.withLock {
                if _androidRotation != newValue {
                    if latest != nil, transitionDeadline > CACurrentMediaTime(), heldRotation == nil {
                        heldRotation = _androidRotation
                    }
                    _androidRotation = newValue
                    forceRedraw = true
                    wakeDisplayLinkLocked()
                }
            }
        }
    }

    private var _fillEntireScreen: Bool = false
    var fillEntireScreen: Bool {
        get { textureLock.withLock { _fillEntireScreen } }
        set {
            textureLock.withLock {
                if _fillEntireScreen != newValue {
                    _fillEntireScreen = newValue
                    forceRedraw = true
                    wakeDisplayLinkLocked()
                }
            }
        }
    }

    private var _autoCropLandscapeTo169: Bool = false
    var autoCropLandscapeTo169: Bool {
        get { textureLock.withLock { _autoCropLandscapeTo169 } }
        set {
            textureLock.withLock {
                if _autoCropLandscapeTo169 != newValue {
                    _autoCropLandscapeTo169 = newValue
                    forceRedraw = true
                    wakeDisplayLinkLocked()
                }
            }
        }
    }

    private var _sharpenStrength: Float = 0.65
    var sharpenStrength: Float {
        get { textureLock.withLock { _sharpenStrength } }
        set {
            textureLock.withLock {
                if abs(_sharpenStrength - newValue) > 0.001 {
                    _sharpenStrength = newValue
                    forceRedraw = true
                    wakeDisplayLinkLocked()
                }
            }
        }
    }

    weak var mtkView: MTKView?

    private struct Uniforms {
        var scaleX: Float
        var scaleY: Float
        var uvMinX: Float
        var uvMaxX: Float
        var uvMinY: Float
        var uvMaxY: Float
        var rotationMode: Int32
        var sharpenStrength: Float
        var pixelSpan: Float
        var offsetX: Float
        var offsetY: Float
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
            float sharpenStrength;
            float pixelSpan;
            float offsetX;
            float offsetY;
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
            const float2 baseUV[4] = {
                float2(0.0, 1.0),
                float2(1.0, 1.0),
                float2(0.0, 0.0),
                float2(1.0, 0.0)
            };

            VertexOut out;
            out.position = float4(pos[vid].x * u.scaleX + u.offsetX, pos[vid].y * u.scaleY + u.offsetY, 0.0, 1.0);

            float2 logicalUV = float2(
                mix(u.uvMinX, u.uvMaxX, baseUV[vid].x),
                mix(u.uvMinY, u.uvMaxY, baseUV[vid].y)
            );

            // Map logical upright UV back into raw physical panel texture UV (verified against live MMAP RGBA8888)
            float2 texUV = logicalUV;
            if (u.rotationMode == 1) {
                texUV = float2(1.0 - logicalUV.y, logicalUV.x);
            } else if (u.rotationMode == 2) {
                texUV = float2(1.0 - logicalUV.x, 1.0 - logicalUV.y);
            } else if (u.rotationMode == 3) {
                texUV = float2(logicalUV.y, 1.0 - logicalUV.x);
            }
            out.uv = texUV;
            return out;
        }

        // Catmull-Rom interpolation using nine bilinear taps.
        inline float3 sampleCatmullRomAR(texture2d<float> tex, sampler samp, float2 uv, float2 texSize, float2 invTexSize) {
            float2 samplePos = uv * texSize;
            float2 tc1 = floor(samplePos - 0.5) + 0.5;
            float2 f = samplePos - tc1;
            float2 f2 = f * f;
            float2 f3 = f2 * f;

            float2 w0 = f2 - 0.5 * (f3 + f);
            float2 w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
            float2 w3 = 0.5 * (f3 - f2);
            float2 w2 = 1.0 - w0 - w1 - w3;

            float2 w12 = w1 + w2;
            float2 offset12 = w2 / max(w12, float2(0.0001));

            float2 tc0 = (tc1 - 1.0) * invTexSize;
            float2 tc3 = (tc1 + 2.0) * invTexSize;
            float2 tc12 = (tc1 + offset12) * invTexSize;

            float3 c00 = tex.sample(samp, float2(tc0.x,  tc0.y)).rgb;
            float3 c10 = tex.sample(samp, float2(tc12.x, tc0.y)).rgb;
            float3 c20 = tex.sample(samp, float2(tc3.x,  tc0.y)).rgb;

            float3 c01 = tex.sample(samp, float2(tc0.x,  tc12.y)).rgb;
            float3 c11 = tex.sample(samp, float2(tc12.x, tc12.y)).rgb;
            float3 c21 = tex.sample(samp, float2(tc3.x,  tc12.y)).rgb;

            float3 c02 = tex.sample(samp, float2(tc0.x,  tc3.y)).rgb;
            float3 c12 = tex.sample(samp, float2(tc12.x, tc3.y)).rgb;
            float3 c22 = tex.sample(samp, float2(tc3.x,  tc3.y)).rgb;

            float3 row0 = c00 * w0.x + c10 * w12.x + c20 * w3.x;
            float3 row1 = c01 * w0.x + c11 * w12.x + c21 * w3.x;
            float3 row2 = c02 * w0.x + c12 * w12.x + c22 * w3.x;
            float3 bicubic = row0 * w0.y + row1 * w12.y + row2 * w3.y;

            // Bound excursions at subtitle and line-art edges.
            float3 lo = min(c11, min(min(c10, c12), min(c01, c21)));
            float3 hi = max(c11, max(max(c10, c12), max(c01, c21)));
            return clamp(bicubic, lo, hi);
        }

        // Integrate a source rectangle with up to four bilinear taps. At most four
        // texels per axis intersect a footprint between one and three texels.
        // Skip zero-weight taps (pair2 == 0) for bit-exact identical output with fewer texture reads.
        inline float3 sampleArea(texture2d<float> tex, sampler samp, float2 p, float2 texel, float span) {
            float2 start = p - 0.5 * span;
            float2 first = floor(start) + 0.5;
            float2 left = 1.0 - fract(start);
            float2 pair1 = min(left + 1.0, span);
            float2 pair2 = span - pair1;
            float2 a = (first + (pair1 - left) / pair1) * texel;
            float3 c00 = tex.sample(samp, a).rgb;
            if (pair2.x <= 0.0 && pair2.y <= 0.0) { return c00; }
            float2 b = (first + 2.0 + max(pair2 - 1.0, 0.0) / max(pair2, 1.0)) * texel;
            float2 t = pair2 / span;
            if (pair2.y <= 0.0) {
                return mix(c00, tex.sample(samp, float2(b.x, a.y)).rgb, t.x);
            }
            if (pair2.x <= 0.0) {
                return mix(c00, tex.sample(samp, float2(a.x, b.y)).rgb, t.y);
            }
            float3 top = mix(c00, tex.sample(samp, float2(b.x, a.y)).rgb, t.x);
            float3 bottom = mix(tex.sample(samp, float2(a.x, b.y)).rgb, tex.sample(samp, b).rgb, t.x);
            return mix(top, bottom, t.y);
        }

        inline float3 reduceImage(texture2d<float> tex, sampler samp, float2 p, float2 texel, float span) {
            if (span <= 3.0) {
                return sampleArea(tex, samp, p, texel, span);
            }
            // Small windows on 1x displays can cover more than three source pixels.
            float2 d = float2(0.25, 0.25) * span;
            float halfSpan = min(3.0, 0.5 * span);
            return 0.25 * (
                sampleArea(tex, samp, p - d, texel, halfSpan) +
                sampleArea(tex, samp, p + d, texel, halfSpan) +
                sampleArea(tex, samp, p + float2(d.x, -d.y), texel, halfSpan) +
                sampleArea(tex, samp, p + float2(-d.x, d.y), texel, halfSpan));
        }

        inline float luma(float3 c) {
            return dot(c, float3(0.2126, 0.7152, 0.0722));
        }

        inline float neighborLuma(texture2d<float> tex, sampler samp, float2 uv) {
            return luma(tex.sample(samp, uv).rgb);
        }

        fragment float4 hg_fragment(VertexOut in [[stage_in]],
                                    constant Uniforms &u [[buffer(0)]],
                                    texture2d<float> tex [[texture(0)]],
                                    sampler samp [[sampler(0)]]) {
            float2 size = float2(tex.get_width(), tex.get_height());
            float2 texel = 1.0 / size;
            float span = u.pixelSpan;
            float3 c;
            if (span == 1.0) {
                c = tex.sample(samp, in.uv).rgb;
            } else if (span < 1.0) {
                c = sampleCatmullRomAR(tex, samp, in.uv, size, texel);
            } else {
                c = reduceImage(tex, samp, in.uv * size, texel, span);
                // Keep fine text crisp at the near-native end of a window resize.
                if (span < 1.45) {
                    c = mix(sampleCatmullRomAR(tex, samp, in.uv, size, texel),
                            c, smoothstep(1.0, 1.45, span));
                }
            }
            if (u.sharpenStrength <= 0.001) {
                return float4(c, 1.0);
            }

            // Work in luma with a single bounded offset for all three channels.
            // Avoid amplifying compression noise, tinting edges or adding halos.
            float2 d = max(span, 1.0) * texel;
            float n = neighborLuma(tex, samp, in.uv - float2(0.0, d.y));
            float s = neighborLuma(tex, samp, in.uv + float2(0.0, d.y));
            float w = neighborLuma(tex, samp, in.uv - float2(d.x, 0.0));
            float e = neighborLuma(tex, samp, in.uv + float2(d.x, 0.0));
            float y = luma(c);
            float lo = min(y, min(min(n, s), min(w, e)));
            float hi = max(y, max(max(n, s), max(w, e)));
            float contrast = hi - lo;
            float gain = smoothstep(0.012, 0.045, contrast) *
                         (1.35 - 0.95 * smoothstep(0.15, 0.6, contrast));
            float detail = y - 0.25 * (n + s + w + e);
            float lower = max(lo - y, -min(c.r, min(c.g, c.b)));
            float upper = min(hi - y, 1.0 - max(c.r, max(c.g, c.b)));
            float delta = clamp(detail * gain * u.sharpenStrength, lower, upper);
            return float4(c + delta, 1.0);
        }
        """

        let library = try! dev.makeLibrary(source: shaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "hg_vertex")
        desc.fragmentFunction = library.makeFunction(name: "hg_fragment")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.pipelineState = try! dev.makeRenderPipelineState(descriptor: desc)

        let desc10 = MTLRenderPipelineDescriptor()
        desc10.vertexFunction = library.makeFunction(name: "hg_vertex")
        desc10.fragmentFunction = library.makeFunction(name: "hg_fragment")
        desc10.colorAttachments[0].pixelFormat = .bgr10a2Unorm
        self.pipelineStateBGR10 = try! dev.makeRenderPipelineState(descriptor: desc10)

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        self.samplerState = dev.makeSamplerState(descriptor: sampDesc)!
        self.superResolution = MetalSuperResolution(device: dev)

        super.init()
    }

    /// Fault in the source pool and exercise the real shader during Android
    /// boot, away from the first user-visible frame. No mapped pixels needed.
    func prepareFrames(width: Int, height: Int) {
        guard (1...4096).contains(width), (1...4096).contains(height),
              width * height <= 6 * 1024 * 1024 else { return }
        let session = textureLock.withLock { generation }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let pool = (0..<3).compactMap { _ -> FrameSlot? in
                let slot = FrameSlot(device: self.device, width: width, height: height)
                if let buffer = slot?.buffer { memset(buffer.contents(), 0, buffer.length) }
                return slot
            }
            guard let first = pool.first else { return }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgr10a2Unorm, width: 256, height: 128, mipmapped: false
            )
            desc.usage = .renderTarget
            desc.storageMode = .private
            if let output = device.makeTexture(descriptor: desc), let cmd = commandQueue.makeCommandBuffer() {
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = output
                pass.colorAttachments[0].storeAction = .store
                if let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) {
                    let params = Uniforms(scaleX: 1, scaleY: 1, uvMinX: 0, uvMaxX: 1, uvMinY: 0, uvMaxY: 1,
                                          rotationMode: 1, sharpenStrength: 0.65, pixelSpan: 0.75,
                                          offsetX: 0, offsetY: 0)
                    encode(encoder, slot: first, uniforms: params, pixelFormat: .bgr10a2Unorm)
                    cmd.commit()
                    cmd.waitUntilCompleted()
                }
            }
            uploadLock.withLock {
                // A faster launch, reconnect or settings change takes precedence.
                if self.source == nil, self.textureLock.withLock({ self.generation == session }) { self.slots = pool }
            }
        }
    }

    func configure(view: MTKView) {
        self.mtkView = view
        view.device = device
        // 10-bit RGB output uses the exact same 32 bpp bandwidth as bgra8Unorm while giving
        // 4x finer gradient steps on Apple Silicon XDR and 10-bit external monitors.
        view.colorPixelFormat = .bgr10a2Unorm
        view.framebufferOnly = true
        // SDR Android RGBA already carries a transfer curve. Tag the output for
        // ColorSync on P3 panels without applying an additional gamma conversion.
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.enableSetNeedsDisplay = false
        view.isPaused = textureLock.withLock { !streamActive || displayLinkIdlePaused }
        if let layer = view.layer as? CAMetalLayer {
            layer.displaySyncEnabled = true
            layer.allowsNextDrawableTimeout = true
        }
        // The interactive view controls allocation across live resizing and
        // full-screen animations, returning to native pixels on the last tick.
        view.autoResizeDrawable = false
        view.delegate = self
    }

    func setDisplayLinkPaused(_ paused: Bool) {
        textureLock.withLock {
            streamActive = !paused
            displayLinkIdlePaused = false
            if !paused {
                lastActivityTime = CACurrentMediaTime()
                forceRedraw = true
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let shouldPause = self.textureLock.withLock { !self.streamActive || self.displayLinkIdlePaused }
            self.mtkView?.isPaused = shouldPause
        }
    }

    private func wakeDisplayLinkLocked() {
        lastActivityTime = CACurrentMediaTime()
        guard streamActive, displayLinkIdlePaused else { return }
        displayLinkIdlePaused = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let shouldRun = self.textureLock.withLock { self.streamActive && !self.displayLinkIdlePaused }
            if shouldRun { self.mtkView?.isPaused = false }
        }
    }

    func requestRedraw() {
        textureLock.withLock {
            forceRedraw = true
            wakeDisplayLinkLocked()
        }
    }

    /// Only queried while opening the guest app. Sample the shared snapshot,
    /// never read back the GPU or revisit an emulator-owned mapping.
    func isBlankLaunchSurface() -> Bool {
        textureLock.withLock {
            guard let slot = latest else { return true }
            guard let bytes = slot.buffer?.contents() else { return false }
            var white = 0, black = 0
            // Ignore the status bar and the bottom navigation area.
            for row in 0..<12 {
                let y = (row + 1) * slot.texture.height / 14
                for col in 0..<8 {
                    let x = (2 * col + 1) * slot.texture.width / 16
                    let rgb = bytes.load(fromByteOffset: y * slot.stride + x * 4, as: UInt32.self)
                    if rgb & 0x00f8f8f8 == 0x00f8f8f8 { white += 1 }
                    if rgb & 0x00fcfcfc == 0 { black += 1 }
                }
            }
            return white >= 91 || black >= 95
        }
    }

    func beginRotationTransition() {
        textureLock.withLock {
            releaseExpiredTransitionLocked()
            if heldRotation == nil { transitionDeadline = CACurrentMediaTime() + 0.45 }
            wakeDisplayLinkLocked()
        }
    }

    /// The Android surface can be briefly cleared between the old and new
    /// activities. Sample only during a transition. Preserve dim scenes and
    /// ignore alpha (clear colors may be transparent or opaque).
    private static func isSurfaceClear(_ frame: MmapVideoFrame) -> Bool {
        // The guest may leave its status and gesture bars visible when the
        // actual player surface is clear, along either axis during rotation.
        for row in 1...12 {
            let y = row * frame.height / 13
            for col in 1...16 {
                let x = col * frame.width / 17
                let pixel = frame.bytes.loadUnaligned(fromByteOffset: (y * frame.width + x) * 4, as: UInt32.self)
                if pixel & 0x00fcfcfc != 0 { return false }
            }
        }
        return true
    }

    /// Detects a right-edge UI drawer (e.g. 选集 column 4) extending into the 18:9
    /// landscape margin while ignoring top-band danmaku and bottom gesture bars.
    private static func hasRightEdgeOverlay(_ frame: MmapVideoFrame, rotMode: Int32) -> Bool {
        let u: CGFloat = 0.975
        var lit = 0
        for step in 0..<11 {
            let v: CGFloat = 0.30 + CGFloat(step) * 0.05
            let texU: CGFloat
            let texV: CGFloat
            switch rotMode {
            case 1:
                texU = 1.0 - v
                texV = u
            case 2:
                texU = 1.0 - u
                texV = 1.0 - v
            case 3:
                texU = v
                texV = 1.0 - u
            default:
                texU = u
                texV = v
            }
            let x = max(0, min(frame.width - 1, Int(texU * CGFloat(frame.width))))
            let y = max(0, min(frame.height - 1, Int(texV * CGFloat(frame.height))))
            let pixel = frame.bytes.loadUnaligned(fromByteOffset: (y * frame.width + x) * 4, as: UInt32.self)
            let r = pixel & 0xff
            let g = (pixel >> 8) & 0xff
            let b = (pixel >> 16) & 0xff
            if max(r, max(g, b)) >= 12 { lit += 1 }
        }
        return lit >= 6
    }

    private func resetSidePanelLocked() {
        sidePanelActive = false
        sidePanelOnStreak = 0
        sidePanelOffStreak = 0
    }

    private func resetTransitionLocked() {
        heldRotation = nil
        deferredBlank = nil
        transitionDeadline = 0
    }

    /// An actual cut to black must still be shown even if no more packets arrive.
    private func releaseExpiredTransitionLocked() {
        guard transitionDeadline > 0, transitionDeadline <= CACurrentMediaTime() else { return }
        transitionDeadline = 0
        // Without any new packet, keep the old image upright. The next upload
        // will immediately take the new orientation, even if it is all black.
        if let deferredBlank {
            latest = deferredBlank
            pending = true
            resetTransitionLocked()
        }
    }

    func attachMmap(pointer: UnsafeMutableRawPointer, length: Int) {
        uploadLock.withLock {
            if source != nil { slots.removeAll() }
            source = UnsafeRawPointer(pointer)
            sourceLength = length
            textureLock.withLock {
                generation &+= 1
                resetTransitionLocked()
                resetSidePanelLocked()
                latest = nil
                pending = false
                presented = 0
                dropped = 0
                inFlight = 0
            }
            setDisplayLinkPaused(false)
        }
    }

    /// Wait only for a CPU snapshot. Submitted Metal commands retain their own
    /// slots independently of this mapping, including during reconnects.
    func detachMmap() {
        uploadLock.withLock {
            source = nil
            sourceLength = 0
            slots.removeAll()
            superResolution?.releaseResources()
            textureLock.withLock {
                generation &+= 1
                resetTransitionLocked()
                resetSidePanelLocked()
                latest = nil
                pending = false
                inFlight = 0
            }
            setDisplayLinkPaused(true)
        }
    }

    func uploadFrame(_ frame: MmapVideoFrame) {
        uploadLock.withLock {
            guard frame.bytes == source else { return }
            guard (1...16384).contains(frame.width), (1...16384).contains(frame.height),
                  frame.byteCount == frame.width * frame.height * 4, frame.byteCount <= sourceLength else {
                textureLock.withLock { dropped += 1 }
                return
            }

            if let first = slots.first?.texture, first.width != frame.width || first.height != frame.height {
                slots.removeAll()
            }
            // The currently displayed slot remains available for redraw even if
            // the next upload is still in progress. Never modify a GPU reader.
            let (candidate, checkBlank, overlayRotMode) = textureLock.withLock { () -> (FrameSlot?, Bool, Int32?) in
                releaseExpiredTransitionLocked()
                let slot = slots.first { $0 !== latest && $0 !== deferredBlank && $0.readers == 0 }
                let rotMode = frame.width < frame.height ? Int32((heldRotation ?? _androidRotation) & 3) : 0
                let sideways = rotMode == 1 || rotMode == 3
                let logicalW = sideways ? frame.height : frame.width
                let logicalH = sideways ? frame.width : frame.height
                let inspectOverlay = _autoCropLandscapeTo169 && logicalW > logicalH &&
                    Double(logicalW) / Double(logicalH) > 1.82
                return (slot, transitionDeadline > 0 && latest != nil, inspectOverlay ? rotMode : nil)
            }
            let blank = checkBlank && Self.isSurfaceClear(frame)
            if blank, textureLock.withLock({ deferredBlank != nil }) { return }
            let rightOverlay = !blank && overlayRotMode.map { Self.hasRightEdgeOverlay(frame, rotMode: $0) } == true
            var free = candidate
            if free == nil, slots.count < 3,
               let slot = FrameSlot(device: device, width: frame.width, height: frame.height) {
                slots.append(slot)
                free = slot
            }
            guard let slot = free else {
                textureLock.withLock { dropped += 1 }
                return
            }
            slot.copy(frame)
            textureLock.withLock {
                if blank && transitionDeadline > CACurrentMediaTime() {
                    deferredBlank = slot
                    wakeDisplayLinkLocked()
                    return
                }
                if deferredBlank != nil || heldRotation != nil { resetTransitionLocked() }
                if overlayRotMode == nil {
                    resetSidePanelLocked()
                } else if rightOverlay {
                    sidePanelOnStreak += 1
                    sidePanelOffStreak = 0
                    if sidePanelOnStreak >= 2 { sidePanelActive = true }
                } else {
                    sidePanelOffStreak += 1
                    sidePanelOnStreak = 0
                    if sidePanelOffStreak >= 8 { sidePanelActive = false }
                }
                if pending { dropped += 1 }
                latest = slot
                pending = true
                wakeDisplayLinkLocked()
            }
        }
    }

    /// Only requested by the 1080P command. Snapshot the unscaled RGBA frame,
    /// then release the slot before running the Vision request off the main thread.
    func inspectQualityControls(accurate: Bool) -> PlaybackQuality.Action {
        let snapshot: (FrameSlot, CGImagePropertyOrientation)? = textureLock.withLock {
            guard heldRotation == nil, let slot = latest else { return nil }
            let w = slot.texture.width, h = slot.texture.height
            let orientation: CGImagePropertyOrientation
            if w > h { orientation = .up }
            else if _androidRotation == 1 { orientation = .left }
            else if _androidRotation == 3 { orientation = .right }
            else { return nil }
            slot.readers += 1
            return (slot, orientation)
        }
        guard let (slot, orientation) = snapshot else { return .unknown }
        let w = slot.texture.width, h = slot.texture.height
        var data = Data(count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            guard let pixels = raw.baseAddress else { return }
            slot.texture.getBytes(pixels, bytesPerRow: w * 4,
                                  from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        textureLock.withLock { slot.readers -= 1 }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return .unknown }
        return PlaybackQuality.inspect(image, orientation: orientation, accurate: accurate)
    }

    typealias DisplayGeometry = (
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
    )

    func activeDisplayGeometry(viewBounds: CGRect) -> DisplayGeometry {
        textureLock.withLock { geometryLocked(viewBounds: viewBounds) }
    }

    private func geometryLocked(viewBounds: CGRect) -> DisplayGeometry {
        let rawW = texWidth > 0 ? texWidth : 1080
        let rawH = texHeight > 0 ? texHeight : 2160
        let rotMode = rawW < rawH ? Int32((heldRotation ?? _androidRotation) & 3) : 0
        let sideways = rotMode == 1 || rotMode == 3
        let logicalW = sideways ? rawH : rawW
        let logicalH = sideways ? rawW : rawH

        var uvMinX: CGFloat = 0
        var uvMaxX: CGFloat = 1
        let uvMinY: CGFloat = 0
        let uvMaxY: CGFloat = 1

        let logicalAspect = CGFloat(logicalW) / CGFloat(logicalH)
        let isLandscape = logicalW > logicalH
        let allowCrop = isLandscape && _autoCropLandscapeTo169 && !sidePanelActive && logicalAspect > 1.82
        if allowCrop {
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
        if _fillEntireScreen && isLandscape && !sidePanelActive {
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

    func panelPoint(fromLogicalU u: CGFloat, v: CGFloat) -> (x: Int, y: Int) {
        let (rawW, rawH, rot) = textureLock.withLock {
            (texWidth > 0 ? texWidth : 1080, texHeight > 0 ? texHeight : 2160, heldRotation ?? _androidRotation)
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

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        requestRedraw()
    }

    private var needsDrawLocked: Bool {
        releaseExpiredTransitionLocked()
        return latest != nil && (pending || forceRedraw) && inFlight < 2
    }

    func draw(in view: MTKView) {
        guard view === mtkView, let window = view.window,
              let layer = view.layer as? CAMetalLayer else { return }
        let visible = !view.isHiddenOrHasHiddenAncestor &&
            (window.occlusionState.contains(.visible) || (view as? InteractiveMetalView)?.isSwitchingSpace == true)
        if !visible {
            let pauseNow = textureLock.withLock { () -> Bool in
                guard streamActive, !displayLinkIdlePaused, inFlight == 0, !drawQueued else { return false }
                displayLinkIdlePaused = true
                return true
            }
            if pauseNow { view.isPaused = true }
            return
        }
        let viewport = view.convertToBacking(view.bounds).size
        let surface = view.drawableSize
        guard viewport.width > 0, viewport.height > 0, surface.width > 0, surface.height > 0 else { return }
        let now = CACurrentMediaTime()
        let (session, pauseIdle): (UInt64?, Bool) = textureLock.withLock {
            // A resize can race with a queued draw on the previous surface.
            // Repaint even a paused frame at the final native pixel dimensions.
            if lastViewport != viewport || lastSurface != surface {
                forceRedraw = true
                lastActivityTime = now
            }
            if !drawQueued && needsDrawLocked {
                drawQueued = true
                return (generation, false)
            }
            // Keep vsync-locked CVDisplayLink active while playing or transitioning;
            // sleep only after sustained stillness (paused video / static UI).
            if streamActive && !displayLinkIdlePaused && !drawQueued && inFlight == 0
                && transitionDeadline == 0 && (now - lastActivityTime) >= Self.idlePauseDelay {
                displayLinkIdlePaused = true
                return (nil, true)
            }
            return (nil, false)
        }
        if pauseIdle {
            view.isPaused = true
            return
        }
        guard let session else { return }
        // Coalesce display ticks during a resize. The queue holds only one
        // pending request, with no view or AppKit access on the worker.
        presentationQueue.async { [weak self] in
            guard let self else { return }
            defer { self.textureLock.withLock { self.drawQueued = false } }
            autoreleasepool {
                guard let drawable = layer.nextDrawable() else { return }
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = drawable.texture
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
                pass.colorAttachments[0].storeAction = .store
                self.render(to: pass, presenting: drawable, viewport: viewport, session: session)
            }
        }
    }

    /// The same render pass can target an offscreen BGRA8 or 10-bit BGR10A2 texture without a window.
    @discardableResult
    func render(to pass: MTLRenderPassDescriptor, presenting drawable: MTLDrawable? = nil,
                viewport: CGSize? = nil, session expected: UInt64? = nil) -> MTLCommandBuffer? {
        guard let output = pass.colorAttachments[0].texture,
              let cmd = commandQueue.makeCommandBuffer() else { return nil }

        // Claim the newest frame *after* obtaining a drawable. A temporarily
        // unavailable drawable must not consume the last frame of a paused video.
        let size = CGSize(width: output.width, height: output.height)
        let bounds = CGRect(origin: .zero, size: viewport ?? size)
        let state: (FrameSlot, UInt64, Uniforms, MetalSuperResolution.Plan?)? = textureLock.withLock {
            guard expected == nil || expected == generation, needsDrawLocked, let slot = latest else { return nil }
            let geom = geometryLocked(viewBounds: bounds)
            let rect = geom.drawRect
            // AppKit scales the drawable to the actual viewport during the
            // animation. Project into that viewport so the video and taps align.
            let span = CGFloat(geom.logicalHeight) / rect.height * bounds.height / size.height
            // Centering an even source on an odd-sized drawable can land on
            // half pixels. Snap native scale so each texel maps to exactly one pixel.
            let snap = abs(span - 1) < 0.00001 && bounds.size == size
            let uniforms = Uniforms(
                scaleX: Float(rect.width / bounds.width),
                scaleY: Float(rect.height / bounds.height),
                uvMinX: Float(geom.uvMinX),
                uvMaxX: Float(geom.uvMaxX),
                uvMinY: Float(geom.uvMinY),
                uvMaxY: Float(geom.uvMaxY),
                rotationMode: geom.rotationMode,
                sharpenStrength: max(0, min(1, _sharpenStrength)),
                pixelSpan: snap ? 1 : Float(span),
                offsetX: snap ? Float(2 * (rect.minX.rounded() - rect.minX) / bounds.width) : 0,
                offsetY: snap ? Float(2 * (rect.minY.rounded() - rect.minY) / bounds.height) : 0
            )
            let srPlan = superResolution != nil
                ? MetalSuperResolution.makePlan(geometry: geom, bounds: bounds, outputSize: size)
                : nil
            slot.readers += 1
            lastViewport = bounds.size
            lastSurface = size
            inFlight += 1
            pending = false
            forceRedraw = false
            return (slot, generation, uniforms, srPlan)
        }
        guard let (slot, session, uniforms, srPlan) = state else { return nil }

        let usedSR = srPlan.map { plan in
            superResolution?.encode(
                commandBuffer: cmd,
                sourceTexture: slot.texture,
                finalPass: pass,
                plan: plan,
                enhanceStrength: uniforms.sharpenStrength
            ) ?? false
        } ?? false

        if !usedSR {
            guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else {
                textureLock.withLock {
                    slot.readers -= 1
                    if generation == session {
                        inFlight -= 1
                        forceRedraw = true
                        wakeDisplayLinkLocked()
                    }
                }
                return nil
            }
            encode(encoder, slot: slot, uniforms: uniforms, pixelFormat: output.pixelFormat)
        }

        cmd.addCompletedHandler { [weak self, slot] command in
            guard let self else { return }
            self.textureLock.withLock {
                slot.readers -= 1
                guard self.generation == session else { return }
                self.inFlight -= 1
                if command.status == .error {
                    self.dropped += 1
                    self.forceRedraw = true
                    self.wakeDisplayLinkLocked()
                }
            }
        }
        if let drawable {
            drawable.addPresentedHandler { [weak self] frame in
                guard let self else { return }
                self.textureLock.withLock {
                    guard self.generation == session else { return }
                    if frame.presentedTime > 0 { self.presented += 1 }
                    else {
                        self.forceRedraw = true
                        self.wakeDisplayLinkLocked()
                    }
                }
            }
            cmd.present(drawable)
        }
        cmd.commit()
        return cmd
    }

    private func encode(_ encoder: MTLRenderCommandEncoder, slot: FrameSlot, uniforms: Uniforms,
                        pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        var params = uniforms
        encoder.setRenderPipelineState(pixelFormat == .bgr10a2Unorm ? pipelineStateBGR10 : pipelineState)
        encoder.setVertexBytes(&params, length: MemoryLayout<Uniforms>.size, index: 0)
        encoder.setFragmentTexture(slot.texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.setFragmentBytes(&params, length: MemoryLayout<Uniforms>.size, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }
}

struct MetalVideoCanvasView: NSViewRepresentable {
    let renderer: MetalFrameRenderer
    let videoClient: MetalMmapVideoClient
    let controlClient: ScrcpyAudioControlClient
    let androidRotation: Int
    let fillMode: Bool
    let autoCropLandscape: Bool
    let sharpenStrength: Float
    let isTextInputActive: Bool
    let onSmartBack: () -> Void
    let onToggleFullScreen: () -> Void
    let onToggleAlwaysOnTop: () -> Void
    let onToggleFillMode: () -> Void
    let onPointerActivity: () -> Void
    let onUserInteraction: () -> Void
    let onMarkedTextChanged: (String, CGPoint?) -> Void

    func makeNSView(context: Context) -> InteractiveMetalView {
        let view = InteractiveMetalView(frame: .zero, device: nil)
        renderer.configure(view: view)
        applyProps(to: view)
        return view
    }

    func updateNSView(_ nsView: InteractiveMetalView, context: Context) {
        applyProps(to: nsView)
    }

    private func applyProps(to view: InteractiveMetalView) {
        renderer.androidRotation = androidRotation
        renderer.fillEntireScreen = fillMode
        renderer.autoCropLandscapeTo169 = autoCropLandscape
        renderer.sharpenStrength = sharpenStrength
        view.frameRenderer = renderer
        view.videoClient = videoClient
        view.controlClient = controlClient
        view.updateAndroidTextInputActive(isTextInputActive)
        view.onSmartBack = onSmartBack
        view.onToggleFullScreen = onToggleFullScreen
        view.onToggleAlwaysOnTop = onToggleAlwaysOnTop
        view.onToggleFillMode = onToggleFillMode
        view.onPointerActivity = onPointerActivity
        view.onUserInteraction = onUserInteraction
        view.onMarkedTextChanged = onMarkedTextChanged
    }
}

final class InteractiveMetalView: MTKView, NSTextInputClient {
    weak var frameRenderer: MetalFrameRenderer?
    weak var videoClient: MetalMmapVideoClient?
    weak var controlClient: ScrcpyAudioControlClient?
    var onSmartBack: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onToggleAlwaysOnTop: (() -> Void)?
    var onToggleFillMode: (() -> Void)?
    var onPointerActivity: (() -> Void)?
    var onUserInteraction: (() -> Void)?
    var onMarkedTextChanged: ((String, CGPoint?) -> Void)?

    // Serialize synthetic swipes/taps so rapid arrow/wheel presses never interleave finger #2.
    static let syntheticTouchQueue = DispatchQueue(label: "dev.hongguomanju.touch.synthetic", qos: .userInteractive)

    private var isMouseDragging = false
    private var lastMousePanelPoint: (x: Int, y: Int)?
    private var lastClickViewPoint: NSPoint?
    private var isAndroidTextInputActive = false
    private var lastTextCommitUptime: TimeInterval = 0
    private var markedTextStorage = NSMutableAttributedString()
    private var markedSelectedRange = NSRange(location: 0, length: 0)
    private var isTrackpadSwiping = false
    private var trackpadAxisLock: Int = 0 // 0 = undecided, 1 = vertical, 2 = horizontal
    private var trackpadAccumX: CGFloat = 0
    private var trackpadAccumY: CGFloat = 0
    private var trackpadU: CGFloat = 0.5
    private var trackpadV: CGFloat = 0.5
    private var trackpadVelU: CGFloat = 0
    private var trackpadVelV: CGFloat = 0
    private var trackpadAutoLiftWorkItem: DispatchWorkItem?
    private var lastWheelSwipeTime: TimeInterval = 0
    private var trackingArea: NSTrackingArea?
    private var windowObservers: [NSObjectProtocol] = []
    private(set) var isSwitchingSpace = false
    private var resizeFallback: DispatchWorkItem?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        let center = NotificationCenter.default
        windowObservers.forEach { center.removeObserver($0) }
        windowObservers.removeAll()
        resizeFallback?.cancel()
        isSwitchingSpace = false
        guard let win = window else {
            discardComposition()
            releaseAllActiveTouches()
            return
        }
        refreshScreen()
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
            windowObservers.append(center.addObserver(forName: name, object: win, queue: .main) { [weak self] _ in
                self?.beginWindowTransition()
            })
        }
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            windowObservers.append(center.addObserver(forName: name, object: win, queue: .main) { [weak self] _ in
                self?.finishWindowTransition()
            })
        }
        windowObservers.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification, object: win, queue: .main
        ) { [weak self] _ in
            self?.discardComposition()
            self?.releaseAllActiveTouches()
        })
        windowObservers.append(center.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: win, queue: .main
        ) { [weak self] _ in
            self?.refreshScreen()
        })
        windowObservers.append(center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: win, queue: .main
        ) { [weak self] _ in
            self?.frameRenderer?.requestRedraw()
        })
        windowObservers.append(center.addObserver(
            forName: NSWindow.didDeminiaturizeNotification, object: win, queue: .main
        ) { [weak self] _ in
            self?.frameRenderer?.requestRedraw()
        })
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        frameRenderer?.requestRedraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshScreen()
    }

    private func refreshScreen() {
        guard let win = window else { return }
        // Guest Android display runs at 60 Hz; capping at 60 fps aligns 2:1 on 120 Hz ProMotion
        // and cuts display-link wakeups in half with zero frame-pacing loss.
        let fps = win.screen?.maximumFramesPerSecond ?? 60
        let refreshRate = fps > 0 ? min(fps, 60) : 60
        if preferredFramesPerSecond != refreshRate { preferredFramesPerSecond = refreshRate }
        if layer?.contentsScale != win.backingScaleFactor { layer?.contentsScale = win.backingScaleFactor }
        refreshDrawableSize(native: true)
    }

    private func beginWindowTransition() {
        isSwitchingSpace = true
        resizeFallback?.cancel()
        let fallback = DispatchWorkItem { [weak self] in self?.finishWindowTransition() }
        resizeFallback = fallback
        // AppKit can abort a transition without posting the "did" notification.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25, execute: fallback)
        frameRenderer?.requestRedraw()
    }

    private func finishWindowTransition() {
        resizeFallback?.cancel()
        resizeFallback = nil
        isSwitchingSpace = false
        refreshScreen()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed, window != nil { refreshDrawableSize() }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        refreshDrawableSize(native: true)
    }

    private func refreshDrawableSize(native: Bool = false) {
        let size = convertToBacking(bounds).size
        guard size.width > 0, size.height > 0 else { return }
        let target = CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
        // Avoid allocating a new triple of large surfaces for every intermediate
        // AppKit animation size. The final frame is always native Retina resolution.
        let current = drawableSize
        let liveStep = abs(target.width - current.width) > current.width * 0.25 ||
                       abs(target.height - current.height) > current.height * 0.25
        if target != current, !isSwitchingSpace && (native || !inLiveResize || liveStep) {
            drawableSize = target
        }
        frameRenderer?.requestRedraw()
    }

    deinit {
        resizeFallback?.cancel()
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Guarantees NO virtual finger (mouse or trackpad) can EVER stay stuck held down in Android InputReader!
    func releaseAllActiveTouches() {
        trackpadAutoLiftWorkItem?.cancel()
        trackpadAutoLiftWorkItem = nil
        if isMouseDragging {
            isMouseDragging = false
            if let pt = lastMousePanelPoint {
                videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 0)
            }
            lastMousePanelPoint = nil
        }
        if isTrackpadSwiping {
            isTrackpadSwiping = false
            trackpadAxisLock = 0
            if let renderer = frameRenderer {
                let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
                videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 1)
            }
        }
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

    func sendHardwareSwipe(fromV: CGFloat, toV: CGFloat, durationMs: Int = 115) {
        guard let renderer = frameRenderer, let videoClient else { return }
        let steps = 10
        Self.syntheticTouchQueue.async {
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

    func sendHardwareTap(u: CGFloat, v: CGFloat, doubleTap: Bool = false) {
        guard let renderer = frameRenderer, let videoClient else { return }
        Self.syntheticTouchQueue.async {
            let pt = renderer.panelPoint(fromLogicalU: u, v: v)
            let count = doubleTap ? 2 : 1
            for i in 0..<count {
                videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 2)
                usleep(28_000)
                videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 2)
                if i + 1 < count { usleep(65_000) }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onPointerActivity?()
        discardComposition()
        lastTextCommitUptime = 0
        // If trackpad finger #1 was still active, release it cleanly before starting mouse finger #0!
        if isTrackpadSwiping {
            releaseTrackpadFinger(applyFlingImpulse: false)
        }
        guard let pt = panelPoint(from: event.locationInWindow) else { return }
        lastClickViewPoint = convert(event.locationInWindow, from: nil)
        isMouseDragging = true
        lastMousePanelPoint = pt
        videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 0)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isMouseDragging else { return }
        if let pt = panelPoint(from: event.locationInWindow) {
            lastMousePanelPoint = pt
            videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 0)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isMouseDragging else { return }
        isMouseDragging = false
        // CRITICAL: Always send pressure=0 using clamped/last point even if cursor drifted outside drawRect!
        let liftPt = panelPoint(from: event.locationInWindow) ?? lastMousePanelPoint
        lastMousePanelPoint = nil
        if let pt = liftPt {
            // The guest can clear its surface before the asynchronous rotation
            // query returns. Arm the short guard before sending the touch-up.
            frameRenderer?.beginRotationTransition()
            videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 0)
            onUserInteraction?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        discardComposition()
        releaseAllActiveTouches()
        onSmartBack?()
    }

    private func releaseTrackpadFinger(applyFlingImpulse: Bool) {
        trackpadAutoLiftWorkItem?.cancel()
        trackpadAutoLiftWorkItem = nil
        guard isTrackpadSwiping, let renderer = frameRenderer, let videoClient else {
            isTrackpadSwiping = false
            trackpadAxisLock = 0
            return
        }
        if applyFlingImpulse && (abs(trackpadVelV) > 0.008 || abs(trackpadVelU) > 0.008) {
            trackpadU = max(0.01, min(0.99, trackpadU + trackpadVelU * 1.5))
            trackpadV = max(0.01, min(0.99, trackpadV + trackpadVelV * 1.5))
            let impulsePt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
            videoClient.sendPanelTouch(x: impulsePt.x, y: impulsePt.y, pressure: 512, identifier: 1)
        }
        let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
        videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 1)
        isTrackpadSwiping = false
        trackpadAxisLock = 0
        onUserInteraction?()
    }

    private func scheduleTrackpadAutoLift() {
        trackpadAutoLiftWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.releaseTrackpadFinger(applyFlingImpulse: false)
        }
        trackpadAutoLiftWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    /// 1:1 physical-scale MacBook Trackpad two-finger gesture with axis locking (prevents horizontal wiggle breaking 选集 scroll!)
    /// and bulletproof auto-lift so finger #1 can NEVER get stuck held down!
    override func scrollWheel(with event: NSEvent) {
        guard let renderer = frameRenderer, let videoClient else { return }

        // CRITICAL: When macOS transitions to momentum phase, immediately lift any active virtual finger before ignoring momentum!
        if !event.momentumPhase.isEmpty {
            if isTrackpadSwiping {
                releaseTrackpadFinger(applyFlingImpulse: true)
            }
            return
        }

        if event.hasPreciseScrollingDeltas {
            let geom = renderer.activeDisplayGeometry(viewBounds: bounds)
            let normW = max(geom.drawRect.width, 320)
            let normH = max(geom.drawRect.height, 480)
            var du = (event.scrollingDeltaX * 1.35) / normW
            var dv = (event.scrollingDeltaY * 1.45) / normH

            switch event.phase {
            case .began:
                let startUV = logicalUV(from: event.locationInWindow) ?? (0.5, 0.5)
                trackpadU = startUV.u
                trackpadV = startUV.v
                trackpadVelU = 0
                trackpadVelV = 0
                trackpadAxisLock = 0
                trackpadAccumX = 0
                trackpadAccumY = 0
                isTrackpadSwiping = true
                let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
                videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 1)
                scheduleTrackpadAutoLift()

            case .changed:
                if !isTrackpadSwiping {
                    let startUV = logicalUV(from: event.locationInWindow) ?? (0.5, 0.5)
                    trackpadU = startUV.u
                    trackpadV = startUV.v
                    trackpadVelU = 0
                    trackpadVelV = 0
                    trackpadAxisLock = 0
                    trackpadAccumX = 0
                    trackpadAccumY = 0
                    isTrackpadSwiping = true
                    let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
                    videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 1)
                }

                // Decide axis lock once finger moves > 4pt so vertical scrolling in 选集/comments never drifts sideways!
                if trackpadAxisLock == 0 {
                    trackpadAccumX += abs(event.scrollingDeltaX)
                    trackpadAccumY += abs(event.scrollingDeltaY)
                    if trackpadAccumY > 4 && trackpadAccumY > trackpadAccumX * 1.4 {
                        trackpadAxisLock = 1 // Vertical lock
                    } else if trackpadAccumX > 4 && trackpadAccumX > trackpadAccumY * 1.4 {
                        trackpadAxisLock = 2 // Horizontal lock
                    }
                }
                if trackpadAxisLock == 1 { du = 0 }
                else if trackpadAxisLock == 2 { dv = 0 }

                trackpadVelU = trackpadVelU * 0.4 + du * 0.6
                trackpadVelV = trackpadVelV * 0.4 + dv * 0.6
                trackpadU = max(0.01, min(0.99, trackpadU + du))
                trackpadV = max(0.01, min(0.99, trackpadV + dv))
                let pt = renderer.panelPoint(fromLogicalU: trackpadU, v: trackpadV)
                videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 1)
                scheduleTrackpadAutoLift()

            case .ended, .cancelled:
                if isTrackpadSwiping {
                    releaseTrackpadFinger(applyFlingImpulse: event.phase == .ended)
                }

            default:
                break
            }
        } else {
            let now = Date().timeIntervalSinceReferenceDate
            guard now - lastWheelSwipeTime > 0.25, abs(event.scrollingDeltaY) > 0.1 else { return }
            lastWheelSwipeTime = now
            // Support mouse wheel scrolling at the cursor's current X position (so hovering over 选集 scrolls 选集, not the video!)
            let startUV = logicalUV(from: event.locationInWindow) ?? (0.5, 0.5)
            let targetU = startUV.u
            let fromV: CGFloat = event.scrollingDeltaY < 0 ? 0.72 : 0.28
            let toV: CGFloat = event.scrollingDeltaY < 0 ? 0.28 : 0.72
            Self.syntheticTouchQueue.async {
                let steps = 8
                let start = renderer.panelPoint(fromLogicalU: targetU, v: fromV)
                videoClient.sendPanelTouch(x: start.x, y: start.y, pressure: 512, identifier: 2)
                for s in 1...steps {
                    usleep(12_000)
                    let t = CGFloat(s) / CGFloat(steps)
                    let v = fromV + (toV - fromV) * t
                    let pt = renderer.panelPoint(fromLogicalU: targetU, v: v)
                    videoClient.sendPanelTouch(x: pt.x, y: pt.y, pressure: 512, identifier: 2)
                }
                let end = renderer.panelPoint(fromLogicalU: targetU, v: toV)
                videoClient.sendPanelTouch(x: end.x, y: end.y, pressure: 0, identifier: 2)
            }
        }
    }

    // MARK: - macOS Native Input Method (NSTextInputClient) & Keyboard Routing

    func updateAndroidTextInputActive(_ active: Bool) {
        if isAndroidTextInputActive && !active {
            lastTextCommitUptime = 0
        }
        isAndroidTextInputActive = active
    }

    private var isEditingText: Bool {
        if isAndroidTextInputActive { return true }
        return lastTextCommitUptime > 0 && (ProcessInfo.processInfo.systemUptime - lastTextCommitUptime) < 2.5
    }

    private func discardComposition() {
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    private func compositionAnchorViewPoint() -> NSPoint {
        if let click = lastClickViewPoint, bounds.contains(click) {
            return click
        }
        if let renderer = frameRenderer {
            let rect = renderer.activeDisplayGeometry(viewBounds: bounds).drawRect
            if rect.width > 1, rect.height > 1 {
                return NSPoint(x: rect.midX, y: rect.minY + rect.height * 0.84)
            }
        }
        return NSPoint(x: bounds.midX, y: bounds.midY)
    }

    private func notifyMarkedText() {
        let text = markedTextStorage.string
        if text.isEmpty {
            onMarkedTextChanged?("", nil)
        } else {
            let anchor = compositionAnchorViewPoint()
            let swiftUIPoint = CGPoint(x: anchor.x, y: bounds.height - anchor.y)
            onMarkedTextChanged?(text, swiftUIPoint)
        }
    }

    private func commitInputText(_ rawText: String) {
        let delivery = TextInputRouter.delivery(for: rawText)
        switch delivery {
        case .none:
            return
        case .injectASCII(let ascii):
            lastTextCommitUptime = ProcessInfo.processInfo.systemUptime
            if controlClient?.isControlConnected == true {
                controlClient?.sendText(ascii)
            }
        case .pasteClipboard(let text):
            lastTextCommitUptime = ProcessInfo.processInfo.systemUptime
            if controlClient?.isControlConnected == true {
                controlClient?.sendPasteClipboard(text)
            }
        }
    }

    private func sendAndroidKey(androidKeycode: Int32, evdevCode: Int, metaState: Int32 = 0) {
        if controlClient?.isControlConnected == true {
            controlClient?.sendKeycode(androidKeycode, metaState: metaState)
        } else if metaState == 0 {
            videoClient?.sendHardwareKey(evdevCode: evdevCode)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        // Forward modifier toggles (Shift / CapsLock) so macOS Chinese/English IME switches naturally.
        _ = inputContext?.handleEvent(event)
        super.flagsChanged(with: event)
    }

    @objc func paste(_ sender: Any?) {
        discardComposition()
        if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
            controlClient?.sendPasteClipboard(str)
        }
    }

    override func selectAll(_ sender: Any?) {
        guard isEditingText else { return }
        discardComposition()
        sendAndroidKey(androidKeycode: 29, evdevCode: 30, metaState: 0x3000)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // App-level Command shortcuts work regardless of active IME state.
        if mods.contains(.command) {
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
                discardComposition()
                if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
                    controlClient?.sendPasteClipboard(str)
                }
                return
            }
            if mods == .command, isEditingText, event.charactersIgnoringModifiers?.lowercased() == "a" {
                discardComposition()
                sendAndroidKey(androidKeycode: 29, evdevCode: 30, metaState: 0x3000) // Ctrl+A
                return
            }
            if mods == .command, isEditingText, event.charactersIgnoringModifiers?.lowercased() == "x" {
                discardComposition()
                sendAndroidKey(androidKeycode: 52, evdevCode: 45, metaState: 0x3000) // Ctrl+X
                return
            }
            if mods == .command, isEditingText, event.charactersIgnoringModifiers?.lowercased() == "z" {
                discardComposition()
                sendAndroidKey(androidKeycode: 54, evdevCode: 44, metaState: 0x3000) // Ctrl+Z
                return
            }
            if (mods == [.command, .control] && event.charactersIgnoringModifiers?.lowercased() == "f")
                || (mods == .command && (event.keyCode == 36 || event.keyCode == 76)) {
                discardComposition()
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
            discardComposition()
            super.keyDown(with: event)
            return
        }

        // While macOS IME is actively composing (marked text visible), give every key
        // (Space, 1-9, arrows, Backspace, Enter, Esc) exclusively to the macOS IME.
        if hasMarkedText() {
            interpretKeyEvents([event])
            return
        }

        let isLandscape = (frameRenderer?.androidRotation == 1 || frameRenderer?.androidRotation == 3)
        switch event.keyCode {
        case 125: // Down
            if isEditingText { sendAndroidKey(androidKeycode: 20, evdevCode: 108) }
            else { sendHardwareSwipe(fromV: 0.78, toV: 0.22) }
        case 126: // Up
            if isEditingText { sendAndroidKey(androidKeycode: 19, evdevCode: 103) }
            else { sendHardwareSwipe(fromV: 0.24, toV: 0.78) }
        case 123: // Left
            if isEditingText { sendAndroidKey(androidKeycode: 21, evdevCode: 105) }
            else if isLandscape { sendHardwareTap(u: 0.22, v: 0.5, doubleTap: true) }
        case 124: // Right
            if isEditingText { sendAndroidKey(androidKeycode: 22, evdevCode: 106) }
            else if isLandscape { sendHardwareTap(u: 0.78, v: 0.5, doubleTap: true) }
        case 49: // Space
            if isEditingText { commitInputText(" ") }
            else { sendHardwareTap(u: 0.5, v: 0.5) }
        case 53: // Esc
            lastTextCommitUptime = 0
            onSmartBack?()
        case 51: // Backspace
            sendAndroidKey(androidKeycode: 67, evdevCode: 14)
        case 117: // Forward Delete
            sendAndroidKey(androidKeycode: 112, evdevCode: 111)
        case 36, 76: // Return / Enter
            lastTextCommitUptime = 0
            sendAndroidKey(androidKeycode: 66, evdevCode: 28)
            onUserInteraction?()
        default:
            // Let macOS Input Method Kit process typing (Chinese Pinyin, Wubi, Emoji, dead keys, ASCII).
            interpretKeyEvents([event])
        }
    }

    // MARK: - NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let s = string as? String { text = s }
        else if let attr = string as? NSAttributedString { text = attr.string }
        else { return }
        unmarkText()
        commitInputText(text)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString {
            markedTextStorage = NSMutableAttributedString(attributedString: attr)
        } else if let s = string as? String {
            markedTextStorage = NSMutableAttributedString(string: s)
        } else {
            markedTextStorage = NSMutableAttributedString()
        }
        let maxLoc = markedTextStorage.length
        let clampedLoc = max(0, min(maxLoc, selectedRange.location))
        let clampedLen = max(0, min(maxLoc - clampedLoc, selectedRange.length))
        markedSelectedRange = NSRange(location: clampedLoc, length: clampedLen)
        notifyMarkedText()
    }

    func unmarkText() {
        let hadText = markedTextStorage.length > 0
        markedTextStorage = NSMutableAttributedString()
        markedSelectedRange = NSRange(location: 0, length: 0)
        if hadText { notifyMarkedText() }
    }

    func selectedRange() -> NSRange {
        markedSelectedRange
    }

    func markedRange() -> NSRange {
        markedTextStorage.length > 0
            ? NSRange(location: 0, length: markedTextStorage.length)
            : NSRange(location: NSNotFound, length: 0)
    }

    func hasMarkedText() -> Bool {
        markedTextStorage.length > 0
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard markedTextStorage.length > 0, range.location != NSNotFound else { return nil }
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: markedTextStorage.length))
        guard clamped.length > 0 else { return nil }
        actualRange?.pointee = clamped
        return markedTextStorage.attributedSubstring(from: clamped)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .underlineColor, .foregroundColor, .backgroundColor]
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        let anchor = compositionAnchorViewPoint()
        let x = max(16, min(bounds.width - 16, anchor.x))
        let y = max(16, min(bounds.height - 32, anchor.y - 20))
        let viewRect = NSRect(x: x, y: y, width: 1, height: 22)
        let windowRect = convert(viewRect, to: nil)
        return window.convertToScreen(windowRect)
    }

    func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(NSResponder.deleteBackward(_:)):
            sendAndroidKey(androidKeycode: 67, evdevCode: 14)
        case #selector(NSResponder.deleteForward(_:)):
            sendAndroidKey(androidKeycode: 112, evdevCode: 111)
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            lastTextCommitUptime = 0
            sendAndroidKey(androidKeycode: 66, evdevCode: 28)
            onUserInteraction?()
        case #selector(NSResponder.cancelOperation(_:)):
            lastTextCommitUptime = 0
            onSmartBack?()
        case #selector(NSResponder.moveLeft(_:)):
            if isEditingText { sendAndroidKey(androidKeycode: 21, evdevCode: 105) }
        case #selector(NSResponder.moveRight(_:)):
            if isEditingText { sendAndroidKey(androidKeycode: 22, evdevCode: 106) }
        case #selector(NSResponder.moveToBeginningOfLine(_:)):
            if isEditingText { sendAndroidKey(androidKeycode: 122, evdevCode: 102) }
        case #selector(NSResponder.moveToEndOfLine(_:)):
            if isEditingText { sendAndroidKey(androidKeycode: 123, evdevCode: 107) }
        default:
            break
        }
    }
}
