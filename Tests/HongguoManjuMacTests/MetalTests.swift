import Metal
import XCTest
@testable import HongguoManjuMac

final class MetalTests: XCTestCase {
    private func render(_ renderer: MetalFrameRenderer, width: Int, height: Int) throws -> [UInt8] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let output = try XCTUnwrap(MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].storeAction = .store
        let command = try XCTUnwrap(renderer.render(to: pass))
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
}
