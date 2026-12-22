import AppKit
import Darwin

/// A quit request owns one cleanup job, whether it came from the window,
/// the Dock, the menu bar, or logout. No host command runs on the UI thread.
final class EmulatorShutdown {
    private let completion = DispatchGroup()

    init(cli: AndroidCLIAdapter, serial: String?, process: Process?) {
        DispatchQueue.global(qos: .userInitiated).async(group: completion) {
            Self.finish(cli: cli, serial: serial, process: process)
        }
    }

    func whenFinished(_ reply: @escaping @MainActor @Sendable () -> Void) {
        completion.notify(queue: .global(qos: .userInitiated)) {
            // AppKit runs a modal event loop after .terminateLater.
            RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                MainActor.assumeIsolated { reply() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    func waitIfNeeded() {
        // Only a fallback for system termination without applicationShouldTerminate.
        _ = completion.wait(timeout: .now() + 10)
    }

    /// Keep a recycled emulator serial from receiving a shutdown command.
    /// The paused guest needs to resume briefly to flush its files.
    static func flushAndStop(_ run: ([String], TimeInterval) -> String?) -> Bool {
        func isOurs() -> Bool {
            guard let reply = run(["emu", "avd", "name"], 0.8) else { return false }
            return AndroidCLIAdapter.isDedicatedAVD(reply)
        }
        guard isOurs() else { return false }
        if run(["emu", "avd", "status"], 0.5)?.contains("stopped") == true {
            guard isOurs(), run(["emu", "avd", "start"], 0.7) != nil else { return false }
        }
        _ = run(["shell", "sync"], 2)
        guard isOurs() else { return false }
        return run(["emu", "kill"], 1) != nil
    }

    private static func finish(cli: AndroidCLIAdapter, serial: String?, process: Process?) {
        let environment = cli.buildEnvironment()
        let deadline = DispatchTime.now() + 9
        func matchingPIDs() -> Set<pid_t> {
            // Only this user's AVD. Never use a broad pkill or stop the ADB server.
            let reply = command("/usr/bin/pgrep", ["-u", "\(geteuid())", "-f", cli.qemuProcessPattern],
                                environment: environment, timeout: 0.4) ?? ""
            return Set(reply.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }.filter { $0 > 1 })
        }

        // Snapshot the targets before flushing. Never signal a new instance
        // that may have appeared while the old one was shutting down.
        let initial = matchingPIDs()
        // The SDK launcher normally execs QEMU in place. In this case only
        // signal our own child, even if a separate read-only clone exists.
        let original: Set<pid_t>
        if let process, process.isRunning, initial.contains(process.processIdentifier) {
            original = []
        } else {
            original = initial
        }
        func remaining() -> Set<pid_t> {
            var pids = original.isEmpty ? [] : original.intersection(matchingPIDs())
            if let process, process.isRunning, process.processIdentifier > 1 {
                pids.insert(process.processIdentifier)
            }
            return pids
        }
        func waitForExit(_ seconds: TimeInterval) -> Set<pid_t> {
            let end = min(deadline, .now() + seconds)
            var pids = remaining()
            while !pids.isEmpty && DispatchTime.now() < end {
                Thread.sleep(forTimeInterval: 0.08)
                pids = remaining()
            }
            return pids
        }

        var requested = false
        if let adb = cli.findADB(), let serial {
            requested = flushAndStop { args, timeout in
                command(adb, ["-s", serial] + args, environment: environment, timeout: timeout)
            }
        }
        let targets = requested ? waitForExit(3.5) : remaining()
        guard !targets.isEmpty else { return }
        for pid in targets { Darwin.kill(pid, SIGTERM) }
        for pid in targets.intersection(waitForExit(3)) { Darwin.kill(pid, SIGKILL) }
    }

    /// The emulator console and pgrep return tiny replies. A wedged ADB or an
    /// inherited pipe must not keep an invisible application running forever.
    static func command(_ executable: String, _ arguments: [String],
                        environment: [String: String], timeout: TimeInterval) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.environment = environment
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        let output = Pipe()
        task.standardOutput = output
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        do { try task.run() } catch { return nil }
        guard done.wait(timeout: .now() + timeout) == .success else {
            if task.isRunning, task.processIdentifier > 1 { Darwin.kill(task.processIdentifier, SIGKILL) }
            return nil
        }
        guard task.terminationStatus == 0 else { return nil }
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.read(fd, &bytes, bytes.count)
        guard count >= 0, count < bytes.count else { return nil }
        return String(decoding: bytes.prefix(count), as: UTF8.self)
    }
}
