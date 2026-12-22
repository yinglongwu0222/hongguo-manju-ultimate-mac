import Foundation
import XCTest
@testable import HongguoManjuMac

final class APKUpdaterTests: XCTestCase {
    func testVersionHintIsNotAnInstallationReceipt() throws {
        let version = "7.4.9.32"
        XCTAssertEqual(APKUpdater.parseVersion(from: "release_v23523_74932_arm.apk"), version)
        XCTAssertEqual(APKUpdater.parseVersion(from: "release_74932.apk"), version)
        XCTAssertNil(APKUpdater.parseVersion(from: "release_749321_arm.apk"))
        XCTAssertNil(APKUpdater.parseVersion(from: "unknown.apk"))
        let old = "7.4.9.8"
        XCTAssertThrowsError(try APKUpdater.verifiedVersion(nil, previous: old, expected: version))
        XCTAssertThrowsError(try APKUpdater.verifiedVersion(old, previous: old, expected: version))
        XCTAssertThrowsError(try APKUpdater.verifiedVersion(old, previous: version, expected: nil))
        XCTAssertEqual(try APKUpdater.verifiedVersion(version, previous: old, expected: version), version)
        XCTAssertEqual(try APKUpdater.verifiedVersion(old, previous: old, expected: nil), old)
    }

    func testFailedImportAndPromotionPreserveExistingFiles() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let cache = folder.appendingPathComponent("latest.apk")
        let imported = folder.appendingPathComponent("user.apk")
        let stage = folder.appendingPathComponent(".hongguo-test.apk")
        let old = Data("old".utf8), invalid = Data("<html>error</html>".utf8)
        try old.write(to: cache)
        try invalid.write(to: imported)
        XCTAssertThrowsError(try APKUpdater.stage(imported, moving: false, directory: folder))
        XCTAssertThrowsError(try APKUpdater.promote(imported, to: cache))
        XCTAssertThrowsError(try APKUpdater.promote(stage, to: cache))
        XCTAssertEqual(try Data(contentsOf: cache), old)
        XCTAssertEqual(try Data(contentsOf: imported), invalid)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path).sorted(), ["latest.apk", "user.apk"])

        let new = Data("updated".utf8)
        try new.write(to: stage)
        try APKUpdater.promote(stage, to: cache)
        XCTAssertEqual(try Data(contentsOf: cache), new)
        XCTAssertFalse(fm.fileExists(atPath: stage.path))
    }

    func testBinaryManifestReadsRootAttributeAndRejectsBrokenOffsets() {
        for utf8 in [true, false] {
            var data = manifest(utf8: utf8)
            XCTAssertEqual(APKUpdater.manifestPackage(data), "com.kylin.read")
            XCTAssertNil(APKUpdater.manifestPackage(data.dropLast()))
            // First string offset points outside the string pool.
            data.replaceSubrange(36..<40, with: [255, 255, 255, 255])
            XCTAssertNil(APKUpdater.manifestPackage(data))
        }
    }

    // Android binary XML string pool and start tag for <manifest package="com.kylin.read">.
    private func manifest(utf8: Bool) -> Data {
        func u16(_ n: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8)] }
        func u32(_ n: Int) -> [UInt8] { u16(n) + u16(n >> 16) }
        var offsets = [UInt8](), strings = [UInt8]()
        for name in ["manifest", "package", "com.kylin.read"] {
            offsets += u32(strings.count)
            if utf8 {
                strings += [UInt8(name.count), UInt8(name.count)] + name.utf8 + [0]
            } else {
                strings += u16(name.count) + name.utf16.flatMap { u16(Int($0)) } + u16(0)
            }
        }
        while strings.count % 4 != 0 { strings.append(0) }
        var body = u16(1) + u16(28) + u32(40 + strings.count)
        body += u32(3) + u32(0) + u32(utf8 ? 0x100 : 0)
        body += u32(40) + u32(0) + offsets + strings
        body += u16(0x102) + u16(16) + u32(56) + u32(1) + u32(-1)
        body += u32(-1) + u32(0) + u16(20) + u16(20)
        body += u16(1) + u16(0) + u16(0) + u16(0)
        body += u32(-1) + u32(1) + u32(2)
        body += u16(8) + [0, 3] + u32(2)
        return Data(u16(3) + u16(8) + u32(body.count + 8) + body)
    }
}
