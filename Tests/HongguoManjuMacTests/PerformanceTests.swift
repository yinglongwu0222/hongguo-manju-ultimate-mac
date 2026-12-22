import Foundation
import XCTest
@testable import HongguoManjuMac

final class PerformanceTests: XCTestCase {
    func testFreshInstallUsesLightweightResourcesAndKeepsAudioAndSharpening() throws {
        let config = RuntimeConfig()
        XCTAssertEqual(config.resolution, .hdPlus189)
        XCTAssertEqual(config.cpuCores, 2)
        XCTAssertEqual(config.ramMB, 2560)
        XCTAssertTrue(config.enableAudio)
        XCTAssertTrue(config.enableCasSharpening)
        XCTAssertEqual(config.backgroundPolicy, .release)
        XCTAssertTrue(config.pauseWhenCovered)
        XCTAssertEqual(try JSONDecoder().decode(RuntimeConfig.self, from: Data("{}".utf8)), config)
    }

    func testUpgradeAndResourceResetPreserveUserChoices() throws {
        let data = Data("""
        {"cpuCores":4,"ramMB":6144,"resolution":"1080x2160","volumeBoost":1.4,
         "alwaysOnTop":true,"closeBehaviorVersion":1,"keepAliveInDockOnClose":true}
        """.utf8)
        var config = try JSONDecoder().decode(RuntimeConfig.self, from: data)
        XCTAssertEqual(config.cpuCores, 4)
        XCTAssertEqual(config.ramMB, 6144)
        XCTAssertEqual(config.resolution, .fhd189)
        config.backgroundPolicy = .play
        config.pauseWhenCovered = false
        config.useRecommendedResources()
        XCTAssertEqual(config.cpuCores, 2)
        XCTAssertEqual(config.ramMB, 2560)
        XCTAssertEqual(config.resolution, .hdPlus189)
        XCTAssertTrue(config.alwaysOnTop)
        XCTAssertTrue(config.keepAliveInDockOnClose)
        XCTAssertEqual(config.volumeBoost, 1.4)
        XCTAssertEqual(config.backgroundPolicy, .play)
        XCTAssertFalse(config.pauseWhenCovered)
        let saved = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(RuntimeConfig.self, from: saved), config)
    }

    func testVisibleWindowsNeverPauseAndExplicitHidingHasShorterGrace() {
        for policy in RuntimeConfig.BackgroundPolicy.allCases {
            func delay(hidden: Bool = false, mini: Bool = false, visible: Bool = false,
                       covered: Bool = true) -> Duration? {
                policy.pauseDelay(hidden: hidden, minimized: mini, visible: visible, pauseWhenCovered: covered)
            }
            XCTAssertNil(delay(visible: true))
            XCTAssertNil(delay(covered: false))
            XCTAssertEqual(delay(hidden: true, covered: false), policy == .play ? nil : .seconds(1))
            XCTAssertEqual(delay(mini: true), policy == .play ? nil : .seconds(1))
            XCTAssertEqual(delay(), policy == .play ? nil : .seconds(5))
            XCTAssertNil(policy.unloadDelay(automatic: false))
            XCTAssertEqual(policy.unloadDelay(automatic: true), policy == .release ? .seconds(600) : nil)
        }
    }

    func testDiagnosticCountersRejectStaleOrReplacedGuests() {
        let start = PlaybackResources(emulatorPID: 20, timestamp: 2000, cpuTicks: 1500, footprint: 100)
        let end = PlaybackResources(emulatorPID: 20, timestamp: 3000, cpuTicks: 2750, footprint: 200)
        XCTAssertEqual(end.cpuPercent(since: start), 125)
        XCTAssertNil(start.cpuPercent(since: end))
        XCTAssertNil(start.cpuPercent(since: start))
        let replacement = PlaybackResources(emulatorPID: 21, timestamp: 4000, cpuTicks: 3000, footprint: 50)
        XCTAssertNil(replacement.cpuPercent(since: end))
        XCTAssertNil(PlaybackResources.sample(emulatorPID: getpid()))
        XCTAssertNil(PlaybackResources.sample(emulatorPID: -1))
    }
}
