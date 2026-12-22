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

    func testExactRepeatNeedsNoDrawButOneChangedCornerDoes() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Requires Metal")
        for width in [18, 64] { // Padded and aligned linear textures.
            let renderer = MetalFrameRenderer()
            renderer.sharpenStrength = 0
            let height = width * 2
            let count = width * height * 4
            let ptr = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
            defer { ptr.deallocate() }
            memset(ptr, 80, count)
            renderer.attachMmap(pointer: ptr, length: count)
            defer { renderer.detachMmap() }
            func upload(_ sequence: UInt32) {
                renderer.uploadFrame(.init(width: width, height: height, rotation: 0, sequence: sequence,
                                           bytes: ptr, byteCount: count))
            }
            upload(1)
            let first = try render(renderer, width: width, height: height)
            upload(2)
            XCTAssertEqual(renderer.stats().unchanged, 1)
            XCTAssertEqual(renderer.stats().dropped, 0)
            // Redraws requested by the window still work with a static source.
            renderer.requestRedraw()
            XCTAssertEqual(try render(renderer, width: width, height: height), first)
            ptr.storeBytes(of: UInt8(201), toByteOffset: count - 4, as: UInt8.self)
            upload(3)
            XCTAssertEqual(renderer.stats().unchanged, 1)
            let last = try render(renderer, width: width, height: height)
            XCTAssertEqual(last[count - 2], 201)
            renderer.detachMmap()
            renderer.attachMmap(pointer: ptr, length: count)
            upload(4)
            XCTAssertEqual(renderer.stats().unchanged, 0)
            XCTAssertEqual(try render(renderer, width: width, height: height), last)
        }
    }

    func testSamePixelsAfterRotationStillSwitchToNewOrientation() throws {
        try withPanel { renderer, upload in
            upload(111)
            _ = try render(renderer, width: 18, height: 36)
            renderer.beginRotationTransition()
            renderer.androidRotation = 1
            upload(111)
            XCTAssertEqual(renderer.stats().unchanged, 0)
            XCTAssertEqual(renderer.activeDisplayGeometry(viewBounds: .zero).rotationMode, 1)
            _ = try render(renderer, width: 36, height: 18)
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
}
