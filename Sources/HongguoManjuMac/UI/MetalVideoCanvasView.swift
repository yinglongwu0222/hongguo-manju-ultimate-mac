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
    private let samplerState: MTLSamplerState
    private let textureLock = NSLock()

    /// The emulator doesn't expose a fence to keep its next frame from overwriting
    /// the mmap while the display link or GPU still needs it. Never bind that memory
    /// directly. Use aligned, linear Metal buffers on Apple Silicon for fast copies.
    private final class FrameSlot {
        let texture: MTLTexture
        let buffer: MTLBuffer?
        var readers = 0

        init?(device: MTLDevice, width: Int, height: Int) {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false
            )
            desc.usage = .shaderRead
            desc.storageMode = .shared
            let row = width * 4
            let alignment = device.minimumLinearTextureAlignment(for: .rgba8Unorm)
            if alignment > 0, row % alignment == 0,
               let buffer = device.makeBuffer(length: height * row, options: .storageModeShared),
               let texture = buffer.makeTexture(descriptor: desc, offset: 0, bytesPerRow: row) {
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
                memcpy(buffer.contents(), frame.bytes, frame.byteCount)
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
    private var generation: UInt64 = 0
    private var pending = false
    private var forceRedraw = false
    private var inFlight = 0
    private var presented = 0
    private var dropped = 0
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
                    _androidRotation = newValue
                    forceRedraw = true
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

        // Integrate a source rectangle with four bilinear taps. At most four
        // texels per axis intersect a footprint between one and three texels.
        inline float3 sampleArea(texture2d<float> tex, sampler samp, float2 p, float2 texel, float span) {
            float2 start = p - 0.5 * span;
            float2 first = floor(start) + 0.5;
            float2 left = 1.0 - fract(start);
            float2 pair1 = min(left + 1.0, span);
            float2 pair2 = span - pair1;
            float2 a = (first + (pair1 - left) / pair1) * texel;
            float2 b = (first + 2.0 + max(pair2 - 1.0, 0.0) / max(pair2, 1.0)) * texel;
            float2 t = pair2 / span;
            float3 top = mix(tex.sample(samp, a).rgb, tex.sample(samp, float2(b.x, a.y)).rgb, t.x);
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

        inline float neighborLuma(texture2d<float> tex, sampler samp, float2 uv,
                                  float2 size, float2 texel, float span) {
            if (span > 1.0) {
                return luma(reduceImage(tex, samp, uv * size, texel, span));
            }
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
            float n = neighborLuma(tex, samp, in.uv - float2(0.0, d.y), size, texel, span);
            float s = neighborLuma(tex, samp, in.uv + float2(0.0, d.y), size, texel, span);
            float w = neighborLuma(tex, samp, in.uv - float2(d.x, 0.0), size, texel, span);
            float e = neighborLuma(tex, samp, in.uv + float2(d.x, 0.0), size, texel, span);
            float y = luma(c);
            float lo = min(y, min(min(n, s), min(w, e)));
            float hi = max(y, max(max(n, s), max(w, e)));
            float contrast = hi - lo;
            float gain = smoothstep(0.008, 0.04, contrast) *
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
        // SDR Android RGBA already carries a transfer curve. Tag the output for
        // ColorSync on P3 panels without applying an additional gamma conversion.
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.enableSetNeedsDisplay = false
        view.isPaused = uploadLock.withLock { source == nil }
        if let layer = view.layer as? CAMetalLayer {
            layer.displaySyncEnabled = true
            layer.allowsNextDrawableTimeout = true
        }
        view.autoResizeDrawable = true
        view.delegate = self
    }

    func setDisplayLinkPaused(_ paused: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.isPaused = paused
            if !paused { self?.requestRedraw() }
        }
    }

    func requestRedraw() {
        textureLock.withLock { forceRedraw = true }
    }

    func attachMmap(pointer: UnsafeMutableRawPointer, length: Int) {
        uploadLock.withLock {
            source = UnsafeRawPointer(pointer)
            sourceLength = length
            slots.removeAll()
            textureLock.withLock {
                generation &+= 1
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
            textureLock.withLock {
                generation &+= 1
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
            var free = textureLock.withLock { slots.first { $0 !== latest && $0.readers == 0 } }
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
                if pending { dropped += 1 }
                latest = slot
                pending = true
            }
        }
    }

    /// Only requested by the 1080P command. Snapshot the unscaled RGBA frame,
    /// then release the slot before running the Vision request off the main thread.
    func inspectQualityControls(accurate: Bool) -> PlaybackQuality.Action {
        let snapshot: (Data, Int, Int, CGImagePropertyOrientation)? = textureLock.withLock {
            guard let slot = latest else { return nil }
            let w = slot.texture.width, h = slot.texture.height
            let orientation: CGImagePropertyOrientation
            if w > h { orientation = .up }
            else if _androidRotation == 1 { orientation = .left }
            else if _androidRotation == 3 { orientation = .right }
            else { return nil }
            var data = Data(count: w * h * 4)
            data.withUnsafeMutableBytes { raw in
                guard let pixels = raw.baseAddress else { return }
                slot.texture.getBytes(pixels, bytesPerRow: w * 4,
                                      from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            return (data, w, h, orientation)
        }
        guard let (data, w, h, orientation) = snapshot, let provider = CGDataProvider(data: data as CFData),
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
        let rotMode = rawW < rawH ? Int32(_androidRotation & 3) : 0
        let sideways = rotMode == 1 || rotMode == 3
        let logicalW = sideways ? rawH : rawW
        let logicalH = sideways ? rawW : rawH

        var uvMinX: CGFloat = 0
        var uvMaxX: CGFloat = 1
        let uvMinY: CGFloat = 0
        let uvMaxY: CGFloat = 1

        let logicalAspect = CGFloat(logicalW) / CGFloat(logicalH)
        let isLandscape = logicalW > logicalH
        if isLandscape && _autoCropLandscapeTo169 && logicalAspect > 1.82 {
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
        if _fillEntireScreen && isLandscape {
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
            (texWidth > 0 ? texWidth : 1080, texHeight > 0 ? texHeight : 2160, _androidRotation)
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
        latest != nil && (pending || forceRedraw) && inFlight < 2
    }

    func draw(in view: MTKView) {
        guard textureLock.withLock({ needsDrawLocked }),
              !view.isHiddenOrHasHiddenAncestor, view.window?.occlusionState.contains(.visible) == true,
              let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor else { return }
        render(to: pass, presenting: drawable)
    }

    /// The same render pass can target an offscreen BGRA texture without a window.
    @discardableResult
    func render(to pass: MTLRenderPassDescriptor, presenting drawable: MTLDrawable? = nil) -> MTLCommandBuffer? {
        guard let output = pass.colorAttachments[0].texture,
              let cmd = commandQueue.makeCommandBuffer(),
              let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else { return nil }

        // Claim the newest frame *after* obtaining a drawable. A temporarily
        // unavailable drawable must not consume the last frame of a paused video.
        let bounds = CGRect(x: 0, y: 0, width: output.width, height: output.height)
        let state: (FrameSlot, UInt64, Uniforms)? = textureLock.withLock {
            guard needsDrawLocked, let slot = latest else { return nil }
            let geom = geometryLocked(viewBounds: bounds)
            let rect = geom.drawRect
            let span = CGFloat(geom.logicalHeight) / rect.height
            // Centering an even source on an odd-sized drawable can land on
            // half pixels. Snap native scale so each texel maps to exactly one pixel.
            let snap = abs(span - 1) < 0.00001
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
            slot.readers += 1
            inFlight += 1
            pending = false
            forceRedraw = false
            return (slot, generation, uniforms)
        }
        guard let (slot, session, uniforms) = state else {
            encoder.endEncoding()
            return nil
        }

        var params = uniforms
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&params, length: MemoryLayout<Uniforms>.size, index: 0)
        encoder.setFragmentTexture(slot.texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.setFragmentBytes(&params, length: MemoryLayout<Uniforms>.size, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        cmd.addCompletedHandler { [weak self, slot] command in
            guard let self else { return }
            self.textureLock.withLock {
                slot.readers -= 1
                guard self.generation == session else { return }
                self.inFlight -= 1
                if command.status == .error {
                    self.dropped += 1
                    self.forceRedraw = true
                }
            }
        }
        if let drawable {
            drawable.addPresentedHandler { [weak self] frame in
                guard let self, frame.presentedTime > 0 else { return }
                self.textureLock.withLock {
                    if self.generation == session { self.presented += 1 }
                }
            }
            cmd.present(drawable)
        }
        cmd.commit()
        return cmd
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
    let onSmartBack: () -> Void
    let onToggleFullScreen: () -> Void
    let onToggleAlwaysOnTop: () -> Void
    let onToggleFillMode: () -> Void
    let onPointerActivity: () -> Void
    let onUserInteraction: () -> Void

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
        view.onSmartBack = onSmartBack
        view.onToggleFullScreen = onToggleFullScreen
        view.onToggleAlwaysOnTop = onToggleAlwaysOnTop
        view.onToggleFillMode = onToggleFillMode
        view.onPointerActivity = onPointerActivity
        view.onUserInteraction = onUserInteraction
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
    var onUserInteraction: (() -> Void)?

    private var isMouseDragging = false
    private var lastMousePanelPoint: (x: Int, y: Int)?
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

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        let center = NotificationCenter.default
        windowObservers.forEach { center.removeObserver($0) }
        windowObservers.removeAll()
        guard let win = window else {
            releaseAllActiveTouches()
            return
        }
        refreshScreen()
        windowObservers.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification, object: win, queue: .main
        ) { [weak self] _ in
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
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshScreen()
    }

    private func refreshScreen() {
        guard let win = window else { return }
        let fps = win.screen?.maximumFramesPerSecond ?? 60
        preferredFramesPerSecond = fps > 0 ? fps : 60
        layer?.contentsScale = win.backingScaleFactor
        let size = convertToBacking(bounds).size
        if size.width > 0, size.height > 0, drawableSize != size {
            drawableSize = size
        }
        frameRenderer?.requestRedraw()
    }

    deinit {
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

    func sendHardwareTap(u: CGFloat, v: CGFloat, doubleTap: Bool = false) {
        guard let renderer = frameRenderer, let videoClient else { return }
        DispatchQueue.global(qos: .userInteractive).async {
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
        // If trackpad finger #1 was still active, release it cleanly before starting mouse finger #0!
        if isTrackpadSwiping {
            releaseTrackpadFinger(applyFlingImpulse: false)
        }
        guard let pt = panelPoint(from: event.locationInWindow) else { return }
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
            videoClient?.sendPanelTouch(x: pt.x, y: pt.y, pressure: 0, identifier: 0)
            onUserInteraction?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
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
            DispatchQueue.global(qos: .userInteractive).async {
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

        let isLandscape = (frameRenderer?.androidRotation == 1 || frameRenderer?.androidRotation == 3)
        switch event.keyCode {
        case 125: sendHardwareSwipe(fromV: 0.78, toV: 0.22) // Down -> Next episode
        case 126: sendHardwareSwipe(fromV: 0.24, toV: 0.78) // Up -> Prev episode
        case 123: if isLandscape { sendHardwareTap(u: 0.22, v: 0.5, doubleTap: true) } // Left in landscape -> Rewind
        case 124: if isLandscape { sendHardwareTap(u: 0.78, v: 0.5, doubleTap: true) } // Right in landscape -> Fast-forward
        case 49: sendHardwareTap(u: 0.5, v: 0.5) // Space -> Play / Pause
        case 53: onSmartBack?()
        case 51:
            if controlClient != nil { controlClient?.sendKeycode(67) }
            else { videoClient?.sendHardwareKey(evdevCode: 14) }
        case 36, 76:
            if controlClient != nil { controlClient?.sendKeycode(66) }
            else { videoClient?.sendHardwareKey(evdevCode: 28) }
        default:
            if let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ $0.value >= 32 }) {
                controlClient?.sendText(chars)
            }
        }
    }
}
