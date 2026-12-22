import Darwin
import Foundation

/// A reader and any pending writes retain the same descriptor. shutdown wakes
/// blocking reads; close runs only after the last operation releases the socket.
final class StreamSocket: @unchecked Sendable {
    let fd: Int32

    init(_ fd: Int32) {
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    func shutdown() { Darwin.shutdown(fd, SHUT_RDWR) }
    deinit { Darwin.close(fd) }
}
