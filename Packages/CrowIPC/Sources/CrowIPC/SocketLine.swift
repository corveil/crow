import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Reads one newline-terminated message from a socket, for both ends of the
/// JSON-RPC socket.
///
/// A connection carries one request and one reply, so bytes after the newline
/// belong to nobody and reading past it is safe.
enum SocketLine {
    enum Result: Equatable {
        /// The bytes before the newline.
        case line(Data)
        /// The peer closed first; what came before.
        case closed(Data)
        /// `limit` bytes came without a newline.
        case tooLong
        /// `read` failed with this errno (`EAGAIN` for a receive timeout).
        case failed(Int32)
    }

    static func read(from fd: Int32, limit: Int) -> Result {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if count < 0 {
                if errno == EINTR { continue }  // interrupted by signal; retry
                return .failed(errno)
            }
            if count == 0 { return .closed(data) }
            let end = chunk[..<count].firstIndex(of: UInt8(ascii: "\n"))
            data.append(contentsOf: chunk[..<(end ?? count)])
            if data.count >= limit { return .tooLong }
            if end != nil { return .line(data) }
        }
    }
}
