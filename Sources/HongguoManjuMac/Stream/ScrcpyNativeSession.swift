import AVFoundation
import CoreMedia
import Darwin
import Foundation

/// Pure-Swift native client for `scrcpy-server` 5.1 over localhost TCP:
/// - Zero external SDL/FFmpeg processes or secondary windows
/// - Hardware-accelerated Apple VideoToolbox H.264 decoding straight into `AVSampleBufferDisplayLayer`
/// - Real-time 48kHz stereo PCM audio via `AVAudioEngine`
/// - Sub-millisecond binary control channel for touch, trackpad gestures, keyboard, and clipboard
final class ScrcpyNativeSession: @unchecked Sendable {
    private let videoPort: UInt16 = 27183
    private let lock = NSLock()

    private var serverProcess: Process?
    private var videoFD: Int32 = -1
    private var audioFD: Int32 = -1
    private var controlFD: Int32 = -1
    private var isStopped = false

    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var spsData: Data?
    private var ppsData: Data?
    private var formatDescription: CMVideoFormatDescription?

    private var audioEngine: AVAudioEngine?
    private var audioPlayer: AVAudioPlayerNode?
    private var audioFormat: AVAudioFormat?
    private var queuedAudioBuffers: Int = 0
    private let audioQueueLock = NSLock()

    private var currentVideoWidth: Int = 1080
    private var currentVideoHeight: Int = 1920

    var onVideoSizeChanged: ((CGSize) -> Void)?
    var onFirstFrameRendered: (() -> Void)?
    var onDisconnected: ((String?) -> Void)?
    var onLog: ((String) -> Void)?

    private var hasNotifiedFirstFrame = false

    func attach(displayLayer: AVSampleBufferDisplayLayer) {
        lock.lock()
        self.displayLayer = displayLayer
        lock.unlock()
    }

    func currentScreenSize() -> (width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (currentVideoWidth, currentVideoHeight)
    }

    // MARK: - Start / Stop

    func start(
        cli: AndroidCLIAdapter,
        serial: String,
        maxSize: Int = 1280,
        maxFPS: Int = 60,
        bitrateMbps: Int = 8,
        enableAudio: Bool = true
    ) async throws {
        guard let serverJarPath = findScrcpyServerJar(cli: cli) else {
            throw NSError(domain: "ScrcpyNativeSession", code: 4001, userInfo: [
                NSLocalizedDescriptionKey: "未找到 scrcpy-server，请先确认已通过 Homebrew 安装 scrcpy。"
            ])
        }
        guard let adb = cli.findADB() else {
            throw NSError(domain: "ScrcpyNativeSession", code: 4002, userInfo: [NSLocalizedDescriptionKey: "未找到 adb。"])
        }

        // 1. Push scrcpy-server jar to device (takes ~4ms)
        let pushRes = try await cli.run(executable: adb, arguments: ["-s", serial, "push", serverJarPath, "/data/local/tmp/scrcpy-server.jar"], timeoutSeconds: 15)
        if !pushRes.isSuccess {
            throw NSError(domain: "ScrcpyNativeSession", code: 4003, userInfo: [NSLocalizedDescriptionKey: "推送显示服务失败：\(pushRes.combinedOutput)"])
        }

        // 2. Forward localhost TCP -> Android abstract socket `scrcpy`
        _ = try? await cli.run(executable: adb, arguments: ["-s", serial, "forward", "--remove", "tcp:\(videoPort)"], timeoutSeconds: 5)
        let fwdRes = try await cli.run(executable: adb, arguments: ["-s", serial, "forward", "tcp:\(videoPort)", "localabstract:scrcpy"], timeoutSeconds: 10)
        if !fwdRes.isSuccess {
            throw NSError(domain: "ScrcpyNativeSession", code: 4004, userInfo: [NSLocalizedDescriptionKey: "端口转发失败：\(fwdRes.combinedOutput)"])
        }

        // 3. Detect installed scrcpy version so server version check matches exactly
        let serverVersion = await detectScrcpyVersion(cli: cli) ?? "5.1"

        // 4. Launch scrcpy-server on device
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adb)
        let bitRateBps = bitrateMbps * 1_000_000
        var serverArgs = [
            "CLASSPATH=/data/local/tmp/scrcpy-server.jar",
            "app_process", "/", "com.genymobile.scrcpy.Server",
            serverVersion,
            "tunnel_forward=true",
            "send_device_meta=false",
            "send_dummy_byte=true",
            "video=true",
            "video_codec=h264",
            "max_fps=\(maxFPS)",
            "video_bit_rate=\(bitRateBps)",
            "video_codec_options=i-frame-interval=1",
            "audio=\(enableAudio ? "true" : "false")",
            "audio_codec=raw",
            "control=true",
            "stay_awake=true",
            "cleanup=false",
            "log_level=warn"
        ]
        if maxSize > 0 {
            serverArgs.append("max_size=\(maxSize)")
        }
        let serverCmd = serverArgs.joined(separator: " ")

        proc.arguments = ["-s", serial, "shell", serverCmd]
        proc.environment = cli.buildEnvironment()

        let logPipe = Pipe()
        proc.standardOutput = logPipe
        proc.standardError = logPipe
        logPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { self?.onLog?("[StreamServer] \(trimmed)") }
            }
        }

        try proc.run()
        lock.withLock {
            self.serverProcess = proc
            self.isStopped = false
            self.hasNotifiedFirstFrame = false
        }

        // 5. Connect Video -> Audio (if enabled) -> Control sockets with retry while server binds
        let vfd = try await connectWithRetry(port: videoPort, expectDummyByte: true, retries: 40)
        var afd: Int32 = -1
        if enableAudio {
            afd = try await connectWithRetry(port: videoPort, expectDummyByte: false, retries: 15)
        }
        let cfd = try await connectWithRetry(port: videoPort, expectDummyByte: false, retries: 15)
        enableTCPNoDelay(cfd)

        lock.withLock {
            self.videoFD = vfd
            self.audioFD = afd
            self.controlFD = cfd
        }

        // 6. Start dedicated reader threads
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.videoReadLoop(fd: vfd)
        }
        if enableAudio && afd >= 0 {
            setupAudioEngine()
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.audioReadLoop(fd: afd)
            }
        }
    }

    func stop() {
        lock.lock()
        isStopped = true
        let vfd = videoFD; videoFD = -1
        let afd = audioFD; audioFD = -1
        let cfd = controlFD; controlFD = -1
        let proc = serverProcess; serverProcess = nil
        lock.unlock()

        if vfd >= 0 { Darwin.shutdown(vfd, SHUT_RDWR); Darwin.close(vfd) }
        if afd >= 0 { Darwin.shutdown(afd, SHUT_RDWR); Darwin.close(afd) }
        if cfd >= 0 { Darwin.shutdown(cfd, SHUT_RDWR); Darwin.close(cfd) }
        if let proc, proc.isRunning { proc.terminate() }

        teardownAudioEngine()
    }

    // MARK: - Video Stream Loop (scrcpy 5.1 Framing -> Hardware VideoToolbox)

    private func videoReadLoop(fd: Int32) {
        // Read 4-byte codec ID (e.g. "h264" = 0x68323634)
        guard let codecBytes = readExactly(fd: fd, count: 4) else {
            notifyDisconnect("视频通道握手中断")
            return
        }
        let codecId = readUInt32BE(codecBytes, offset: 0)
        if codecId == 0 || codecId == 1 {
            notifyDisconnect("视频流被内核关闭（code=\(codecId)）")
            return
        }

        while !checkStopped() {
            guard let header = readExactly(fd: fd, count: 12) else { break }

            // Check bit 63: PACKET_FLAG_SESSION (scrcpy 5.1 dynamic video size / rotation header, 0 payload bytes!)
            if (header[0] & 0x80) != 0 {
                let w = Int(readUInt32BE(header, offset: 4))
                let h = Int(readUInt32BE(header, offset: 8))
                if w > 0 && h > 0 {
                    lock.lock()
                    let changed = (w != currentVideoWidth || h != currentVideoHeight)
                    currentVideoWidth = w
                    currentVideoHeight = h
                    lock.unlock()
                    if changed {
                        onLog?("画面分辨率变化：\(w)×\(h)")
                        DispatchQueue.main.async { [weak self] in
                            self?.onVideoSizeChanged?(CGSize(width: w, height: h))
                        }
                    }
                }
                continue
            }

            let ptsAndFlags = readUInt64BE(header, offset: 0)
            let isConfig = (ptsAndFlags & (UInt64(1) << 62)) != 0
            let packetSize = Int(readUInt32BE(header, offset: 8))
            guard packetSize > 0, packetSize < 32_000_000 else { continue }
            guard let payload = readExactly(fd: fd, count: packetSize) else { break }

            handleH264Packet(payload, isConfig: isConfig)
        }

        notifyDisconnect(nil)
    }

    private func handleH264Packet(_ data: Data, isConfig: Bool) {
        let nalus = splitAnnexBNALUnits(data)
        guard !nalus.isEmpty else { return }

        var avccData = Data()
        var formatUpdated = false

        for nalu in nalus {
            guard let firstByte = nalu.first else { continue }
            let naluType = firstByte & 0x1F
            if naluType == 7 { // SPS
                if spsData != nalu {
                    spsData = nalu
                    formatUpdated = true
                }
            } else if naluType == 8 { // PPS
                if ppsData != nalu {
                    ppsData = nalu
                    formatUpdated = true
                }
            } else if naluType >= 1 && naluType <= 5 { // Video slice / IDR
                var lenBE = UInt32(nalu.count).bigEndian
                withUnsafeBytes(of: &lenBE) { avccData.append(contentsOf: $0) }
                avccData.append(nalu)
            }
        }

        if formatUpdated, let sps = spsData, let pps = ppsData {
            rebuildFormatDescription(sps: sps, pps: pps)
        }

        if isConfig || avccData.isEmpty { return }
        guard let fmt = formatDescription else { return }
        enqueueAVCCFrame(avccData, formatDescription: fmt)
    }

    private func rebuildFormatDescription(sps: Data, pps: Data) {
        var newDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsBuf in
            pps.withUnsafeBytes { ppsBuf in
                guard let spsPtr = spsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let ppsPtr = ppsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                let ptrs = [spsPtr, ppsPtr]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newDesc
                )
            }
        }
        if status == noErr, let newDesc {
            formatDescription = newDesc
            let dims = CMVideoFormatDescriptionGetDimensions(newDesc)
            if dims.width > 0 && dims.height > 0 {
                let w = Int(dims.width)
                let h = Int(dims.height)
                lock.lock()
                let changed = (w != currentVideoWidth || h != currentVideoHeight)
                currentVideoWidth = w
                currentVideoHeight = h
                lock.unlock()
                if changed {
                    DispatchQueue.main.async { [weak self] in
                        self?.onVideoSizeChanged?(CGSize(width: w, height: h))
                    }
                }
            }
        }
    }

    private func enqueueAVCCFrame(_ avccData: Data, formatDescription: CMVideoFormatDescription) {
        var blockBuffer: CMBlockBuffer?
        let length = avccData.count
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return }

        status = avccData.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: ptr,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard status == kCMBlockBufferNoErr else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = length
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .invalid,
            decodeTimeStamp: .invalid
        )
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        lock.lock()
        let layer = self.displayLayer
        let shouldFireFirst = !self.hasNotifiedFirstFrame
        if shouldFireFirst { self.hasNotifiedFirstFrame = true }
        lock.unlock()

        guard let layer else { return }
        DispatchQueue.main.async { [weak self] in
            if layer.status == .failed {
                layer.flush()
            }
            if layer.isReadyForMoreMediaData {
                layer.enqueue(sampleBuffer)
            } else {
                layer.flush()
                layer.enqueue(sampleBuffer)
            }
            if shouldFireFirst {
                self?.onFirstFrameRendered?()
            }
        }
    }

    private func splitAnnexBNALUnits(_ data: Data) -> [Data] {
        var result: [Data] = []
        let count = data.count
        guard count >= 4 else { return result }

        data.withUnsafeBytes { raw in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var i = 0
            var naluStart = -1

            while i < count {
                var startCodeLen = 0
                if i + 3 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    startCodeLen = 4
                } else if i + 2 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                    startCodeLen = 3
                }

                if startCodeLen > 0 {
                    if naluStart >= 0 && i > naluStart {
                        result.append(Data(bytes: bytes + naluStart, count: i - naluStart))
                    }
                    i += startCodeLen
                    naluStart = i
                } else {
                    i += 1
                }
            }
            if naluStart >= 0 && count > naluStart {
                result.append(Data(bytes: bytes + naluStart, count: count - naluStart))
            }
        }
        return result
    }

    // MARK: - Audio Stream Loop (48kHz Stereo Int16LE Raw PCM -> AVAudioEngine)

    private func setupAudioEngine() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            player.play()
            self.audioEngine = engine
            self.audioPlayer = player
            self.audioFormat = format
        } catch {
            onLog?("音频引擎启动失败：\(error.localizedDescription)")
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

        while !checkStopped() {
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
        let frameCount = data.count / 4 // 2 channels * 2 bytes (Int16)
        guard frameCount > 0 else { return }

        audioQueueLock.lock()
        let currentQueued = queuedAudioBuffers
        audioQueueLock.unlock()
        if currentQueued > 8 { return } // Keep audio latency tightly bounded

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

        audioQueueLock.lock()
        queuedAudioBuffers += 1
        audioQueueLock.unlock()

        player.scheduleBuffer(buffer) { [weak self] in
            self?.audioQueueLock.lock()
            self?.queuedAudioBuffers = max(0, (self?.queuedAudioBuffers ?? 1) - 1)
            self?.audioQueueLock.unlock()
        }
    }

    // MARK: - Sub-Millisecond Binary Control Protocol (scrcpy 5.1)

    /// Android MotionEvent actions: 0 = ACTION_DOWN, 1 = ACTION_UP, 2 = ACTION_MOVE
    func sendTouch(action: UInt8, x: Int, y: Int, pointerId: Int64 = -2) {
        let size = currentScreenSize()
        let clampedX = max(0, min(size.width - 1, x))
        let clampedY = max(0, min(size.height - 1, y))

        var msg = Data(capacity: 32)
        msg.append(2) // TYPE_INJECT_TOUCH_EVENT
        msg.append(action)
        appendBE(&msg, pointerId)
        appendBE(&msg, Int32(clampedX))
        appendBE(&msg, Int32(clampedY))
        appendBE(&msg, UInt16(clamped(size.width)))
        appendBE(&msg, UInt16(clamped(size.height)))
        appendBE(&msg, UInt16(action == 1 ? 0 : 0xFFFF)) // pressure
        appendBE(&msg, Int32(0)) // actionButton
        appendBE(&msg, Int32(0)) // buttons
        sendControlBytes(msg)
    }

    /// Smooth programmatic finger swipe for ↑/↓ keyboard shortcuts & discrete scroll wheels.
    func sendSmoothSwipe(fromYRatio: CGFloat, toYRatio: CGFloat, durationMs: Int = 130) {
        let size = currentScreenSize()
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
                // Smooth ease-out curve matching natural thumb flick
                let eased = 1.0 - (1.0 - t) * (1.0 - t)
                let y = yStart + Int(CGFloat(yEnd - yStart) * eased)
                self.sendTouch(action: 2, x: x, y: y, pointerId: -4)
            }
            self.sendTouch(action: 1, x: x, y: yEnd, pointerId: -4)
        }
    }

    func sendTapCenter() {
        let size = currentScreenSize()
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
            msg.append(0) // TYPE_INJECT_KEYCODE
            msg.append(action)
            appendBE(&msg, keycode)
            appendBE(&msg, Int32(0)) // repeat
            appendBE(&msg, metaState)
            sendControlBytes(msg)
        }
    }

    func sendBack() {
        for action: UInt8 in [0, 1] {
            sendControlBytes(Data([4, action])) // TYPE_BACK_OR_SCREEN_ON
        }
    }

    func sendText(_ text: String) {
        guard let utf8 = text.data(using: .utf8), !utf8.isEmpty, utf8.count <= 300 else { return }
        var msg = Data(capacity: 5 + utf8.count)
        msg.append(1) // TYPE_INJECT_TEXT
        appendBE(&msg, UInt32(utf8.count))
        msg.append(utf8)
        sendControlBytes(msg)
    }

    func sendPasteClipboard(_ text: String) {
        guard let utf8 = text.data(using: .utf8), !utf8.isEmpty else { return }
        var msg = Data(capacity: 14 + utf8.count)
        msg.append(9) // TYPE_SET_CLIPBOARD
        appendBE(&msg, Int64(0)) // sequence
        msg.append(1) // paste = true
        appendBE(&msg, UInt32(utf8.count))
        msg.append(utf8)
        sendControlBytes(msg)
    }

    func sendRotateDevice() {
        sendControlBytes(Data([11])) // TYPE_ROTATE_DEVICE
    }

    // MARK: - Low-Level Socket Helpers

    private func sendControlBytes(_ data: Data) {
        lock.lock()
        let fd = controlFD
        lock.unlock()
        guard fd >= 0 else { return }

        data.withUnsafeBytes { raw in
            guard var ptr = raw.baseAddress else { return }
            var remaining = data.count
            while remaining > 0 {
                let sent = Darwin.send(fd, ptr, remaining, 0)
                if sent <= 0 { break }
                ptr = ptr.advanced(by: sent)
                remaining -= sent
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
                    if let dummy = readExactly(fd: fd, count: 1), dummy.count == 1 {
                        return fd
                    }
                    Darwin.close(fd)
                } else {
                    return fd
                }
            } else {
                Darwin.close(fd)
            }
            try await Task.sleep(nanoseconds: 120_000_000)
        }
        throw NSError(domain: "ScrcpyNativeSession", code: 4005, userInfo: [
            NSLocalizedDescriptionKey: "连接画面流超时，请重试。"
        ])
    }

    private func enableTCPNoDelay(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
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

    private func checkStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    private func notifyDisconnect(_ reason: String?) {
        let wasStopped = checkStopped()
        if !wasStopped {
            DispatchQueue.main.async { [weak self] in
                self?.onDisconnected?(reason)
            }
        }
    }

    private func findScrcpyServerJar(cli: AndroidCLIAdapter) -> String? {
        let fm = FileManager.default
        if let scrcpyBin = cli.findScrcpy() {
            let resolved = URL(fileURLWithPath: scrcpyBin).resolvingSymlinksInPath()
            let cellarCandidate = resolved.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("share/scrcpy/scrcpy-server").path
            if fm.fileExists(atPath: cellarCandidate) { return cellarCandidate }
        }
        let fallbacks = [
            "/opt/homebrew/share/scrcpy/scrcpy-server",
            "/usr/local/share/scrcpy/scrcpy-server"
        ]
        return fallbacks.first(where: { fm.fileExists(atPath: $0) })
    }

    private func detectScrcpyVersion(cli: AndroidCLIAdapter) async -> String? {
        guard let scrcpy = cli.findScrcpy(),
              let res = try? await cli.run(executable: scrcpy, arguments: ["--version"], timeoutSeconds: 5),
              let firstLine = res.stdout.components(separatedBy: .newlines).first else {
            return nil
        }
        let parts = firstLine.split(separator: " ")
        if parts.count >= 2 { return String(parts[1]) }
        return nil
    }

    private func clamped(_ v: Int) -> Int { max(0, min(65535, v)) }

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
