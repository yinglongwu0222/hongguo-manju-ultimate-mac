import Metal
import XCTest
@testable import HongguoManjuMac

final class MetalTests: XCTestCase {
    private func render(_ renderer: MetalFrameRenderer, width: Int, height: Int,
                        viewport: CGSize? = nil) throws -> [UInt8] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let output = try XCTUnwrap(MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        pass.colorAttachments[0].storeAction = .store
        let command = try XCTUnwrap(renderer.render(to: pass, viewport: viewport))
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        output.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return pixels
    }

    func testSnapshotSurvivesSourceOverwriteAndMatchesTouchesAfterRotation() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Requires Metal")
        let renderer = MetalFrameRenderer()
        renderer.sharpenStrength = 0
        let rgba = UnsafeMutablePointer<UInt8>.allocate(capacity: 8 * 16 * 4)
        defer { rgba.deallocate() }
        renderer.attachMmap(pointer: rgba, length: 8 * 16 * 4)
        defer { renderer.detachMmap() }
        for i in 0..<(8 * 16) {
            rgba[i * 4] = UInt8(i % 8)
            rgba[i * 4 + 1] = UInt8(i / 8)
            rgba[i * 4 + 2] = 200
            rgba[i * 4 + 3] = 255
        }
        renderer.uploadFrame(MmapVideoFrame(width: 8, height: 16, rotation: 0, sequence: 1,
                                             bytes: rgba, byteCount: 8 * 16 * 4))
        memset(rgba, 0, 8 * 16 * 4)
        for rotation in 0...3 {
            renderer.androidRotation = rotation
            let (w, h) = rotation.isMultiple(of: 2) ? (8, 16) : (16, 8)
            let bgra = try render(renderer, width: w, height: h)
            XCTAssertEqual(bgra[2], [0, 7, 7, 0][rotation])
            XCTAssertEqual(bgra[1], [0, 0, 15, 15][rotation])
            for i in 0..<(w * h) {
                let pt = renderer.panelPoint(
                    fromLogicalU: (CGFloat(i % w) + 0.5) / CGFloat(w),
                    v: (CGFloat(i / w) + 0.5) / CGFloat(h)
                )
                let offset = i * 4
                XCTAssertEqual(Array(bgra[offset..<(offset + 4)]), [200, UInt8(pt.y), UInt8(pt.x), 255])
            }
        }
    }

    func testCheckerboardReductionSuppressesAliasing() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Requires Metal")
        let renderer = MetalFrameRenderer()
        var rgba = [UInt8](repeating: 255, count: 36 * 72 * 4)
        for i in 0..<(36 * 72) where (i + i / 36).isMultiple(of: 2) {
            rgba[i * 4] = 0
            rgba[i * 4 + 1] = 0
            rgba[i * 4 + 2] = 0
        }
        try rgba.withUnsafeMutableBytes { raw in
            let ptr = try XCTUnwrap(raw.baseAddress)
            renderer.attachMmap(pointer: ptr, length: raw.count)
            defer { renderer.detachMmap() }
            for seq: UInt32 in 1...2 {
                renderer.uploadFrame(MmapVideoFrame(width: 36, height: 72, rotation: 0, sequence: seq,
                                                     bytes: ptr, byteCount: raw.count))
            }
            XCTAssertEqual(renderer.stats().dropped, 1)
            let bgra = try render(renderer, width: 20, height: 40)
            let maxDeviation = stride(from: 0, to: bgra.count, by: 4).map { abs(Int(bgra[$0]) - 128) }.max()
            XCTAssertLessThan(try XCTUnwrap(maxDeviation), 16)
        }
    }

    private func withPanel(_ test: (MetalFrameRenderer, (UInt8) -> Void) throws -> Void) throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Requires Metal")
        let renderer = MetalFrameRenderer()
        // 18 pixels exercises padded Metal rows on Apple silicon.
        let count = 18 * 36 * 4
        let pixels = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
        defer { pixels.deallocate() }
        renderer.attachMmap(pointer: pixels, length: count)
        defer { renderer.detachMmap() }
        var sequence: UInt32 = 0
        try test(renderer) { value in
            sequence += 1
            memset(pixels, Int32(value), count)
            for i in stride(from: 3, to: count, by: 4) { pixels[i] = 255 }
            renderer.uploadFrame(.init(width: 18, height: 36, rotation: 0, sequence: sequence,
                                       bytes: pixels, byteCount: count))
        }
    }

    func testColdLaunchRecognizesEmptySurfacesButPreservesDimContent() throws {
        try withPanel { renderer, upload in
            XCTAssertTrue(renderer.isBlankLaunchSurface())
            upload(0)
            XCTAssertTrue(renderer.isBlankLaunchSurface())
            upload(255)
            XCTAssertTrue(renderer.isBlankLaunchSurface())
            upload(8)
            XCTAssertFalse(renderer.isBlankLaunchSurface())
        }
    }

    func testRotationPreservesTheOldImageUntilTheFirstLiveFrame() throws {
        try withPanel { renderer, upload in
            upload(180)
            let portrait = try render(renderer, width: 18, height: 36)
            renderer.beginRotationTransition()
            upload(0)
            renderer.androidRotation = 1
            upload(0)
            XCTAssertEqual(try render(renderer, width: 18, height: 36), portrait)
            XCTAssertEqual(renderer.activeDisplayGeometry(viewBounds: .zero).rotationMode, 0)
            upload(7) // A dim scene is still content.
            let landscape = try render(renderer, width: 36, height: 18)
            XCTAssertEqual(renderer.activeDisplayGeometry(viewBounds: .zero).rotationMode, 1)
            XCTAssertEqual(landscape.prefix(4), [7, 7, 7, 255])
            XCTAssertEqual(landscape.suffix(4), [7, 7, 7, 255])
            upload(0) // Unrelated cuts to black must still be displayed.
            XCTAssertEqual(try render(renderer, width: 36, height: 18).prefix(4), [0, 0, 0, 255])
        }
    }

    func testSystemBarsDoNotRevealAnOtherwiseClearedPlayerDuringRotation() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Requires Metal")
        let renderer = MetalFrameRenderer()
        var rgba = [UInt8](repeating: 255, count: 40 * 80 * 4)
        try rgba.withUnsafeMutableBytes { raw in
            let ptr = try XCTUnwrap(raw.baseAddress)
            renderer.attachMmap(pointer: ptr, length: raw.count)
            defer { renderer.detachMmap() }
            renderer.uploadFrame(.init(width: 40, height: 80, rotation: 0, sequence: 1,
                                       bytes: ptr, byteCount: raw.count))
            let portrait = try render(renderer, width: 40, height: 80)
            renderer.beginRotationTransition()
            renderer.androidRotation = 1
            memset(ptr + 40 * 4 * 4, 0, 40 * 72 * 4)
            renderer.uploadFrame(.init(width: 40, height: 80, rotation: 1, sequence: 2,
                                       bytes: ptr, byteCount: raw.count))
            XCTAssertEqual(try render(renderer, width: 40, height: 80), portrait)
        }
    }

    func testTransitionExpiresWithoutAnotherFrame() throws {
        try withPanel { renderer, upload in
            upload(196)
            _ = try render(renderer, width: 18, height: 36)
            renderer.beginRotationTransition()
            renderer.androidRotation = 1
            upload(0)
            Thread.sleep(forTimeInterval: 0.50)
            let black = try render(renderer, width: 36, height: 18)
            XCTAssertEqual(black.prefix(4), [0, 0, 0, 255])
            XCTAssertEqual(renderer.activeDisplayGeometry(viewBounds: .zero).rotationMode, 1)
        }
    }

    func testResizeProjectsContentToTheVisibleViewportDuringDrawableReuse() throws {
        try withPanel { renderer, upload in
            renderer.androidRotation = 1
            upload(128)
            // AppKit still owns a portrait drawable, but the window has become square.
            let pixels = try render(renderer, width: 32, height: 64, viewport: CGSize(width: 96, height: 96))
            let geometry = renderer.activeDisplayGeometry(viewBounds: CGRect(x: 0, y: 0, width: 96, height: 96))
            XCTAssertEqual(geometry.drawRect, CGRect(x: 0, y: 24, width: 96, height: 48))
            for y in 0..<64 {
                XCTAssertEqual(pixels[(y * 32 + 16) * 4], (16..<48).contains(y) ? 128 : 0)
            }
            renderer.requestRedraw()
            let final = try render(renderer, width: 96, height: 48)
            XCTAssertEqual(final.prefix(4), [128, 128, 128, 255])
            XCTAssertEqual(final.suffix(4), [128, 128, 128, 255])
        }
    }

    func testAreaReductionFastPathPreservesAccuracyAcrossAllDownscaleRatios() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Requires Metal")
        let renderer = MetalFrameRenderer()
        renderer.sharpenStrength = 0
        let srcW = 108, srcH = 216
        var rgba = [UInt8](repeating: 0, count: srcW * srcH * 4)
        for y in 0..<srcH {
            for x in 0..<srcW {
                let i = (y * srcW + x) * 4
                // Smooth linear ramp exercises pair2.x==0, pair2.y==0, and 4-tap branches without seams.
                rgba[i] = UInt8(x * 2)
                rgba[i + 1] = UInt8(min(255, y))
                rgba[i + 2] = 120
                rgba[i + 3] = 255
            }
        }
        try rgba.withUnsafeMutableBytes { raw in
            let ptr = try XCTUnwrap(raw.baseAddress)
            renderer.attachMmap(pointer: ptr, length: raw.count)
            defer { renderer.detachMmap() }
            renderer.uploadFrame(.init(width: srcW, height: srcH, rotation: 0, sequence: 1,
                                       bytes: ptr, byteCount: raw.count))
            for (dstW, dstH) in [(86, 172), (60, 120), (40, 80), (30, 60)] {
                renderer.requestRedraw()
                let bgra = try render(renderer, width: dstW, height: dstH)
                for y in 2..<(dstH - 2) {
                    for x in 2..<(dstW - 2) {
                        let offset = (y * dstW + x) * 4
                        let expectedR = (Double(x) + 0.5) / Double(dstW) * Double(srcW) * 2.0 - 1.0
                        let expectedG = (Double(y) + 0.5) / Double(dstH) * Double(srcH) - 0.5
                        XCTAssertLessThan(abs(Double(bgra[offset + 2]) - expectedR), 3.0)
                        XCTAssertLessThan(abs(Double(bgra[offset + 1]) - expectedG), 3.0)
                        XCTAssertEqual(bgra[offset], 120)
                    }
                }
            }
        }
    }

    func testSmartTrueFullscreenExpandsForRightDrawerAndIgnoresTopDanmaku() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Requires Metal")
        let renderer = MetalFrameRenderer()
        renderer.androidRotation = 1
        renderer.autoCropLandscapeTo169 = true
        renderer.fillEntireScreen = true

        // Raw portrait panel 108x216 -> landscape 216x108 (18:9).
        let w = 108, h = 216
        var rgba = [UInt8](repeating: 0, count: w * h * 4)

        try rgba.withUnsafeMutableBytes { raw in
            let ptr = try XCTUnwrap(raw.baseAddress)
            let pixels = raw.bindMemory(to: UInt8.self)
            func paintLogical(uRange: ClosedRange<Double>, vRange: ClosedRange<Double>, value: UInt8) {
                for y in 0..<h {
                    for x in 0..<w {
                        // Inverse of rotation 1 (texU = 1 - v, texV = u => u = texV, v = 1 - texU)
                        let u = (Double(y) + 0.5) / Double(h)
                        let v = 1.0 - (Double(x) + 0.5) / Double(w)
                        if uRange.contains(u) && vRange.contains(v) {
                            let i = (y * w + x) * 4
                            pixels[i] = value; pixels[i + 1] = value; pixels[i + 2] = value; pixels[i + 3] = 255
                        }
                    }
                }
            }

            renderer.attachMmap(pointer: ptr, length: raw.count)
            defer { renderer.detachMmap() }
            var seq: UInt32 = 0
            func push() {
                seq += 1
                renderer.uploadFrame(.init(width: w, height: h, rotation: 1, sequence: seq,
                                           bytes: ptr, byteCount: raw.count))
            }

            // 1. Clean 16:9 video centered inside 18:9 + top danmaku crossing right margin.
            paintLogical(uRange: 0.06...0.94, vRange: 0.0...1.0, value: 120)
            paintLogical(uRange: 0.90...1.0, vRange: 0.04...0.22, value: 240)
            for _ in 0..<3 { push() }
            let view1610 = CGRect(x: 0, y: 0, width: 1600, height: 1000)
            let gClean = renderer.activeDisplayGeometry(viewBounds: view1610)
            XCTAssertGreaterThan(gClean.uvMinX, 0.05)
            XCTAssertLessThan(gClean.uvMaxX, 0.95)
            XCTAssertGreaterThanOrEqual(gClean.drawRect.height, 999)
            XCTAssertGreaterThan(gClean.drawRect.width, 1600) // True edge-to-edge fill on 16:10.

            // 2. Right-edge 选集 drawer slides open across u = 0.70..1.0, v = 0.0..1.0 (even dark #121212).
            paintLogical(uRange: 0.70...1.0, vRange: 0.0...1.0, value: 18)
            push(); push()
            let gDrawer = renderer.activeDisplayGeometry(viewBounds: view1610)
            XCTAssertEqual(gDrawer.uvMinX, 0)
            XCTAssertEqual(gDrawer.uvMaxX, 1)
            XCTAssertEqual(gDrawer.drawRect.width, 1600, accuracy: 0.5)

            // 3. Drawer closes -> right margin returns to black -> auto-restores true fullscreen.
            _ = memset(ptr, 0, raw.count)
            paintLogical(uRange: 0.06...0.94, vRange: 0.0...1.0, value: 120)
            for _ in 0..<8 { push() }
            let gRestored = renderer.activeDisplayGeometry(viewBounds: view1610)
            XCTAssertGreaterThan(gRestored.uvMinX, 0.05)
            XCTAssertLessThan(gRestored.uvMaxX, 0.95)
        }
    }

    func testNeuralSuperResolutionAndMetalFXUpscaleCleanlyIn10BitAnd8Bit() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Requires Metal")
        }
        let renderer = MetalFrameRenderer()
        renderer.androidRotation = 1
        renderer.autoCropLandscapeTo169 = true
        renderer.fillEntireScreen = true
        renderer.sharpenStrength = 0.65

        // Raw portrait panel 90x180 -> landscape 180x90 (18:9), 16:9 content is 160x90.
        let w = 90, h = 180
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let u = (Double(y) + 0.5) / Double(h)
                let v = 1.0 - (Double(x) + 0.5) / Double(w)
                let i = (y * w + x) * 4
                if u >= 0.055 && u <= 0.945 {
                    // Left half flat mid-gray (120), right half crisp diagonal edge on dark background.
                    let val: UInt8 = u < 0.5 ? 120 : (abs((u - 0.72) - (v - 0.5) * 0.4) < 0.03 ? 230 : 30)
                    rgba[i] = val; rgba[i + 1] = val; rgba[i + 2] = val; rgba[i + 3] = 255
                } else {
                    rgba[i + 3] = 255
                }
            }
        }

        try rgba.withUnsafeMutableBytes { raw in
            let ptr = try XCTUnwrap(raw.baseAddress)
            renderer.attachMmap(pointer: ptr, length: raw.count)
            defer { renderer.detachMmap() }
            renderer.uploadFrame(.init(width: w, height: h, rotation: 1, sequence: 1,
                                       bytes: ptr, byteCount: raw.count))

            // 1. 10-bit .bgr10a2Unorm 2x upscale (320x180, exact 16:9).
            let d10 = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgr10a2Unorm, width: 320, height: 180, mipmapped: false
            )
            d10.usage = .renderTarget
            d10.storageMode = .shared
            let tex10 = try XCTUnwrap(device.makeTexture(descriptor: d10))
            let p10 = MTLRenderPassDescriptor()
            p10.colorAttachments[0].texture = tex10
            p10.colorAttachments[0].loadAction = .clear
            p10.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
            p10.colorAttachments[0].storeAction = .store
            let cmd10 = try XCTUnwrap(renderer.render(to: p10))
            cmd10.waitUntilCompleted()
            XCTAssertEqual(cmd10.status, .completed)

            var packed = [UInt32](repeating: 0, count: 320 * 180)
            tex10.getBytes(&packed, bytesPerRow: 320 * 4, from: MTLRegionMake2D(0, 0, 320, 180), mipmapLevel: 0)
            // Sample flat gray interior (x = 80, y = 90) -> should stay near 120/255 * 1023 = 481 with zero tint drift.
            let sampleFlat = packed[90 * 320 + 80]
            let b10 = Int(sampleFlat & 0x3FF)
            let g10 = Int((sampleFlat >> 10) & 0x3FF)
            let r10 = Int((sampleFlat >> 20) & 0x3FF)
            XCTAssertLessThan(abs(r10 - 481), 16)
            XCTAssertLessThan(abs(g10 - 481), 16)
            XCTAssertLessThan(abs(b10 - 481), 16)

            // 2. 8-bit .bgra8Unorm 2x upscale with enhancement disabled (MetalFX pure path).
            renderer.sharpenStrength = 0
            renderer.requestRedraw()
            let bgra = try render(renderer, width: 320, height: 180)
            let flatOffset = (90 * 320 + 80) * 4
            XCTAssertLessThan(abs(Int(bgra[flatOffset]) - 120), 4)
            XCTAssertLessThan(abs(Int(bgra[flatOffset + 1]) - 120), 4)
            XCTAssertLessThan(abs(Int(bgra[flatOffset + 2]) - 120), 4)
        }
    }
}
