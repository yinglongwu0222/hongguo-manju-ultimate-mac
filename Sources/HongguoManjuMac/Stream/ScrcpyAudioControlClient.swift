import Darwin
import Foundation

/// scrcpy carries Android's output mix and control messages. Video uses a separate Metal path.
/// The PCM consumer owns playback and buffering, including when switching to the emulator fallback.
final class ScrcpyAudioControlClient: @unchecked Sendable {
    /// Each worker retains its session until its last syscall. shutdown() wakes blocked reads,
    /// while close() waits for the last worker, so an old fd can never refer to a new session.
    private final class Session: @unchecked Sendable {
        let id = String(format: "%08x", UInt32.random(in: 1...0x7fff_ffff))
        var process: Process?
        var audio: Int32 = -1
        var control: Int32 = -1
        var ready = false

        func shutdown() {
            if audio >= 0 { Darwin.shutdown(audio, SHUT_RDWR) }
            if control >= 0 { Darwin.shutdown(control, SHUT_RDWR) }
            if let process, process.isRunning { process.terminate() }
        }

        deinit {
            if audio >= 0 { Darwin.close(audio) }
            if control >= 0 { Darwin.close(control) }
        }
    }

    // Serialize the short PCM handoff with stop/restart. Never hold this lock for socket I/O.
    // Recursive so a callback may query state or stop its own session.
    private let lock = NSRecursiveLock()
    private let writes = DispatchQueue(label: "dev.hongguomanju.scrcpy.control", qos: .userInitiated)
    private var current: Session?
    private var logicalWidth: Int = 1080
    private var logicalHeight: Int = 2160

    private var logHandler: ((String) -> Void)?
    private var pcmHandler: ((Data) -> Void)?
    private var disconnectHandler: (() -> Void)?

    var onLog: ((String) -> Void)? {
        get { lock.withLock { logHandler } }
        set { lock.withLock { logHandler = newValue } }
    }

    var onPCM: ((Data) -> Void)? {
        get { lock.withLock { pcmHandler } }
        set { lock.withLock { pcmHandler = newValue } }
    }

    var onDisconnected: (() -> Void)? {
        get { lock.withLock { disconnectHandler } }
        set { lock.withLock { disconnectHandler = newValue } }
    }

    private var readySession: Session? {
        lock.withLock { current?.ready == true ? current : nil }
    }

    var isStreamingAudio: Bool { (readySession?.audio ?? -1) >= 0 }

    deinit { stop() }

    func updateLogicalScreenSize(width: Int, height: Int) {
        lock.withLock {
            if width > 0 && height > 0 {
                logicalWidth = width
                logicalHeight = height
            }
        }
    }

    func currentLogicalSize() -> (width: Int, height: Int) {
        lock.withLock { (logicalWidth, logicalHeight) }
    }

    func start(cli: AndroidCLIAdapter, serial: String, enableAudio: Bool = false) async throws {
        try Task.checkCancellation()
        let session = Session()
        replaceSession(with: session)
        try await withTaskCancellationHandler {
            do {
                try await launch(session, cli: cli, serial: serial, enableAudio: enableAudio)
                try Task.checkCancellation()
                try lock.withLock {
                    guard current === session else { throw CancellationError() }
                    session.ready = true
                }
                startReaders(session)
            } catch {
                guard finish(session), !Task.isCancelled else { throw CancellationError() }
                throw error
            }
        } onCancel: {
            self.finish(session)
        }
    }

    func stop() {
        replaceSession(with: nil)
    }

    private func replaceSession(with session: Session?) {
        let previous = lock.withLock {
            defer { current = session }
            return current
        }
        previous?.shutdown()
    }

    /// Only a live, fully negotiated session may notify a disconnect. The first failing
    /// reader wins, and an intentional stop or superseded startup can never trigger retries.
    @discardableResult
    private func finish(_ session: Session, disconnected: Bool = false) -> Bool {
        let removed = lock.withLock {
            guard current === session else { return false }
            current = nil
            if disconnected && session.ready { disconnectHandler?() }
            return true
        }
        if removed { session.shutdown() }
        return removed
    }

    private func checkCurrent(_ session: Session) throws {
        try Task.checkCancellation()
        guard lock.withLock({ current === session }) else { throw CancellationError() }
    }

    private func launch(_ session: Session, cli: AndroidCLIAdapter, serial: String, enableAudio: Bool) async throws {
        guard let server = findScrcpyServerJar(cli: cli),
              let version = await detectScrcpyVersion(cli: cli) else {
            throw failure(6001, "无法确定 scrcpy-server 的版本。")
        }
        guard let adb = cli.findADB() else { throw failure(6002, "未找到 adb。") }
        try checkCurrent(session)

        // Never replace another client's jar, forward, or server process.
        let jar = "/data/local/tmp/hongguo-\(session.id).jar"
        let target = ["-s", serial]
        var forwardedPort: UInt16?
        defer {
            // Established sockets survive removal of the ADB listener. The running server
            // has already loaded its jar. Clean both up on failed/cancelled launches too.
            let port = forwardedPort
            Task.detached {
                if let port {
                    _ = try? await cli.run(executable: adb, arguments: target + ["forward", "--remove", "tcp:\(port)"], timeoutSeconds: 4)
                }
                _ = try? await cli.run(executable: adb, arguments: target + ["shell", "rm", "-f", jar], timeoutSeconds: 4)
            }
        }
        let push = try await cli.run(executable: adb, arguments: target + ["push", server, jar], timeoutSeconds: 12)
        try checkCurrent(session)
        guard push.isSuccess else { throw failure(6003, "推送音频与控制服务失败。") }

        let remote = "localabstract:scrcpy_\(session.id)"
        for attempt in 0..<2 {
            let forward = try await cli.run(executable: adb, arguments: target + [
                "forward", "tcp:0", remote
            ], timeoutSeconds: 6)
            if forward.isSuccess,
               let port = UInt16(forward.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 {
                forwardedPort = port
                break
            }

            // Some ADB versions can create a listener without printing the port.
            // Recover only our own mapping, even if cancellation arrived during launch.
            let list = try await cli.run(executable: adb, arguments: ["forward", "--list"], timeoutSeconds: 4)
            guard list.isSuccess else { break }
            forwardedPort = Self.forwardedPort(in: list.stdout, serial: serial, remote: remote)
            if forwardedPort != nil || attempt == 1 { break }
            try await Task.sleep(for: .milliseconds(300))
            try checkCurrent(session)
        }
        try checkCurrent(session)
        guard let port = forwardedPort else { throw failure(6004, "音频与控制通道端口转发失败。") }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        let command = [
            "CLASSPATH=\(jar)", "exec", "app_process", "/", "com.genymobile.scrcpy.Server", version,
            "scid=\(session.id)", "tunnel_forward=true", "send_device_meta=false", "send_dummy_byte=true",
            "video=false", "audio=\(enableAudio)", "audio_source=output", "audio_codec=raw", "control=true",
            "clipboard_autosync=false", "cleanup=false", "log_level=warn"
        ].joined(separator: " ")
        process.arguments = target + ["shell", command]
        process.environment = cli.buildEnvironment()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else if let s = String(data: data, encoding: .utf8) {
                self?.onLog?("[scrcpy] \(s.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        let accepted = lock.withLock {
            guard current === session else { return false }
            session.process = process
            return true
        }
        guard accepted else {
            if process.isRunning { process.terminate() }
            throw CancellationError()
        }

        // ADB's first dummy byte is on audio (or on control if audio is disabled).
        // Android only writes the codec header after it has accepted BOTH sockets.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    if enableAudio {
                        try self.connect(session, port: port, audio: true, dummy: true)
                    }
                    try self.connect(session, port: port, audio: false, dummy: !enableAudio)
                    if enableAudio {
                        guard let header = Self.readExactly(session.audio, count: 4),
                              Self.readUInt32BE(header, offset: 0) == 0x0072_6177 else {
                            throw self.failure(6006, "Android 未能提供原始立体声 PCM。")
                        }
                    }
                })
            }
        }
    }

    private func connect(_ session: Session, port: UInt16, audio: Bool, dummy: Bool) throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let deadline = DispatchTime.now() + .seconds(5)
        while DispatchTime.now() < deadline {
            try checkCurrent(session)
            guard session.process?.isRunning == true else { break }
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { break }
            var one: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(fd)
                throw failure(6007, "无法配置控制通道。")
            }
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            let size = socklen_t(MemoryLayout<timeval>.size)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            if connected && (!dummy || Self.readExactly(fd, count: 1)?.first == 0) {
                // Raw AudioRecord sends regular packets even for silence. Control can be idle indefinitely.
                timeout.tv_sec = audio ? 5 : 0
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
                let accepted = lock.withLock {
                    guard current === session else { return false }
                    if audio { session.audio = fd } else { session.control = fd }
                    return true
                }
                if accepted { return }
                Darwin.close(fd)
                throw CancellationError()
            }
            Darwin.close(fd)
            usleep(50_000)
        }
        throw failure(6005, "音频与控制通道连接失败。")
    }

    private func startReaders(_ session: Session) {
        // Keep the control channel drained and detect an unexpected end even in control-only mode.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var scratch = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = Darwin.recv(session.control, &scratch, scratch.count, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
            }
            self?.finish(session, disconnected: true)
        }
        guard session.audio >= 0 else { return }
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            while let header = Self.readExactly(session.audio, count: 12) {
                // scrcpy 5.x uses bit 63 for session metadata (no payload), bit 62 for codec config.
                if header[0] & 0x80 != 0 { continue }
                let length = Int(Self.readUInt32BE(header, offset: 8))
                guard length > 0, length <= 65_536,
                      let payload = Self.readExactly(session.audio, count: length) else { break }
                if header[0] & 0x40 != 0 { continue }
                guard length.isMultiple(of: 4), let self else { break }
                self.lock.withLock {
                    if self.current === session { self.pcmHandler?(payload) }
                }
            }
            self?.finish(session, disconnected: true)
        }
    }

    // MARK: - Binary control messages

    func sendTouch(action: UInt8, x: Int, y: Int, pointerId: Int64 = -2) {
        guard let session = readySession else { return }
        sendTouch(to: session, action: action, x: x, y: y, pointerId: pointerId)
    }

    private func sendTouch(to session: Session, action: UInt8, x: Int, y: Int, pointerId: Int64) {
        let size = currentLogicalSize()
        let cx = max(0, min(size.width - 1, x))
        let cy = max(0, min(size.height - 1, y))

        var msg = Data(capacity: 32)
        msg.append(2) // TYPE_INJECT_TOUCH_EVENT
        msg.append(action)
        appendBE(&msg, pointerId)
        appendBE(&msg, Int32(cx))
        appendBE(&msg, Int32(cy))
        appendBE(&msg, UInt16(max(0, min(65535, size.width))))
        appendBE(&msg, UInt16(max(0, min(65535, size.height))))
        appendBE(&msg, UInt16(action == 1 ? 0 : 0xFFFF))
        appendBE(&msg, Int32(0))
        appendBE(&msg, Int32(0))
        sendControlBytes(msg, to: session)
    }

    func sendSmoothSwipe(fromYRatio: CGFloat, toYRatio: CGFloat, durationMs: Int = 125) {
        guard let session = readySession else { return }
        let size = currentLogicalSize()
        let x = size.width / 2
        let yStart = Int(CGFloat(size.height) * fromYRatio)
        let yEnd = Int(CGFloat(size.height) * toYRatio)
        let steps = 9

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            self.sendTouch(to: session, action: 0, x: x, y: yStart, pointerId: -4)
            let stepUs = UInt32((max(0, min(durationMs, 5000)) * 1000) / steps)
            for s in 1...steps {
                usleep(stepUs)
                let t = CGFloat(s) / CGFloat(steps)
                let eased = 1.0 - (1.0 - t) * (1.0 - t)
                let y = yStart + Int(CGFloat(yEnd - yStart) * eased)
                self.sendTouch(to: session, action: 2, x: x, y: y, pointerId: -4)
            }
            self.sendTouch(to: session, action: 1, x: x, y: yEnd, pointerId: -4)
        }
    }

    func sendTapCenter() {
        guard let session = readySession else { return }
        let size = currentLogicalSize()
        let x = size.width / 2
        let y = size.height / 2
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.sendTouch(to: session, action: 0, x: x, y: y, pointerId: -4)
            usleep(25_000)
            self?.sendTouch(to: session, action: 1, x: x, y: y, pointerId: -4)
        }
    }

    func sendKeycode(_ keycode: Int32, metaState: Int32 = 0) {
        var msg = Data(capacity: 28)
        for action: UInt8 in [0, 1] {
            msg.append(0)
            msg.append(action)
            appendBE(&msg, keycode)
            appendBE(&msg, Int32(0))
            appendBE(&msg, metaState)
        }
        sendControlBytes(msg)
    }

    func sendBack() {
        sendControlBytes(Data([4, 0, 4, 1]))
    }

    func sendText(_ text: String) {
        guard let utf8 = text.data(using: .utf8), !utf8.isEmpty, utf8.count <= 300 else { return }
        var msg = Data(capacity: 5 + utf8.count)
        msg.append(1)
        appendBE(&msg, UInt32(utf8.count))
        msg.append(utf8)
        sendControlBytes(msg)
    }

    func sendPasteClipboard(_ text: String) {
        guard let utf8 = text.data(using: .utf8), !utf8.isEmpty, utf8.count <= (1 << 18) - 14 else { return }
        var msg = Data(capacity: 14 + utf8.count)
        msg.append(9)
        appendBE(&msg, Int64(0))
        msg.append(1)
        appendBE(&msg, UInt32(utf8.count))
        msg.append(utf8)
        sendControlBytes(msg)
    }

    func sendRotateDevice() {
        sendControlBytes(Data([11]))
    }

    private func sendControlBytes(_ data: Data, to target: Session? = nil) {
        guard let session = target ?? readySession else { return }
        writes.async { [weak self] in
            guard let self, self.lock.withLock({ self.current === session }) else { return }
            let sent = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.send(session.control, base.advanced(by: offset), raw.count - offset, 0)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { return false }
                    offset += n
                }
                return true
            }
            if !sent { self.finish(session, disconnected: true) }
        }
    }

    // MARK: - Transport helpers

    static func forwardedPort(in listing: String, serial: String, remote: String) -> UInt16? {
        for line in listing.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 3, fields[0] == serial, fields[2] == remote,
                  fields[1].hasPrefix("tcp:"), let port = UInt16(fields[1].dropFirst(4)), port > 0
            else { continue }
            return port
        }
        return nil
    }

    private static func readExactly(_ fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < count {
                let n = Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        return ok ? data : nil
    }

    private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private func failure(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "ScrcpyAudioControlClient", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func findScrcpyServerJar(cli: AndroidCLIAdapter) -> String? {
        let fm = FileManager.default
        if let scrcpyBin = cli.findScrcpy() {
            let resolved = URL(fileURLWithPath: scrcpyBin).resolvingSymlinksInPath()
            let candidate = resolved.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("share/scrcpy/scrcpy-server").path
            if fm.fileExists(atPath: candidate) { return candidate }
        }
        return ["/opt/homebrew/share/scrcpy/scrcpy-server", "/usr/local/share/scrcpy/scrcpy-server"]
            .first(where: { fm.fileExists(atPath: $0) })
    }

    private func detectScrcpyVersion(cli: AndroidCLIAdapter) async -> String? {
        guard let scrcpy = cli.findScrcpy(),
              let res = try? await cli.run(executable: scrcpy, arguments: ["--version"], timeoutSeconds: 5),
              let firstLine = res.stdout.components(separatedBy: .newlines).first else { return nil }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "scrcpy",
              parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) })
        else { return nil }
        return String(parts[1])
    }

    private func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}
