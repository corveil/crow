import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import CrowIPC

// MARK: - Helpers

/// Create a unique socket path in a temp directory for each test.
private func tempSocketPath() -> String {
    let dir = NSTemporaryDirectory()
    return (dir as NSString).appendingPathComponent("crow-test-\(UUID().uuidString).sock")
}

/// Thread-safe counter for use in @Sendable closures.
private actor Counter {
    private var count = 0
    func increment() -> Int {
        count += 1
        return count
    }
}

/// Start a server with the given handlers at the given socket path.
/// Returns the server (caller must stop it).
private func startServer(
    path: String,
    handlers: [String: CommandRouter.Handler]
) throws -> SocketServer {
    let router = CommandRouter(handlers: handlers)
    let server = SocketServer(socketPath: path, router: router)
    try server.start()
    // Give the accept loop a moment to start
    Thread.sleep(forTimeInterval: 0.05)
    return server
}

// MARK: - Round-Trip Tests

@Test func basicRoundTrip() throws {
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [
        "echo": { @Sendable params in params },
    ])
    defer { server.stop(); unlink(path) }

    let client = SocketClient(socketPath: path)
    let response = try client.send(method: "echo", params: ["msg": .string("hello")])
    #expect(response.result?["msg"] == .string("hello"))
    #expect(response.error == nil)
}

@Test func roundTripWithMainActorHop() throws {
    // Exercises handlers that hop to MainActor while the accept thread blocks on
    // semaphore.wait() — the IPC path crowd CLI uses on Linux (CROW-645).
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [
        "hop": { @Sendable _ in
            await MainActor.run { }
            return ["ok": .bool(true)]
        },
    ])
    defer { server.stop(); unlink(path) }

    let client = SocketClient(socketPath: path)
    let response = try client.send(method: "hop")
    #expect(response.result?["ok"] == .bool(true))
    #expect(response.error == nil)
}

@Test func largeResponseSucceeds() throws {
    let path = tempSocketPath()
    // Generate a string just under 1MB (leave room for JSON framing)
    let largeString = String(repeating: "x", count: 900_000)
    let server = try startServer(path: path, handlers: [
        "large": { @Sendable _ in ["data": .string(largeString)] },
    ])
    defer { server.stop(); unlink(path) }

    let client = SocketClient(socketPath: path)
    let response = try client.send(method: "large")
    #expect(response.result?["data"]?.stringValue?.count == 900_000)
}

@Test func oversizedRequestReturnsSizeError() throws {
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [
        "echo": { @Sendable params in params },
    ])
    defer { server.stop(); unlink(path) }

    // Build a request with payload > 1MB
    let bigValue = String(repeating: "A", count: SocketServer.maxMessageSize + 100)
    let client = SocketClient(socketPath: path)
    let response = try client.send(method: "echo", params: ["big": .string(bigValue)])
    // Server should return a parse error (message too large)
    #expect(response.error?.code == RPCErrorCode.parseError)
}

@Test func invalidJSONReturnsParseError() throws {
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [:])
    defer { server.stop(); unlink(path) }

    // Connect manually and send garbage
    let fd = socket(AF_UNIX, crowSockStream, 0)
    defer { close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    path.withCString { ptr in
        withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
            pathPtr.withMemoryRebound(to: CChar.self, capacity: 104) { dest in
                _ = strlcpy(dest, ptr, 104)
            }
        }
    }
    _ = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }

    // Send invalid JSON
    let garbage = "not json at all\n".data(using: .utf8)!
    garbage.withUnsafeBytes { ptr in
        _ = write(fd, ptr.baseAddress!, ptr.count)
    }

    // Set a read timeout so we don't hang
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    // Read response
    var responseData = Data()
    var byte: UInt8 = 0
    while true {
        let bytesRead = read(fd, &byte, 1)
        if bytesRead <= 0 { break }
        if byte == UInt8(ascii: "\n") { break }
        responseData.append(byte)
    }

    let response = try JSONDecoder().decode(JSONRPCResponse.self, from: responseData)
    #expect(response.error?.code == RPCErrorCode.parseError)
}

@Test func multipleSequentialConnections() throws {
    let path = tempSocketPath()
    let counter = Counter()
    let server = try startServer(path: path, handlers: [
        "count": { @Sendable _ in
            let n = await counter.increment()
            return ["n": .int(n)]
        },
    ])
    defer { server.stop(); unlink(path) }

    let client = SocketClient(socketPath: path)
    for i in 1...5 {
        let response = try client.send(method: "count")
        #expect(response.result?["n"] == .int(i))
    }
}

@Test func unknownMethodReturnsError() throws {
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [:])
    defer { server.stop(); unlink(path) }

    let client = SocketClient(socketPath: path)
    let response = try client.send(method: "does-not-exist")
    #expect(response.error?.code == RPCErrorCode.methodNotFound)
}

@Test func socketFilePermissions() throws {
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [:])
    defer { server.stop(); unlink(path) }

    let attrs = try FileManager.default.attributesOfItem(atPath: path)
    let perms = attrs[.posixPermissions] as? Int
    // 0o600 == 384 in decimal (owner read+write only)
    #expect(perms == 0o600)
}

@Test func clientTimeoutOnSlowHandler() throws {
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [
        "slow": { @Sendable _ in
            // Sleep longer than the client timeout — but use a modest
            // duration since the test itself must complete.
            try await Task.sleep(nanoseconds: 60_000_000_000) // 60s
            return [:]
        },
    ])
    defer { server.stop(); unlink(path) }

    // Use a custom client with a very short timeout for testing.
    // We can't easily override the timeout constant, so we'll test
    // the timeout mechanism by connecting manually with a 1s timeout.
    let fd = socket(AF_UNIX, crowSockStream, 0)
    defer { close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    path.withCString { ptr in
        withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
            pathPtr.withMemoryRebound(to: CChar.self, capacity: 104) { dest in
                _ = strlcpy(dest, ptr, 104)
            }
        }
    }
    let connectResult = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    #expect(connectResult == 0)

    // Set a 1-second read timeout
    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    // Send a valid request for the slow handler
    let request = JSONRPCRequest(id: 1, method: "slow")
    var data = try JSONEncoder().encode(request)
    data.append(UInt8(ascii: "\n"))
    data.withUnsafeBytes { ptr in
        _ = write(fd, ptr.baseAddress!, ptr.count)
    }

    // Read should timeout
    var byte: UInt8 = 0
    let bytesRead = read(fd, &byte, 1)
    #expect(bytesRead < 0)
    #expect(errno == EAGAIN || errno == EWOULDBLOCK)
}

@Test func connectionToNonexistentSocketFails() {
    let client = SocketClient(socketPath: "/tmp/nonexistent-crow-test.sock")
    #expect(throws: SocketError.self) {
        _ = try client.send(method: "test")
    }
}

@Test func nestedObjectParamsSurviveRoundTrip() throws {
    // The `job-add`/`job-edit` RPCs send the schedule as a nested JSON object
    // and prompts as an array (CROW-604) — assert compound JSONValue params
    // survive client → server → handler → response intact.
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [
        "job-add": { @Sendable params in
            ["schedule": params["schedule"] ?? .null, "prompts": params["prompts"] ?? .null]
        },
    ])
    defer { server.stop(); unlink(path) }

    let schedule = JSONValue.object([
        "type": .string("dailyAt"),
        "hour": .int(9),
        "minute": .int(30),
        "weekdays": .array([.int(2), .int(6)]),
    ])
    let prompts = JSONValue.array([.string("first"), .string("second")])
    let client = SocketClient(socketPath: path)
    let response = try client.send(method: "job-add", params: ["schedule": schedule, "prompts": prompts])
    #expect(response.error == nil)
    #expect(response.result?["schedule"] == schedule)
    #expect(response.result?["prompts"] == prompts)
}

// MARK: - Fire-and-Forget (post) Tests

/// #903: `post` must not block on the handler. The handler here records receipt
/// and then sleeps far longer than the test — yet `post` returns promptly and
/// the daemon still processes the event. `send` would have stalled on the reply.
@Test func postReturnsWithoutWaitingForHandler() throws {
    let path = tempSocketPath()
    // Signaled by the handler on entry; a DispatchSemaphore is Sendable, so it
    // is safe to capture in the @Sendable handler closure.
    let received = DispatchSemaphore(value: 0)
    let server = try startServer(path: path, handlers: [
        "hook-event": { @Sendable _ in
            received.signal()
            try await Task.sleep(nanoseconds: 60_000_000_000) // 60s — never replies in test
            return [:]
        },
    ])
    defer { server.stop(); unlink(path) }

    let client = SocketClient(socketPath: path)
    let start = Date()
    try client.post(method: "hook-event", params: ["event_name": .string("Stop")])
    // The client returned without reading, so it can't have waited on the 60s
    // handler; this guards against a regression that reintroduces the read.
    #expect(Date().timeIntervalSince(start) < 5)

    // The daemon still processes the event once its handler runs.
    #expect(received.wait(timeout: .now() + 2) == .success)
}

/// A missing daemon surfaces as `connectionFailed`, which `forwardHookEvent`
/// catches to stay a silent no-op — so `post` must raise that specific case for
/// an absent socket (not merely some `SocketError`; `createFailed` wouldn't be
/// caught).
@Test func postToNonexistentSocketThrows() {
    let client = SocketClient(socketPath: tempSocketPath())
    do {
        try client.post(method: "hook-event")
        Issue.record("expected post to throw for an absent socket")
    } catch SocketError.connectionFailed {
        // expected
    } catch {
        Issue.record("expected connectionFailed, got \(error)")
    }
}

@Test func clientAcceptsPerCallTimeout() throws {
    // `job run` passes a longer read timeout; a short one must still time out.
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: [
        "slow": { @Sendable _ in
            try await Task.sleep(nanoseconds: 60_000_000_000) // 60s
            return [:]
        },
    ])
    defer { server.stop(); unlink(path) }

    let client = SocketClient(socketPath: path)
    #expect(throws: SocketError.self) {
        _ = try client.send(method: "slow", timeoutSeconds: 1)
    }
}

// MARK: - Reading and backlog

/// A reply and a request far past one read, so they arrive in many pieces.
@Test func aLargeMessageArrivesWholeBothWays() throws {
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: ["echo": { @Sendable params in params }])
    defer { server.stop(); unlink(path) }

    for size in [65_490, 65_536, 200_000, 900_000] {
        let text = String((0..<size).map { Character(UnicodeScalar(UInt8(97 + $0 % 26))) })
        let reply = try SocketClient(socketPath: path).send(method: "echo", params: ["x": .string(text)])
        #expect(reply.result?["x"]?.stringValue == text, "\(size) bytes")
    }
}

@Test func aLineEndsAtItsNewlineWhateverTheSplit() throws {
    func read(_ parts: [String], limit: Int = 100, close closes: Bool = false) throws -> SocketLine.Result {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, crowSockStream, 0, &fds) == 0)
        defer { close(fds[0]); if !closes { close(fds[1]) } }
        let writer = fds[1]
        let done = DispatchSemaphore(value: 0)
        Thread {
            for part in parts {
                _ = part.withCString { write(writer, $0, strlen($0)) }
                usleep(20_000)
            }
            if closes { close(writer) }
            done.signal()
        }.start()
        let result = SocketLine.read(from: fds[0], limit: limit)
        done.wait()
        return result
    }
    for parts in [["abc\n"], ["a", "bc\n"], ["ab", "c\n"], ["abc", "\n"], ["a", "b", "c", "\n"], ["abc\nrest"]] {
        #expect(try read(parts) == .line(Data("abc".utf8)), "\(parts)")
    }
    #expect(try read(["\n"]) == .line(Data()))
    #expect(try read(["abc"], close: true) == .closed(Data("abc".utf8)))
    #expect(try read([String(repeating: "x", count: 99) + "\n"]) == .line(Data(repeating: 120, count: 99)))
    #expect(try read([String(repeating: "x", count: 100) + "\n"]) == .tooLong)
}

/// The newline as the last byte of a full read, and as the first of the next.
@Test func aLineMayEndOnEitherSideOfAFullRead() throws {
    for count in 65_534...65_537 {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, crowSockStream, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        var room: Int32 = 200_000
        setsockopt(fds[1], SOL_SOCKET, SO_SNDBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        let line = Data(repeating: 120, count: count)
        // All of it is waiting before the read starts, so the reads are full.
        let sent = (line + Data("\n".utf8)).withUnsafeBytes { write(fds[1], $0.baseAddress, $0.count) }
        #expect(sent == count + 1)
        #expect(SocketLine.read(from: fds[0], limit: 100_000) == .line(line), "\(count) bytes")
    }
}

/// A read takes what has arrived, not one byte. A datagram shows how much one
/// read asks for: the kernel drops what the read had no room for.
@Test func oneReadTakesAWholeChunk() {
    var fds: [Int32] = [0, 0]
    #if canImport(Darwin)
    let datagram = SOCK_DGRAM
    #else
    let datagram = Int32(SOCK_DGRAM.rawValue)
    #endif
    #expect(socketpair(AF_UNIX, datagram, 0, &fds) == 0)
    defer { close(fds[0]); close(fds[1]) }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fds[0], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    let message = Data(repeating: 120, count: 1_000) + Data("\n".utf8)
    _ = message.withUnsafeBytes { write(fds[1], $0.baseAddress, $0.count) }
    #expect(SocketLine.read(from: fds[0], limit: 10_000) == .line(message.dropLast()))
}

/// Both ends go through that read: a 900 KB echo is 1.8 million system calls
/// when they read byte by byte. A count, not a time, so a loaded machine can't
/// fail it. Linux counts only `read`, which is what the old loops called.
@Test func aLargeEchoTakesFewSystemCalls() throws {
    let path = tempSocketPath()
    let server = try startServer(path: path, handlers: ["echo": { @Sendable params in params }])
    defer { server.stop(); unlink(path) }

    let before = try #require(systemCalls())
    _ = try SocketClient(socketPath: path).send(
        method: "echo", params: ["x": .string(String(repeating: "x", count: 900_000))])
    #expect(try #require(systemCalls()) - before < 400_000)
}

/// System calls this process has made; on Linux, its `read` calls.
private func systemCalls() -> Int? {
    #if canImport(Darwin)
    var info = task_events_info()
    var count = mach_msg_type_number_t(MemoryLayout<task_events_info>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), $0, &count)
        }
    }
    return status == KERN_SUCCESS ? Int(info.syscalls_unix) : nil
    #else
    return (try? String(contentsOfFile: "/proc/self/io", encoding: .utf8))?
        .split(separator: "\n").first { $0.hasPrefix("syscr:") }
        .flatMap { Int($0.dropFirst(6).trimmingCharacters(in: .whitespaces)) }
    #endif
}

/// Binds and listens as crowd does, but accepts only after the hook has
/// returned: crowd when it can't get to its socket. A hook must hand over a
/// whole file, return, and still have its event arrive.
@Test func postDoesNotWaitForAServerThatIsNotReading() throws {
    let path = tempSocketPath()
    let fd = socket(AF_UNIX, crowSockStream, 0)
    defer { close(fd); unlink(path) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    path.withCString { source in
        withUnsafeMutablePointer(to: &addr.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strlcpy($0, source, 104) }
        }
    }
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    #expect(bound == 0 && listen(fd, 5) == 0)

    let posted = DispatchSemaphore(value: 0)
    Thread {
        try? SocketClient(socketPath: path).post(
            method: "hook-event", params: ["x": .string(String(repeating: "x", count: 150_000))])
        posted.signal()
    }.start()
    try #require(posted.wait(timeout: .now() + 20) == .success)

    let peer = accept(fd, nil, nil)
    defer { close(peer) }
    guard case .line(let data) = SocketLine.read(from: peer, limit: SocketServer.maxMessageSize) else {
        Issue.record("the event didn't arrive whole")
        return
    }
    let request = try JSONDecoder().decode(JSONRPCRequest.self, from: data)
    #expect(request.params?["x"]?.stringValue?.count == 150_000)
}
