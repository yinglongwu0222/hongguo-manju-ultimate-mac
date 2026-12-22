import Foundation
import XCTest
@testable import HongguoManjuMac

final class ShutdownTests: XCTestCase {
    private let nameReply = RuntimeConfig.defaultAVDName + "\r\nOK\r\n"

    func testPausedGuestResumesAndSyncsBeforeQuit() {
        var commands: [String] = []
        let requested = EmulatorShutdown.flushAndStop { args, _ in
            let command = args.joined(separator: " ")
            commands.append(command)
            switch command {
            case "emu avd name": return nameReply
            case "emu avd status": return "virtual device is stopped\r\nOK\r\n"
            default: return ""
            }
        }
        XCTAssertTrue(requested)
        XCTAssertEqual(commands, [
            "emu avd name", "emu avd status", "emu avd name", "emu avd start",
            "shell sync", "emu avd name", "emu kill"
        ])
    }

    func testUnknownTargetNeverReceivesGuestCommands() {
        for reply in [nil, "", "Unrelated_AVD\nOK", "\(RuntimeConfig.defaultAVDName)_copy\nOK"] {
            var commands: [[String]] = []
            let requested = EmulatorShutdown.flushAndStop { args, _ in
                commands.append(args)
                return reply
            }
            XCTAssertFalse(requested)
            XCTAssertEqual(commands, [["emu", "avd", "name"]])
        }
    }

    func testSerialReusedDuringSyncDoesNotReceiveKill() {
        var synced = false
        let requested = EmulatorShutdown.flushAndStop { args, _ in
            switch args {
            case ["emu", "avd", "name"]: return synced ? "Different_AVD" : nameReply
            case ["emu", "avd", "status"]: return "running"
            case ["shell", "sync"]:
                synced = true
                return nil
            default:
                XCTFail("Unexpected guest command \(args)")
                return nil
            }
        }
        XCTAssertTrue(synced)
        XCTAssertFalse(requested)
    }

    func testShutdownCommandReturnsShortRepliesAndBoundsHungProcesses() {
        XCTAssertEqual(EmulatorShutdown.command("/bin/echo", ["OK"], environment: [:], timeout: 1), "OK\n")
        let start = ContinuousClock.now
        XCTAssertNil(EmulatorShutdown.command("/bin/sleep", ["5"], environment: [:], timeout: 0.1))
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }
}
