import Foundation
import XCTest
@testable import HongguoManjuMac

final class CommandTests: XCTestCase, @unchecked Sendable {
    func testFastRepliesSurviveImmediateExit() async throws {
        let cli = AndroidCLIAdapter()
        for i in 1...40 {
            let reply = try await cli.run(executable: "/bin/sh", arguments: [
                "-c", "echo \(61000 + i); echo diagnostic >&2"
            ])
            XCTAssertEqual(reply.exitCode, 0)
            XCTAssertEqual(reply.stdout, "\(61000 + i)\n")
            XCTAssertEqual(reply.stderr, "diagnostic\n")
        }
    }

    func testLargeDuplexPipesDrainBeforeReturning() async throws {
        let input = String(repeating: "测试123", count: 40_000)
        let reply = try await AndroidCLIAdapter().run(
            executable: "/bin/sh", arguments: ["-c", "/usr/bin/tee /dev/stderr"],
            stdinText: input, timeoutSeconds: 5
        )
        XCTAssertTrue(reply.isSuccess)
        XCTAssertEqual(reply.stdout.utf8.count, input.utf8.count)
        XCTAssertEqual(reply.stderr.utf8.count, input.utf8.count)
        XCTAssertTrue(reply.stdout == input && reply.stderr == input)
    }

    func testForwardRecoveryOnlyMatchesExactDeviceAndSession() {
        let serial = "emulator-5554"
        let remote = "localabstract:scrcpy_00123456"
        let unrelated = """
        emulator-5556 tcp:123 \(remote)
        \(serial) tcp:1234 \(remote)1
        \(serial) tcp:0 \(remote)
        \(serial) tcp:99999 \(remote)
        \(serial) localabstract:1234 \(remote)
        """
        XCTAssertNil(ScrcpyAudioControlClient.forwardedPort(in: unrelated, serial: serial, remote: remote))
        let list = unrelated + "\r\n\(serial)  tcp:61050\t\(remote)\r\n"
        XCTAssertEqual(ScrcpyAudioControlClient.forwardedPort(in: list, serial: serial, remote: remote), 61050)
    }
}
