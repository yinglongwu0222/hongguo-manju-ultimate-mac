import XCTest
@testable import HongguoManjuMac

final class QualityTests: XCTestCase {
    func testVisibleControlsRequired() {
        let badge = PlaybackQuality.Label(text: "720P", center: CGPoint(x: 0.8, y: 0.9))
        let time = PlaybackQuality.Label(text: "00:01:23", center: CGPoint(x: 0.84, y: 0.8))
        XCTAssertEqual(PlaybackQuality.decide([badge]), .unknown)
        XCTAssertEqual(PlaybackQuality.decide([badge, time]), .open(badge.center))
        XCTAssertEqual(PlaybackQuality.decide([.init(text: "1080P", center: badge.center), time]), .alreadySelected)
        XCTAssertEqual(PlaybackQuality.decide([.init(text: "720P", center: .zero), time]), .unknown)
    }

    func testMenuRequiresMultipleAlignedQualityOptions() {
        let items = ["360P", "480P", "540P", "720P", "1080P"].enumerated().map {
            PlaybackQuality.Label(text: $0.element, center: CGPoint(x: 0.86, y: 0.24 + 0.13 * Double($0.offset)))
        }
        XCTAssertEqual(PlaybackQuality.decide([items[4]]), .unknown)
        XCTAssertEqual(PlaybackQuality.decide(Array(items.dropLast())), .unavailable)
        XCTAssertEqual(PlaybackQuality.decide(items), .select(items[4].center))
        XCTAssertEqual(PlaybackQuality.decide(items + [items[3]]), .unknown)
    }
}
