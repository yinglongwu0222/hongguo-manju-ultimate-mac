import Foundation
import XCTest
@testable import HongguoManjuMac

final class TransitionTests: XCTestCase {
    func testCloseMigrationIsOneTimeAndPreservesPreferences() throws {
        let old = Data(#"{"keepAliveInDockOnClose":true,"cpuCores":6,"casStrength":0.45}"#.utf8)
        var config = try JSONDecoder().decode(RuntimeConfig.self, from: old)
        XCTAssertFalse(RuntimeConfig().keepAliveInDockOnClose)
        XCTAssertFalse(config.keepAliveInDockOnClose)
        XCTAssertEqual(config.cpuCores, 6)
        XCTAssertEqual(config.casStrength, 0.45)
        config.keepAliveInDockOnClose = true
        let saved = try JSONEncoder().encode(config)
        XCTAssertTrue(try JSONDecoder().decode(RuntimeConfig.self, from: saved).keepAliveInDockOnClose)
    }

    func testRapidBackDuringFullScreenIsAppliedOnce() {
        var flow = FullScreenTransition()
        XCTAssertTrue(flow.request(true, current: false))
        flow.started(true)
        XCTAssertFalse(flow.request(false, current: false))
        XCTAssertFalse(flow.request(false, current: true))
        XCTAssertEqual(flow.finished(true), false)
        XCTAssertNil(flow.pending)
        XCTAssertTrue(flow.request(false, current: true))
        XCTAssertNil(flow.finished(false))
    }

    func testNewerFullScreenIntentWins() {
        var flow = FullScreenTransition()
        flow.started(true)
        XCTAssertFalse(flow.request(false, current: true))
        XCTAssertFalse(flow.request(true, current: true))
        XCTAssertNil(flow.finished(true))
        XCTAssertFalse(flow.request(true, current: true))
    }

    func testPartialFocusDoesNotLoseOrientationOrTriggerRelaunch() {
        let state = AndroidCLIAdapter.displaySnapshot(in: "mCurrentFocus=null\n mCurrentRotation=ROTATION_90")
        XCTAssertEqual(state.rotation, 1)
        XCTAssertNil(state.focus)
    }

    func testLaunchHandoffWaitsForSplashButNeverCoversAPermissionPrompt() {
        for focus in ["null", "Window{com.android.launcher3/.Launcher}", "Window{com.kylin.read/.SplashActivity}"] {
            XCTAssertTrue(AndroidCLIAdapter.isStartingWindow("mCurrentFocus=" + focus))
        }
        for focus in ["Window{com.kylin.read/.MainFragmentActivity}", "Window{com.android.permissioncontroller/.Dialog}"] {
            XCTAssertFalse(AndroidCLIAdapter.isStartingWindow("mCurrentFocus=" + focus))
        }
        XCTAssertFalse(AndroidCLIAdapter.isStartingWindow("mCurrentRotation=ROTATION_0"))
    }

    func testReadActualCompilationOfPrimaryAPKOnly() throws {
        let dump = """
        versionName=7.4.9.32
        Dexopt state:
              arm64: [status=speed] [reason=cmdline] [primary-abi]
            known secondary dex files:
              arm64: [status=verify] [reason=unknown] [primary-abi]
        """
        let package = try XCTUnwrap(AndroidCLIAdapter.guestPackage(in: dump))
        XCTAssertEqual(package.version, "7.4.9.32")
        XCTAssertEqual(package.compilation, "speed")
        XCTAssertNil(AndroidCLIAdapter.guestPackage(in: "Unable to find package"))
        XCTAssertNil(AndroidCLIAdapter.guestPackage(in: "versionName=1\nknown secondary dex files:\narm64: [status=speed]")?.compilation)
    }
}
