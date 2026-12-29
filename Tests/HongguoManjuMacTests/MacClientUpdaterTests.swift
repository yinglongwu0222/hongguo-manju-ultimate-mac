import Foundation
import XCTest
@testable import HongguoManjuMac

final class MacClientUpdaterTests: XCTestCase {
    func testParseReleaseAcceptsCanonicalGitHubTagURLsAndRejectsUntrustedHosts() throws {
        let valid = try XCTUnwrap(URL(string: "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/v4.2.0"))
        let parsed = try XCTUnwrap(MacClientUpdater.parseRelease(from: valid))
        XCTAssertEqual(parsed.version, "4.2.0")
        XCTAssertEqual(parsed.releaseURL, valid)

        let noPrefix = try XCTUnwrap(URL(string: "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/4.10.1"))
        XCTAssertEqual(MacClientUpdater.parseRelease(from: noPrefix)?.version, "4.10.1")

        let trailingSlash = try XCTUnwrap(URL(string: "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/v4.2.1/"))
        XCTAssertEqual(MacClientUpdater.parseRelease(from: trailingSlash)?.version, "4.2.1")

        let rejected = [
            "http://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/v4.2.0",
            "https://evil.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/v4.2.0",
            "https://github.com.evil.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/v4.2.0",
            "https://github.com/other/repo/releases/tag/v4.2.0",
            "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/latest",
            "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/v4.2.0-beta.1",
            "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/v4.2.0/extra",
            "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/nightly"
        ]
        for raw in rejected {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(MacClientUpdater.parseRelease(from: url), "Should reject \(raw)")
        }
    }

    func testSemanticVersionComparisonHandlesMultiDigitAndMissingPatchComponents() {
        XCTAssertTrue(MacClientUpdater.isNewer(latest: "4.2.0", current: "4.1.1"))
        XCTAssertTrue(MacClientUpdater.isNewer(latest: "4.10.0", current: "4.2.0"))
        XCTAssertTrue(MacClientUpdater.isNewer(latest: "5.0.0", current: "4.9.9"))
        XCTAssertTrue(MacClientUpdater.isNewer(latest: "4.2.1", current: "4.2"))
        XCTAssertFalse(MacClientUpdater.isNewer(latest: "4.2.0", current: "4.2.0"))
        XCTAssertFalse(MacClientUpdater.isNewer(latest: "4.2", current: "4.2.0"))
        XCTAssertFalse(MacClientUpdater.isNewer(latest: "4.1.1", current: "4.2.0"))
        XCTAssertFalse(MacClientUpdater.isNewer(latest: "invalid", current: "4.2.0"))
        XCTAssertFalse(MacClientUpdater.isNewer(latest: "4.2.0", current: "开发版"))
    }

    func testExtractReleaseHandlesBoth302RedirectAnd200FinalURL() throws {
        let latestURL = RuntimeConfig.githubLatestReleaseURL
        let tagURL = try XCTUnwrap(URL(string: "https://github.com/yinglongwu0222/hongguo-manju-ultimate-mac/releases/tag/v4.3.0"))

        let redirectResp = try XCTUnwrap(HTTPURLResponse(
            url: latestURL,
            statusCode: 302,
            httpVersion: "HTTP/2",
            headerFields: ["Location": tagURL.absoluteString]
        ))
        let fromRedirect = try XCTUnwrap(MacClientUpdater.extractRelease(from: redirectResp))
        XCTAssertEqual(fromRedirect.version, "4.3.0")
        XCTAssertEqual(fromRedirect.releaseURL, tagURL)

        let directResp = try XCTUnwrap(HTTPURLResponse(
            url: tagURL,
            statusCode: 200,
            httpVersion: "HTTP/2",
            headerFields: nil
        ))
        XCTAssertEqual(MacClientUpdater.extractRelease(from: directResp)?.version, "4.3.0")

        let notFoundResp = try XCTUnwrap(HTTPURLResponse(
            url: latestURL,
            statusCode: 404,
            httpVersion: "HTTP/2",
            headerFields: nil
        ))
        XCTAssertNil(MacClientUpdater.extractRelease(from: notFoundResp))
    }
}
