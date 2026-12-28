import Darwin
import Foundation

struct MmapVideoFrame {
    let width: Int
    let height: Int
    let rotation: Int // 0=0°, 1=90°, 2=180°, 3=270°
    let sequence: UInt32
    let bytes: UnsafeRawPointer
    let byteCount: Int
}

/// One mapping per connection. The reader retains the mapping through the
/// last CPU upload, even if a new session opens before that read returns.
private final class FrameMapping: @unchecked Sendable {
    let path: String
    let size = 24 * 1024 * 1024
    let pointer: UnsafeMutableRawPointer
    private let unlinkLock = NSLock()
    private var unlinked = false

    init() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).resolvingSymlinksInPath()
        path = dir.appendingPathComponent("hongguo-\(UUID().uuidString).mmap").path
        let fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        guard ftruncate(fd, off_t(size)) == 0,
              let ptr = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              ptr != MAP_FAILED else {
            unlink(path)
            throw POSIXError(.ENOMEM)
        }
        _ = madvise(ptr, size, MADV_SEQUENTIAL)
        pointer = ptr
    }

    /// Unlink the filesystem entry once the emulator has mapped the shared region,
    /// avoiding orphan temp files and unnecessary directory-entry persistence.
    func unlinkPathOnce() {
        unlinkLock.withLock {
            guard !unlinked else { return }
            unlinked = true
            unlink(path)
        }
    }

    deinit {
        munmap(pointer, size)
        unlinkPathOnce()
    }
}

/// EmulatorController/streamScreenshot and streamInputEvent share a local h2c connection.
final class MetalMmapVideoClient: @unchecked Sendable {
    private let port: UInt16
    private let lock = NSLock()
    private let writeLock = NSLock()
    private let inputQueue = DispatchQueue(label: "dev.hongguomanju.input", qos: .userInteractive)
    private var socket: StreamSocket?
    private var generation = 0
    private var inputStreamId: UInt32 = 3
    private var receivedFrame = false
    private var ended = false

    var onMmapAttached: ((UnsafeMutableRawPointer, Int) -> Void)?
    var onMmapWillDetach: (() -> Void)?
    var onFrame: ((MmapVideoFrame) -> Void)?
    var onDisconnected: ((Int) -> Void)?
    var onLog: ((String) -> Void)?

    init(port: UInt16 = RuntimeConfig.grpcPort) { self.port = port }

    func isCurrent(_ id: Int) -> Bool { lock.withLock { generation == id } }

    func start() async throws {
        try Task.checkCancellation()
        let id = lock.withLock { () -> Int in
            invalidate()
            return generation
        }
        let mapping = try FrameMapping()
        let channel = StreamSocket(try await connectWithRetry(port: port, retries: 25))
        try sendH2InitStreams(fd: channel.fd, mmapPath: mapping.path)
        try lock.withLock {
            guard generation == id, !Task.isCancelled else { throw CancellationError() }
            socket = channel
            inputStreamId = 3
            receivedFrame = false
            ended = false
            onMmapAttached?(mapping.pointer, mapping.size)
        }
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.readLoop(channel, mapping: mapping)
        }

        // Fail a rejected stream or a sleeping display explicitly. A successful
        // TCP handshake alone cannot remove the launch overlay.
        do {
            for _ in 0..<200 {
                let ready = try lock.withLock { () -> Bool in
                    guard socket === channel else { throw CancellationError() }
                    guard !ended else { throw POSIXError(.ECONNRESET) }
                    return receivedFrame
                }
                if ready { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw NSError(domain: "MetalMmapVideoClient", code: 5006,
                          userInfo: [NSLocalizedDescriptionKey: "画面首帧超时，请重试连接"])
        } catch {
            lock.withLock { if socket === channel { invalidate() } }
            throw error
        }
    }

    private func invalidate() {
        generation += 1
        guard let socket else { return }
        self.socket = nil
        socket.shutdown()
        onMmapWillDetach?()
    }

    func stop() { lock.withLock { invalidate() } }

    private func enqueueInputPayload(_ grpcFrame: Data, on channel: StreamSocket) {
        inputQueue.async { [weak self] in
            guard let self else { return }
            let sid: UInt32? = self.lock.withLock {
                guard self.socket === channel else { return nil }
                return self.inputStreamId
            }
            guard let sid else { return }
            var frame = Data(capacity: 9 + grpcFrame.count)
            self.appendH2Frame(&frame, type: 0x00, flags: 0x00, streamId: sid, payload: grpcFrame)
            if !self.sendAllLocked(fd: channel.fd, data: frame) { channel.shutdown() }
        }
    }

    /// Injects a hardware keyboard keypress via HTTP/2 input stream (`InputEvent { KeyboardEvent key_event = 1 }`).
    /// Evdev keycodes: Back = 158, Enter = 28, Backspace = 14, MediaPause = 119, VolumeUp = 115.
    func sendHardwareKey(evdevCode: Int) {
        guard let channel = lock.withLock({ socket }) else { return }

        // KeyboardEvent { codeType = Evdev(1) (field 1), eventType = keypress(2) (field 2), keyCode = evdevCode (field 3) }
        var kbPB = Data([0x08, 0x01, 0x10, 0x02, 0x18])
        appendVarint(&kbPB, UInt64(evdevCode))

        // InputEvent { KeyboardEvent key_event = 1 }
        var iePB = Data([0x0A])
        appendVarint(&iePB, UInt64(kbPB.count))
        iePB.append(kbPB)

        var grpcFrame = Data(capacity: 5 + iePB.count)
        grpcFrame.append(0x00)
        appendBE(&grpcFrame, UInt32(iePB.count))
        grpcFrame.append(iePB)

        enqueueInputPayload(grpcFrame, on: channel)
    }

    /// Injects a hardware multi-touch event directly into QEMU's `virtio_input_multi_touch` via HTTP/2 input stream.
    /// Coordinates `(x, y)` are in natural (unrotated) physical panel pixels — 100% accurate in EVERY rotation (`0°/90°/180°/270°`)!
    func sendPanelTouch(x: Int, y: Int, pressure: Int, identifier: Int = 0) {
        guard let channel = lock.withLock({ socket }) else { return }

        let cx = max(1, x)
        let cy = max(1, y)

        // Touch { x = 1, y = 2, identifier = 3, pressure = 4 }
        var touchPB = Data()
        touchPB.append(0x08); appendVarint(&touchPB, UInt64(cx))
        touchPB.append(0x10); appendVarint(&touchPB, UInt64(cy))
        if identifier > 0 { touchPB.append(0x18); appendVarint(&touchPB, UInt64(identifier)) }
        if pressure > 0 { touchPB.append(0x20); appendVarint(&touchPB, UInt64(pressure)) }

        // TouchEvent { repeated Touch touches = 1 }
        var tePB = Data([0x0A])
        appendVarint(&tePB, UInt64(touchPB.count))
        tePB.append(touchPB)

        // InputEvent { TouchEvent touch_event = 2 }
        var iePB = Data([0x12])
        appendVarint(&iePB, UInt64(tePB.count))
        iePB.append(tePB)

        var grpcFrame = Data(capacity: 5 + iePB.count)
        grpcFrame.append(0x00)
        appendBE(&grpcFrame, UInt32(iePB.count))
        grpcFrame.append(iePB)

        enqueueInputPayload(grpcFrame, on: channel)
    }

    /// Re-opens a fresh client-streaming `streamInputEvent` HTTP/2 stream if the server ever reset the previous one.
    /// Serialized on `inputQueue` so `HEADERS` is always sent strictly before any `DATA` frame on `newSid`.
    private func reopenInputStream(_ channel: StreamSocket, resetStreamId: UInt32) {
        inputQueue.async { [weak self] in
            guard let self else { return }
            let nextSid: UInt32? = self.lock.withLock {
                guard self.socket === channel, self.inputStreamId == resetStreamId else { return nil }
                return self.inputStreamId + 2
            }
            guard let newSid = nextSid else { return }
            var out = Data()
            var hpack = Data()
            hpack.append(0x83) // :method: POST
            hpack.append(0x86) // :scheme: http
            self.appendHPACKLiteral(&hpack, indexedName: 4, value: "/android.emulation.control.EmulatorController/streamInputEvent")
            self.appendHPACKLiteral(&hpack, indexedName: 1, value: "127.0.0.1:\(self.port)")
            self.appendHPACKLiteral(&hpack, indexedName: 31, value: "application/grpc")
            self.appendHPACKNewHeader(&hpack, name: "te", value: "trailers")
            self.appendH2Frame(&out, type: 0x01, flags: 0x04, streamId: newSid, payload: hpack)
            guard self.sendAllLocked(fd: channel.fd, data: out) else {
                channel.shutdown()
                return
            }
            self.lock.withLock {
                if self.socket === channel { self.inputStreamId = newSid }
            }
            self.onLog?("[MetalMmap] 触控通道已自动无感重连（stream \(newSid)）")
        }
    }

    // MARK: - Minimal Cleartext HTTP/2 (h2c) Client

    private func sendH2InitStreams(fd: Int32, mmapPath: String) throws {
        var out = Data()

        // HTTP/2 connection preface
        out.append("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".data(using: .ascii)!)

        // Client SETTINGS: INITIAL_WINDOW_SIZE (0x04) = 16MB, MAX_FRAME_SIZE (0x05) = 1MB
        var settingsPayload = Data()
        appendBE(&settingsPayload, UInt16(0x04))
        appendBE(&settingsPayload, UInt32(16 * 1024 * 1024))
        appendBE(&settingsPayload, UInt16(0x05))
        appendBE(&settingsPayload, UInt32(1 * 1024 * 1024))
        appendH2Frame(&out, type: 0x04, flags: 0x00, streamId: 0, payload: settingsPayload)

        // Connection-level WINDOW_UPDATE (+32MB so server never pauses)
        var wu = Data()
        appendBE(&wu, UInt32(32 * 1024 * 1024))
        appendH2Frame(&out, type: 0x08, flags: 0x00, streamId: 0, payload: wu)

        // Stream 1: streamScreenshot (server streaming uncompressed MMAP RGBA8888)
        var hpack1 = Data()
        hpack1.append(0x83) // :method: POST
        hpack1.append(0x86) // :scheme: http
        appendHPACKLiteral(&hpack1, indexedName: 4, value: "/android.emulation.control.EmulatorController/streamScreenshot")
        appendHPACKLiteral(&hpack1, indexedName: 1, value: "127.0.0.1:\(port)")
        appendHPACKLiteral(&hpack1, indexedName: 31, value: "application/grpc")
        appendHPACKNewHeader(&hpack1, name: "te", value: "trailers")
        appendH2Frame(&out, type: 0x01, flags: 0x04, streamId: 1, payload: hpack1) // END_HEADERS

        // Protobuf request: ImageFormat { format = 1 (RGBA8888), transport = { channel = 1 (MMAP), handle = "file://..." } }
        let handleBytes = ("file://" + mmapPath).data(using: .utf8)!
        var transportPB = Data([0x08, 0x01, 0x12])
        appendVarint(&transportPB, UInt64(handleBytes.count))
        transportPB.append(handleBytes)

        var reqPB = Data([0x08, 0x01, 0x32])
        appendVarint(&reqPB, UInt64(transportPB.count))
        reqPB.append(transportPB)

        var grpcFrame = Data(capacity: 5 + reqPB.count)
        grpcFrame.append(0x00)
        appendBE(&grpcFrame, UInt32(reqPB.count))
        grpcFrame.append(reqPB)
        appendH2Frame(&out, type: 0x00, flags: 0x01, streamId: 1, payload: grpcFrame) // END_STREAM

        // Stream 3: streamInputEvent (client streaming hardware multi-touch, stays open!)
        var hpack3 = Data()
        hpack3.append(0x83) // :method: POST
        hpack3.append(0x86) // :scheme: http
        appendHPACKLiteral(&hpack3, indexedName: 4, value: "/android.emulation.control.EmulatorController/streamInputEvent")
        appendHPACKLiteral(&hpack3, indexedName: 1, value: "127.0.0.1:\(port)")
        appendHPACKLiteral(&hpack3, indexedName: 31, value: "application/grpc")
        appendHPACKNewHeader(&hpack3, name: "te", value: "trailers")
        appendH2Frame(&out, type: 0x01, flags: 0x04, streamId: 3, payload: hpack3) // END_HEADERS (no END_STREAM)

        if !sendAllLocked(fd: fd, data: out) {
            throw NSError(domain: "MetalMmapVideoClient", code: 5004, userInfo: [NSLocalizedDescriptionKey: "发送 gRPC 显存与触控请求失败"])
        }
    }

    private func readLoop(_ channel: StreamSocket, mapping: FrameMapping) {
        let fd = channel.fd
        defer {
            lock.withLock {
                if socket === channel {
                    ended = true
                    if receivedFrame { onDisconnected?(generation) }
                }
            }
        }
        // Reusable buffers eliminate ~240 per-second heap allocations on the 60 fps frame loop.
        var headerBuf = [UInt8](repeating: 0, count: 9)
        var payloadBuf = [UInt8]()
        payloadBuf.reserveCapacity(4096)
        var grpcBuf = [UInt8]()
        grpcBuf.reserveCapacity(4096)
        var grpcOffset = 0
        var pendingWindowAck: UInt32 = 0

        while lock.withLock({ socket === channel }) {
            guard readExactly(fd: fd, into: &headerBuf, count: 9) else { break }
            let length = (Int(headerBuf[0]) << 16) | (Int(headerBuf[1]) << 8) | Int(headerBuf[2])
            guard length <= 1_048_576 else { break }
            let type = headerBuf[3]
            let flags = headerBuf[4]
            let streamId = readUInt32BE(headerBuf, offset: 5) & 0x7FFFFFFF

            if length > 0 {
                guard readExactly(fd: fd, into: &payloadBuf, count: length) else { break }
            }

            switch type {
            case 0x04: // SETTINGS -> send ACK unless it already is an ACK
                if (flags & 0x01) == 0 {
                    var ack = Data()
                    appendH2Frame(&ack, type: 0x04, flags: 0x01, streamId: 0, payload: Data())
                    _ = sendAllLocked(fd: fd, data: ack)
                }

            case 0x06: // PING -> echo ACK
                if (flags & 0x01) == 0 && length == 8 {
                    var ack = Data()
                    appendH2Frame(&ack, type: 0x06, flags: 0x01, streamId: 0, payload: Data(payloadBuf[0..<8]))
                    _ = sendAllLocked(fd: fd, data: ack)
                }

            case 0x00: // DATA on stream 1
                if streamId == 1 && length > 0 {
                    grpcBuf.append(contentsOf: payloadBuf[0..<length])
                    pendingWindowAck += UInt32(length)
                    if pendingWindowAck >= 32_768 {
                        var wuFrames = Data()
                        var inc = Data()
                        appendBE(&inc, pendingWindowAck)
                        appendH2Frame(&wuFrames, type: 0x08, flags: 0x00, streamId: 0, payload: inc)
                        appendH2Frame(&wuFrames, type: 0x08, flags: 0x00, streamId: 1, payload: inc)
                        _ = sendAllLocked(fd: fd, data: wuFrames)
                        pendingWindowAck = 0
                    }
                    guard drainGRPCMessages(&grpcBuf, offset: &grpcOffset, channel: channel, mapping: mapping) else { return }
                }

            case 0x01: // HEADERS on stream 1 (check for immediate gRPC error trailers / END_STREAM)
                if streamId == 1 && (flags & 0x01) != 0 {
                    let msg = String(decoding: payloadBuf[0..<length], as: UTF8.self)
                    onLog?("[MetalMmap] gRPC 拒绝显存通道：\(msg.prefix(200))")
                    break
                }

            case 0x03, 0x07: // RST_STREAM or GOAWAY
                let curInputSid = lock.withLock { inputStreamId }
                if type == 0x03 && streamId == curInputSid {
                    reopenInputStream(channel, resetStreamId: curInputSid)
                } else if type == 0x07 || streamId == 1 {
                    onLog?("[MetalMmap] 收到流终止帧 type=\(type) stream=\(streamId)")
                }

            default:
                break
            }

            if type == 0x07
                || (type == 0x03 && streamId == 1)
                || ((type == 0x00 || type == 0x01) && streamId == 1 && (flags & 0x01) != 0) {
                break
            }
        }

    }

    private func drainGRPCMessages(_ buffer: inout [UInt8], offset: inout Int,
                                   channel: StreamSocket, mapping: FrameMapping) -> Bool {
        while buffer.count - offset >= 5 {
            let length = Int(readUInt32BE(buffer, offset: offset + 1))
            guard buffer[offset] == 0, length <= 1_048_576 else { return false }
            if buffer.count - offset < 5 + length { break }
            let msgStart = offset + 5
            let msgEnd = msgStart + length
            offset = msgEnd
            guard let frame = parseImageProto(buffer, start: msgStart, end: msgEnd),
                  (1...16384).contains(frame.width), (1...16384).contains(frame.height) else { continue }
            let count = frame.width * frame.height * 4
            guard count <= mapping.size else { return false }
            let current = lock.withLock { socket === channel }
            guard current else { return false }
            mapping.unlinkPathOnce()
            onFrame?(MmapVideoFrame(width: frame.width, height: frame.height,
                                    rotation: frame.rotation, sequence: frame.seq,
                                    bytes: UnsafeRawPointer(mapping.pointer), byteCount: count))
            lock.withLock { if socket === channel { receivedFrame = true } }
        }
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset >= 4096 {
            buffer.removeFirst(offset)
            offset = 0
        }
        return true
    }

    // MARK: - Minimal Protobuf Parser for `Image { format: ImageFormat, seq: uint32 }`

    private func parseImageProto(_ data: [UInt8], start: Int, end: Int) -> (width: Int, height: Int, rotation: Int, seq: UInt32)? {
        var width = 0
        var height = 0
        var rotation = 0
        var seq: UInt32 = 0

        var i = start
        while i < end {
            guard let tag = readVarint(data, index: &i, end: end) else { break }
            let fieldNum = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch (fieldNum, wireType) {
            case (1, 2): // format: ImageFormat
                guard let len = readVarint(data, index: &i, end: end), len <= UInt64(end - i) else { return nil }
                let subEnd = i + Int(len)
                parseImageFormatProto(data, start: i, end: subEnd, width: &width, height: &height, rotation: &rotation)
                i = subEnd
            case (5, 0): // seq: uint32
                if let v = readVarint(data, index: &i, end: end) { seq = UInt32(truncatingIfNeeded: v) }
            default:
                if !skipWireField(data, wireType: wireType, index: &i, end: end) { return nil }
            }
        }
        return (width, height, rotation, seq)
    }

    private func parseImageFormatProto(_ data: [UInt8], start: Int, end: Int,
                                       width: inout Int, height: inout Int, rotation: inout Int) {
        var i = start
        while i < end {
            guard let tag = readVarint(data, index: &i, end: end) else { break }
            let fieldNum = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch (fieldNum, wireType) {
            case (2, 2): // rotation: Rotation { rotation = 1 }
                guard let len = readVarint(data, index: &i, end: end), len <= UInt64(end - i) else { return }
                let subEnd = i + Int(len)
                var j = i
                i = subEnd
                while j < subEnd {
                    guard let rTag = readVarint(data, index: &j, end: subEnd) else { break }
                    let rField = Int(rTag >> 3)
                    let rWire = Int(rTag & 0x07)
                    if rField == 1 && rWire == 0, let rv = readVarint(data, index: &j, end: subEnd) {
                        rotation = Int(rv & 3)
                    } else if !skipWireField(data, wireType: rWire, index: &j, end: subEnd) {
                        break
                    }
                }
            case (3, 0): // width
                if let v = readVarint(data, index: &i, end: end) { width = Int(clamping: v) }
            case (4, 0): // height
                if let v = readVarint(data, index: &i, end: end) { height = Int(clamping: v) }
            default:
                if !skipWireField(data, wireType: wireType, index: &i, end: end) { return }
            }
        }
    }

    // MARK: - Low-Level Binary / Socket Helpers

    private func connectWithRetry(port: UInt16, retries: Int) async throws -> Int32 {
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
            if ok { return fd }
            Darwin.close(fd)
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw NSError(domain: "MetalMmapVideoClient", code: 5005, userInfo: [NSLocalizedDescriptionKey: "连接本地 Metal 显存通道超时"])
    }

    private func sendAllLocked(fd: Int32, data: Data) -> Bool {
        writeLock.withLock {
            data.withUnsafeBytes { raw in
                guard var ptr = raw.baseAddress else { return false }
                var remaining = data.count
                while remaining > 0 {
                    let sent = Darwin.send(fd, ptr, remaining, 0)
                    if sent < 0 && errno == EINTR { continue }
                    if sent <= 0 { return false }
                    ptr = ptr.advanced(by: sent)
                    remaining -= sent
                }
                return true
            }
        }
    }

    private func readExactly(fd: Int32, into buffer: inout [UInt8], count: Int) -> Bool {
        if buffer.count < count { buffer.reserveCapacity(count); buffer = [UInt8](repeating: 0, count: count) }
        var total = 0
        return buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while total < count {
                let n = Darwin.recv(fd, base.advanced(by: total), count - total, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                total += n
            }
            return true
        }
    }

    private func appendH2Frame(_ out: inout Data, type: UInt8, flags: UInt8, streamId: UInt32, payload: Data) {
        let len = payload.count
        out.append(UInt8((len >> 16) & 0xFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(type)
        out.append(flags)
        appendBE(&out, streamId & 0x7FFFFFFF)
        out.append(payload)
    }

    private func appendHPACKLiteral(_ out: inout Data, indexedName: UInt8, value: String) {
        // Literal Header Field without Indexing - Indexed Name (4-bit prefix)
        if indexedName < 15 {
            out.append(indexedName)
        } else {
            out.append(0x0F)
            var rem = Int(indexedName) - 15
            while rem >= 128 {
                out.append(UInt8((rem & 0x7F) | 0x80))
                rem >>= 7
            }
            out.append(UInt8(rem))
        }
        appendHPACKString(&out, value)
    }

    private func appendHPACKNewHeader(_ out: inout Data, name: String, value: String) {
        out.append(0x00)
        appendHPACKString(&out, name)
        appendHPACKString(&out, value)
    }

    private func appendHPACKString(_ out: inout Data, _ value: String) {
        let bytes = Array(value.utf8)
        let n = bytes.count
        if n < 127 {
            out.append(UInt8(n))
        } else {
            out.append(0x7F)
            var rem = n - 127
            while rem >= 128 {
                out.append(UInt8((rem & 0x7F) | 0x80))
                rem >>= 7
            }
            out.append(UInt8(rem))
        }
        out.append(contentsOf: bytes)
    }

    private func appendVarint(_ out: inout Data, _ value: UInt64) {
        var v = value
        while true {
            let byte = UInt8(v & 0x7F)
            v >>= 7
            out.append(v != 0 ? (byte | 0x80) : byte)
            if v == 0 { break }
        }
    }

    private func readVarint(_ data: [UInt8], index: inout Int, end: Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < end {
            let b = data[index]
            index += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    private func skipWireField(_ data: [UInt8], wireType: Int, index: inout Int, end: Int) -> Bool {
        switch wireType {
        case 0: return readVarint(data, index: &index, end: end) != nil
        case 1: guard index + 8 <= end else { return false }; index += 8; return true
        case 2:
            guard let len = readVarint(data, index: &index, end: end), len <= UInt64(end - index) else { return false }
            index += Int(len); return true
        case 5: guard index + 4 <= end else { return false }; index += 4; return true
        default: return false
        }
    }

    private func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func readUInt32BE(_ data: [UInt8], offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }
}
