import Darwin
import Foundation

/// Fallback for systems where Android's output mix is unavailable.
final class GrpcAudioClient: @unchecked Sendable {
    private let port: UInt16
    private let lock = NSLock()
    private var socket: StreamSocket?
    private var generation = 0

    var onPCM: ((Data) -> Void)?
    var onDisconnected: (() -> Void)?
    var onLog: ((String) -> Void)?

    init(port: UInt16 = RuntimeConfig.grpcPort) { self.port = port }

    func start() async throws {
        try Task.checkCancellation()
        let id = lock.withLock { () -> Int in
            socket?.shutdown()
            socket = nil
            generation += 1
            return generation
        }
        let channel = StreamSocket(try await connectWithRetry(port: port, retries: 20))
        try sendH2StreamAudioRequest(fd: channel.fd)
        try lock.withLock {
            guard generation == id, !Task.isCancelled else { throw CancellationError() }
            socket = channel
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.readLoop(channel)
        }
    }

    func stop() {
        lock.withLock {
            generation += 1
            socket?.shutdown()
            socket = nil
        }
    }

    // MARK: - Minimal Cleartext HTTP/2 (h2c) for EmulatorController/streamAudio

    private func sendH2StreamAudioRequest(fd: Int32) throws {
        var out = Data()
        out.append("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".data(using: .ascii)!)

        var settingsPayload = Data()
        appendBE(&settingsPayload, UInt16(0x04))
        appendBE(&settingsPayload, UInt32(16 * 1024 * 1024))
        appendBE(&settingsPayload, UInt16(0x05))
        appendBE(&settingsPayload, UInt32(1 * 1024 * 1024))
        appendH2Frame(&out, type: 0x04, flags: 0x00, streamId: 0, payload: settingsPayload)

        var wu = Data()
        appendBE(&wu, UInt32(32 * 1024 * 1024))
        appendH2Frame(&out, type: 0x08, flags: 0x00, streamId: 0, payload: wu)

        var hpack = Data()
        hpack.append(0x83) // :method: POST
        hpack.append(0x86) // :scheme: http
        appendHPACKLiteral(&hpack, indexedName: 4, value: "/android.emulation.control.EmulatorController/streamAudio")
        appendHPACKLiteral(&hpack, indexedName: 1, value: "127.0.0.1:\(port)")
        appendHPACKLiteral(&hpack, indexedName: 31, value: "application/grpc")
        appendHPACKNewHeader(&hpack, name: "te", value: "trailers")
        appendH2Frame(&out, type: 0x01, flags: 0x04, streamId: 1, payload: hpack)

        // AudioFormat { samplingRate = 48000 (1), channels = Stereo=1 (2), format = AUD_FMT_S16=1 (3), mode = MODE_REAL_TIME=1 (4) }
        var reqPB = Data([0x08])
        appendVarint(&reqPB, 48_000)
        reqPB.append(contentsOf: [0x10, 0x01, 0x18, 0x01, 0x20, 0x01])

        var grpcFrame = Data(capacity: 5 + reqPB.count)
        grpcFrame.append(0x00)
        appendBE(&grpcFrame, UInt32(reqPB.count))
        grpcFrame.append(reqPB)
        appendH2Frame(&out, type: 0x00, flags: 0x01, streamId: 1, payload: grpcFrame)

        if !sendAll(fd: fd, data: out) {
            throw NSError(domain: "GrpcAudioClient", code: 6101, userInfo: [NSLocalizedDescriptionKey: "发送 gRPC 音频流请求失败"])
        }
    }

    private func readLoop(_ channel: StreamSocket) {
        let fd = channel.fd
        defer {
            lock.withLock {
                if socket === channel {
                    socket = nil
                    onDisconnected?()
                }
            }
        }
        var grpcBuffer = Data()
        var pendingWindowAck: UInt32 = 0

        while lock.withLock({ socket === channel }) {
            guard let hdr = readExactly(fd: fd, count: 9) else { break }
            let length = (Int(hdr[0]) << 16) | (Int(hdr[1]) << 8) | Int(hdr[2])
            guard length <= 1_048_576 else { break }
            let type = hdr[3]
            let flags = hdr[4]
            let streamId = readUInt32BE(hdr, offset: 5) & 0x7FFFFFFF

            var payload = Data()
            if length > 0 {
                guard let p = readExactly(fd: fd, count: length) else { break }
                payload = p
            }

            switch type {
            case 0x04: // SETTINGS
                if (flags & 0x01) == 0 {
                    var ack = Data()
                    appendH2Frame(&ack, type: 0x04, flags: 0x01, streamId: 0, payload: Data())
                    _ = sendAll(fd: fd, data: ack)
                }

            case 0x06: // PING
                if (flags & 0x01) == 0 && payload.count == 8 {
                    var ack = Data()
                    appendH2Frame(&ack, type: 0x06, flags: 0x01, streamId: 0, payload: payload)
                    _ = sendAll(fd: fd, data: ack)
                }

            case 0x00: // DATA on stream 1
                if streamId == 1 && !payload.isEmpty {
                    grpcBuffer.append(payload)
                    pendingWindowAck += UInt32(payload.count)
                    if pendingWindowAck >= 65_536 {
                        var wuFrames = Data()
                        var inc = Data()
                        appendBE(&inc, pendingWindowAck)
                        appendH2Frame(&wuFrames, type: 0x08, flags: 0x00, streamId: 0, payload: inc)
                        appendH2Frame(&wuFrames, type: 0x08, flags: 0x00, streamId: 1, payload: inc)
                        _ = sendAll(fd: fd, data: wuFrames)
                        pendingWindowAck = 0
                    }
                    guard drainAudioPackets(&grpcBuffer, channel: channel) else { return }
                }

            case 0x01:
                if streamId == 1 && (flags & 0x01) != 0 {
                    onLog?("[GrpcAudio] 音频流已结束")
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

    private func drainAudioPackets(_ buffer: inout Data, channel: StreamSocket) -> Bool {
        while buffer.count >= 5 {
            let base = buffer.startIndex
            let msgLen = Int(readUInt32BE(buffer, offset: base + 1))
            guard buffer[base] == 0, msgLen <= 1_048_576 else { return false }
            if buffer.count < 5 + msgLen { break }
            let msgBytes = buffer.subdata(in: (base + 5)..<(base + 5 + msgLen))
            buffer = Data(buffer.dropFirst(5 + msgLen))

            if let pcm = parseAudioPacketBytes(msgBytes), !pcm.isEmpty {
                lock.withLock {
                    if socket === channel { onPCM?(pcm) }
                }
            }
        }
        return true
    }

    /// Parses `AudioPacket { bytes audio = 3; }`
    private func parseAudioPacketBytes(_ data: Data) -> Data? {
        var i = 0
        let count = data.count
        while i < count {
            guard let tag = readVarint(data, index: &i) else { break }
            let fieldNum = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            if fieldNum == 3 && wireType == 2 {
                guard let len = readVarint(data, index: &i), len <= UInt64(count - i) else { return nil }
                return data.subdata(in: i..<(i + Int(len)))
            } else if !skipWireField(data, wireType: wireType, index: &i) {
                return nil
            }
        }
        return nil
    }

    // MARK: - Low-Level Helpers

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
            try await Task.sleep(nanoseconds: 120_000_000)
        }
        throw NSError(domain: "GrpcAudioClient", code: 6102, userInfo: [NSLocalizedDescriptionKey: "连接本地立体声音频通道超时"])
    }

    private func sendAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard var ptr = raw.baseAddress else { return false }
            var rem = data.count
            while rem > 0 {
                let n = Darwin.send(fd, ptr, rem, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                ptr = ptr.advanced(by: n)
                rem -= n
            }
            return true
        }
    }

    private func readExactly(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var total = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while total < count {
                let n = Darwin.recv(fd, base.advanced(by: total), count - total, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        return ok ? data : nil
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

    private func appendHPACKNewHeader(_ out: inout Data, name: String, value: String) {
        out.append(0x00)
        for str in [name, value] {
            let bytes = Array(str.utf8)
            out.append(UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
    }

    private func appendVarint(_ out: inout Data, _ value: UInt64) {
        var v = value
        while true {
            let b = UInt8(v & 0x7F)
            v >>= 7
            out.append(v != 0 ? (b | 0x80) : b)
            if v == 0 { break }
        }
    }

    private func readVarint(_ data: Data, index: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < data.count {
            let b = data[index]
            index += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    private func skipWireField(_ data: Data, wireType: Int, index: inout Int) -> Bool {
        switch wireType {
        case 0: return readVarint(data, index: &index) != nil
        case 1: guard index + 8 <= data.count else { return false }; index += 8; return true
        case 2:
            guard let len = readVarint(data, index: &index), len <= UInt64(data.count - index) else { return false }
            index += Int(len); return true
        case 5: guard index + 4 <= data.count else { return false }; index += 4; return true
        default: return false
        }
    }

    private func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }
}
