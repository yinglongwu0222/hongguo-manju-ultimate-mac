import Foundation
import XCTest
@testable import HongguoManjuMac

final class RuntimeTests: XCTestCase {
    func testAVDNameMustMatchTheFirstReplyLineExactly() {
        let name = RuntimeConfig.defaultAVDName
        XCTAssertTrue(AndroidCLIAdapter.isDedicatedAVD("\(name)\r\nOK\r\n"))
        XCTAssertTrue(AndroidCLIAdapter.isDedicatedAVD(name))
        for reply in ["", "OK", "\(name)_copy\nOK", "Other_AVD\n\(name)", "KO: \(name)"] {
            XCTAssertFalse(AndroidCLIAdapter.isDedicatedAVD(reply), reply)
        }
    }

    func testVolumeReadbackUsesReportedLevelInsteadOfRequestedLevelOrRange() {
        let output = """
        [V] will set volume to index=15
        [V] volume is 5 in range [0..15]
        """
        XCTAssertEqual(AndroidCLIAdapter.musicVolume(in: output), 5)
        let speaker = """
        - STREAM_MUSIC:
           Min: 0
           Max: 15
           streamVolume:15
           Current: 2 (speaker): 15, 40000000 (default): 5
        """
        XCTAssertEqual(AndroidCLIAdapter.musicVolume(in: speaker), 15)
        XCTAssertEqual(AndroidCLIAdapter.musicVolume(in: "   streamVolume: 0"), 0)
        XCTAssertNil(AndroidCLIAdapter.musicVolume(in: "streamVolume: unavailable"))
        XCTAssertNil(AndroidCLIAdapter.musicVolume(in: "[V] will set volume to index=15"))
    }

    func testRotationAndModalWindowsFromOneDump() throws {
        // Android 14 lists each animator both in the summary and in the details.
        let root = """
            mCurrentFocus=Window{abc u0 com.kylin.read/.MainFragmentActivity}
            Window #2: WindowStateAnimator{abc com.kylin.read/.MainFragmentActivity}
                WindowStateAnimator{abc com.kylin.read/.MainFragmentActivity}:
        """
        for (index, degrees) in [0, 90, 180, 270].enumerated() {
            let dump = "\(root)\nmCurrentRotation=ROTATION_\(degrees) mLastOrientation=ROTATION_90"
            let state = try XCTUnwrap(AndroidCLIAdapter.displayAndFocusState(in: dump))
            XCTAssertEqual(state.rotation, index)
            XCTAssertTrue(state.isHongguoForeground)
            XCTAssertTrue(state.isRootHomeFeed)

            let modal = dump + "\n    WindowStateAnimator{def com.kylin.read/.Comments}:"
            let comments = try XCTUnwrap(AndroidCLIAdapter.displayAndFocusState(in: modal))
            XCTAssertFalse(comments.isRootHomeFeed)
            XCTAssertTrue(comments.isHongguoForeground)
        }
    }

    func testLauncherAndIncompleteWindowSnapshots() throws {
        let focus = "mCurrentFocus=Window{abc u0 com.android.launcher3/.QuickstepLauncher}"
        let launcher = try XCTUnwrap(AndroidCLIAdapter.displayAndFocusState(in: "\(focus)\nmCurrentRotation=0"))
        XCTAssertFalse(launcher.isHongguoForeground)
        XCTAssertFalse(launcher.isRootHomeFeed)
        for incomplete in [
            "", focus, "mCurrentRotation=ROTATION_90",
            "mCurrentFocus=null\nmCurrentRotation=ROTATION_0",
            "\(focus)\nmCurrentRotation=ROTATION_999"
        ] {
            XCTAssertNil(AndroidCLIAdapter.displayAndFocusState(in: incomplete), incomplete)
        }
    }

    func testOlderConfigurationKeepsPreferencesAndDefaultsMissingFields() throws {
        let legacy = """
        {
          "resolution": "1080x2160", "cpuCores": 6, "ramMB": 6144, "gpuMode": "host",
          "autoFullScreenOnLandscape": false, "alwaysOnTop": true, "enableAudio": false,
          "autoCropLandscapeTo169": false, "fillEntireScreenInFullScreen": false
        }
        """
        let decoder = JSONDecoder()
        let defaults = RuntimeConfig()
        XCTAssertEqual(try decoder.decode(RuntimeConfig.self, from: Data("{}".utf8)), defaults)
        let decoded = try decoder.decode(RuntimeConfig.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.resolution, .fhd189)
        XCTAssertEqual(decoded.cpuCores, 6)
        XCTAssertTrue(decoded.alwaysOnTop)
        XCTAssertFalse(decoded.autoFullScreenOnLandscape)
        XCTAssertFalse(decoded.enableAudio)
        XCTAssertEqual(decoded.volumeBoost, defaults.volumeBoost)
        XCTAssertEqual(decoded.casStrength, defaults.casStrength)
        XCTAssertEqual(decoded.enableCasSharpening, defaults.enableCasSharpening)
        XCTAssertEqual(decoded.landscapeDisplayMode, defaults.landscapeDisplayMode)
        XCTAssertEqual(decoded.keepAliveInDockOnClose, defaults.keepAliveInDockOnClose)
    }

    func testLegacyScreenSizesMigrateWithoutResettingOtherPreferences() throws {
        let migrations: [(String, RuntimeConfig.ResolutionPreset)] = [
            ("720x1600", .fast189),
            ("1080x1920", .fhd189)
        ]
        for (oldSize, preset) in migrations {
            let json = """
            {
              "resolution": "\(oldSize)", "cpuCores": 4, "enableAudio": false,
              "alwaysOnTop": true, "maxFPS": 60, "videoBitrateMbps": 10
            }
            """
            let config = try JSONDecoder().decode(RuntimeConfig.self, from: Data(json.utf8))
            XCTAssertEqual(config.resolution, preset)
            XCTAssertEqual(config.cpuCores, 4)
            XCTAssertFalse(config.enableAudio)
            XCTAssertTrue(config.alwaysOnTop)
        }
    }

    func testPlaybackSettingsSurviveUpgradeAndRoundTrip() throws {
        let json = """
        {
          "resolution": "1260x2520", "volumeBoost": 0.8, "casStrength": 0.35,
          "enableCasSharpening": false, "landscapeDisplayMode": "crop169",
          "keepAliveInDockOnClose": false
        }
        """
        let decoder = JSONDecoder()
        let config = try decoder.decode(RuntimeConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.resolution, .uhd189)
        XCTAssertEqual(config.volumeBoost, 0.8)
        XCTAssertEqual(config.casStrength, 0.35)
        XCTAssertFalse(config.enableCasSharpening)
        XCTAssertEqual(config.landscapeDisplayMode, .crop169)
        XCTAssertFalse(config.keepAliveInDockOnClose)
        let saved = try JSONEncoder().encode(config)
        XCTAssertEqual(try decoder.decode(RuntimeConfig.self, from: saved), config)
    }

    func testPresetsKeepTheSamePortraitAspectAndLogicalWidth() {
        for preset in RuntimeConfig.ResolutionPreset.allCases {
            XCTAssertEqual(preset.rawValue, "\(preset.width)x\(preset.height)")
            XCTAssertEqual(preset.height, preset.width * 2)
            XCTAssertGreaterThan(preset.density, 0)
            XCTAssertEqual(preset.width * 420, preset.density * 1080)
        }
    }

    func testEmulatorTuningStripsUnusedSubsystemsWhilePreservingAVAndQuality() {
        var config = RuntimeConfig()
        XCTAssertEqual(config.resolution, .fhd189)
        XCTAssertEqual(config.ramMB, 3072)
        XCTAssertGreaterThanOrEqual(config.cpuCores, 4)

        let args = AndroidCLIAdapter.emulatorArguments(config: config)
        XCTAssertTrue(args.contains("-no-metrics"))
        XCTAssertTrue(args.contains("-no-sim"))
        XCTAssertTrue(args.contains("-no-passive-gps"))
        XCTAssertTrue(args.contains("-no-location-ui"))
        XCTAssertTrue(args.contains("-no-cache"))
        XCTAssertTrue(args.contains("-no-audio"))
        XCTAssertTrue(args.contains("-gpu"))
        XCTAssertTrue(args.contains("host"))
        let featureIndex = args.firstIndex(of: "-feature")
        XCTAssertNotNil(featureIndex)
        let features = featureIndex.map { args[$0 + 1] } ?? ""
        for required in [
            "-GLPipeChecksum", "-Vulkan", "-WiFiPacketStream", "-BluetoothEmulation",
            "-ModemSimulator", "-QuickbootFileBacked", "-XrModeUI", "-CarVHalTable"
        ] {
            XCTAssertTrue(features.contains(required), "Missing expected feature flag \(required)")
        }
        // Never disable LogcatPipe/VirtconsoleLogcat (causes guest goldfish-logcat init crash loop).
        XCTAssertFalse(features.contains("-LogcatPipe"))
        XCTAssertFalse(features.contains("-VirtconsoleLogcat"))

        let overrides3G = AndroidCLIAdapter.avdConfigOverrides(config: config)
        XCTAssertEqual(overrides3G["hw.audioOutput"], "yes")
        XCTAssertEqual(overrides3G["hw.gpu.enabled"], "yes")
        XCTAssertEqual(overrides3G["hw.sensors.orientation"], "yes")
        XCTAssertEqual(overrides3G["hw.lcd.vsync"], "60")
        XCTAssertEqual(overrides3G["hw.keyboard.lid"], "no")
        XCTAssertEqual(overrides3G["hw.gps"], "no")
        XCTAssertEqual(overrides3G["hw.gsmModem"], "no")
        XCTAssertEqual(overrides3G["hw.sdCard"], "no")
        XCTAssertEqual(overrides3G["hw.ramSize"], "3072")
        XCTAssertEqual(overrides3G["vm.heapSize"], "512")

        config.ramMB = 4096
        XCTAssertEqual(AndroidCLIAdapter.avdConfigOverrides(config: config)["vm.heapSize"], "768")

        let disabled = Set(AndroidCLIAdapter.disabledGuestPackages)
        for critical in [
            RuntimeConfig.androidPackageName,
            "com.android.phone",
            "com.android.webview",
            "com.android.systemui",
            "com.android.launcher3",
            "com.android.settings",
            "com.android.networkstack",
            "com.android.providers.media",
            "com.android.providers.media.module",
            "com.android.providers.downloads",
            "com.android.externalstorage",
            "com.android.keychain",
            "com.android.se",
            "com.android.packageinstaller",
            "com.android.permissioncontroller"
        ] {
            XCTAssertFalse(disabled.contains(critical), "Must never disable critical package \(critical)")
        }
    }
}
