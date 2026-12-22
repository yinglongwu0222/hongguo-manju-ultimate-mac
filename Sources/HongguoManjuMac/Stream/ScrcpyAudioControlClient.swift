import AVFoundation
import Darwin
import Foundation

/// Ultra-lightweight pure-Swift client for `scrcpy-server` running in **AUDIO + CONTROL ONLY** mode (`video=false`).
/// Consumes 0.0% video encoding CPU because video is delivered losslessly via zero-copy `MMAP RGBA8888`!
final class ScrcpyAudioControlClient: @unchecked Sendable {
    private let port: UInt16 = 27184
    private let lock = NSLock()

    private var serverProcess: Process?
    private var audioFD: Int32 = -1
    private var controlFD: Int32 = -1
    private var isStopped = false

    private var audioEngine: AVAudioEngine?
    private var audioPlayer: AVAudioPlayerNode?
    private var audioFormat: AVAudioFormat?
    private var queuedAudioBuffers: Int = 0
    private let audioQueueLock = NSLock()

    private var logicalWidth: Int = 1080
    private var logicalHeight: Int = 2160

    var onLog: ((String) -> Void)?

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

    /// Starts `scrcpy-server` in pure CONTROL-ONLY mode (`video=false, audio=false, control=true`).
    /// Consumes 0.0% video CPU and 0.0% audio CPU because video runs over Zero-Copy Metal MMAP and audio runs over Direct gRPC `streamAudio`!
    func start(cli: AndroidCLIAdapter, serial: String, enableAudio: Bool = false) async throws {
        stop()

        guard let serverJarPath = findScrcpyServerJar(cli: cli) else {
            throw NSError(domain: "ScrcpyAudioControlClient", code: 6001, userInfo: [
                NSLocalizedDescriptionKey: "未找到 scrcpy-server，将使用内置 gRPC 键盘控制。"
            ])
        }
        guard let adb = cli.findADB() else {
            throw NSError(domain: "ScrcpyAudioControlClient", code: 6002, userInfo: [NSLocalizedDescriptionKey: "未找到 adb。"])
        }

        _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "shell", "pkill -f com.genymobile.scrcpy.Server 2>/dev/null || true"], timeoutSeconds: 5)
        let pushRes = try await cli.run(executable: adb, arguments: ["-s", serial, "push", serverJarPath, "/data/local/tmp/scrcpy-server.jar"], timeoutSeconds: 15)
        if !pushRes.isSuccess {
            throw NSError(domain: "ScrcpyAudioControlClient", code: 6003, userInfo: [NSLocalizedDescriptionKey: "推送控制服务失败"])
        }

        _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "forward", "--remove", "tcp:\(port)"], timeoutSeconds: 5)
        let fwdRes = try await cli.run(executable: adb, arguments: ["-s", serial, "forward", "tcp:\(port)", "localabstract:scrcpy_00000001"], timeoutSeconds: 10)
        if !fwdRes.isSuccess {
            throw NSError(domain: "ScrcpyAudioControlClient", code: 6004, userInfo: [NSLocalizedDescriptionKey: "控制通道端口转发失败"])
        }

        let serverVersion = await detectScrcpyVersion(cli: cli) ?? "5.1"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adb)
        let serverCmd = [
            "CLASSPATH=/data/local/tmp/scrcpy-server.jar",
            "app_process", "/", "com.genymobile.scrcpy.Server",
            serverVersion,
            "scid=00000001",
            "tunnel_forward=true",
            "send_device_meta=false",
            "send_dummy_byte=true",
            "video=false",
            "audio=\(enableAudio ? "true" : "false")",
            "audio_codec=raw",
            "control=true",
            "stay_awake=true",
            "cleanup=false",
            "log_level=warn"
        ].joined(separator: " ")

        proc.arguments = ["-s", serial, "shell", serverCmd]
        proc.environment = cli.buildEnvironment()

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let d = handle.availableData
            if !d.isEmpty, let s = String(data: d, encoding: .utf8) {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { self?.onLog?("[AudioCtrl] \(t)") }
            }
        }
        try proc.run()

        // Socket order in DesktopConnection when video=false:
        // 1st socket gets dummy byte (Audio if enabled, else Control)
        var afd: Int32 = -1
        let cfd: Int32
        if enableAudio {
            afd = try await connectWithRetry(port: port, expectDummyByte: true, retries: 40)
            cfd = try await connectWithRetry(port: port, expectDummyByte: false, retries: 15)
        } else {
            cfd = try await connectWithRetry(port: port, expectDummyByte: true, retries: 40)
        }
        var one: Int32 = 1
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        lock.withLock {
            self.serverProcess = proc
            self.audioFD = afd
            self.controlFD = cfd
            self.isStopped = false
        }

        if enableAudio && afd >= 0 {
            setupAudioEngine()
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.audioReadLoop(fd: afd)
            }
        }
    }

    func stop() {
        var afd: Int32 = -1
        var cfd: Int32 = -1
        var proc: Process?
        lock.withLock {
            isStopped = true
            afd = audioFD; audioFD = -1
            cfd = controlFD; controlFD = -1
            proc = serverProcess; serverProcess = nil
        }
        if afd >= 0 { Darwin.shutdown(afd, SHUT_RDWR); Darwin.close(afd) }
        if cfd >= 0 { Darwin.shutdown(cfd, SHUT_RDWR); Darwin.close(cfd) }
        if let proc, proc.isRunning { proc.terminate() }
        teardownAudioEngine()
    }

    // MARK: - Real-Time 48kHz Stereo PCM Audio

    private func setupAudioEngine() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            player.play()
            audioEngine = engine
            audioPlayer = player
            audioFormat = format
        } catch {
            onLog?("音频启动失败：\(error.localizedDescription)")
        }
    }

    private func teardownAudioEngine() {
        audioPlayer?.stop()
        audioEngine?.stop()
        audioPlayer = nil
        audioEngine = nil
        audioFormat = nil
    }

    private func audioReadLoop(fd: Int32) {
        guard let codecBytes = readExactly(fd: fd, count: 4) else { return }
        let codecId = readUInt32BE(codecBytes, offset: 0)
        if codecId == 0 || codecId == 1 { return }

        while !lock.withLock({ isStopped }) {
            guard let header = readExactly(fd: fd, count: 12) else { break }
            if (header[0] & 0x80) != 0 { continue }

            let ptsAndFlags = readUInt64BE(header, offset: 0)
            let isConfig = (ptsAndFlags & (UInt64(1) << 62)) != 0
            let packetSize = Int(readUInt32BE(header, offset: 8))
            guard packetSize > 0, packetSize < 4_000_000 else { continue }
            guard let payload = readExactly(fd: fd, count: packetSize) else { break }
            if isConfig { continue }
            scheduleRawPCMAudio(payload)
        }
    }

    private func scheduleRawPCMAudio(_ data: Data) {
        guard let player = audioPlayer, let format = audioFormat else { return }
        let frameCount = data.count / 4
        guard frameCount > 0 else { return }

        let queued = audioQueueLock.withLock { queuedAudioBuffers }
        if queued > 8 { return }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let ch0 = buffer.floatChannelData?[0],
              let ch1 = buffer.floatChannelData?[1] else { return }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frameCount {
                ch0[i] = Float(Int16(littleEndian: samples[i * 2])) * scale
                ch1[i] = Float(Int16(littleEndian: samples[i * 2 + 1])) * scale
            }
        }

        audioQueueLock.withLock { queuedAudioBuffers += 1 }
        player.scheduleBuffer(buffer) { [weak self] in
            self?.audioQueueLock.withLock {
                self?.queuedAudioBuffers = max(0, (self?.queuedAudioBuffers ?? 1) - 1)
            }
        }
    }

    // MARK: - Sub-Millisecond Binary Control Protocol

    func sendTouch(action: UInt8, x: Int, y: Int, pointerId: Int64 = -2) {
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
        sendControlBytes(msg)
    }

    func sendSmoothSwipe(fromYRatio: CGFloat, toYRatio: CGFloat, durationMs: Int = 125) {
        let size = currentLogicalSize()
        let x = size.width / 2
        let yStart = Int(CGFloat(size.height) * fromYRatio)
        let yEnd = Int(CGFloat(size.height) * toYRatio)
        let steps = 9

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            self.sendTouch(action: 0, x: x, y: yStart, pointerId: -4)
            let stepUs = UInt32((durationMs * 1000) / steps)
            for s in 1...steps {
                usleep(stepUs)
                let t = CGFloat(s) / CGFloat(steps)
                let eased = 1.0 - (1.0 - t) * (1.0 - t)
                let y = yStart + Int(CGFloat(yEnd - yStart) * eased)
                self.sendTouch(action: 2, x: x, y: y, pointerId: -4)
            }
            self.sendTouch(action: 1, x: x, y: yEnd, pointerId: -4)
        }
    }

    func sendTapCenter() {
        let size = currentLogicalSize()
        let x = size.width / 2
        let y = size.height / 2
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.sendTouch(action: 0, x: x, y: y, pointerId: -4)
            usleep(25_000)
            self?.sendTouch(action: 1, x: x, y: y, pointerId: -4)
        }
    }

    func sendKeycode(_ keycode: Int32, metaState: Int32 = 0) {
        for action: UInt8 in [0, 1] {
            var msg = Data(capacity: 14)
            msg.append(0)
            msg.append(action)
            appendBE(&msg, keycode)
            appendBE(&msg, Int32(0))
            appendBE(&msg, metaState)
            sendControlBytes(msg)
        }
    }

    func sendBack() {
        for action: UInt8 in [0, 1] {
            sendControlBytes(Data([4, action]))
        }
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
        guard let utf8 = text.data(using: .utf8), !utf8.isEmpty else { return }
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

    // MARK: - Socket & Discovery Helpers

    private func sendControlBytes(_ data: Data) {
        let fd = lock.withLock { controlFD }
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard var ptr = raw.baseAddress else { return }
            var rem = data.count
            while rem > 0 {
                let n = Darwin.send(fd, ptr, rem, 0)
                if n <= 0 { break }
                ptr = ptr.advanced(by: n)
                rem -= n
            }
        }
    }

    private func connectWithRetry(port: UInt16, expectDummyByte: Bool, retries: Int) async throws -> Int32 {
        for _ in 0..<retries {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { continue }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            if ok {
                if expectDummyByte {
                    if let d = readExactly(fd: fd, count: 1), d.count == 1 { return fd }
                    Darwin.close(fd)
                } else {
                    return fd
                }
            } else {
                Darwin.close(fd)
            }
            try await Task.sleep(nanoseconds: 120_000_000)
        }
        throw NSError(domain: "ScrcpyAudioControlClient", code: 6005, userInfo: [NSLocalizedDescriptionKey: "音频与控制通道连接超时"])
    }

    private func readExactly(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var total = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while total < count {
                let n = Darwin.recv(fd, base.advanced(by: total), count - total, 0)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        return ok ? data : nil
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
        return parts.count >= 2 ? String(parts[1]) : nil
    }

    private func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }

    private func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, offset: offset)) << 32) | UInt64(readUInt32BE(data, offset: offset + 4))
    }
}
