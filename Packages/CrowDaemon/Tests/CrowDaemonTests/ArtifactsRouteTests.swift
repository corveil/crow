import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing
@testable import CrowDaemon

/// `GET`/`HEAD /artifacts/:session/:file` end to end through the router (#1592):
/// videos stream with byte ranges, images keep their pre-#1592 path, and the
/// traversal / symlink / extension guards still hold for every kind.
@Suite("Artifacts serve route")
struct ArtifactsRouteTests {
    private func makeApp() -> some ApplicationProtocol {
        let router = Router(context: CrowHTTPContext.self)
        Artifacts.mount(on: router, boundHost: "127.0.0.1")
        return Application(router: router)
    }

    /// A fresh session dir, removed when `body` returns.
    private func withSessionDir(_ body: (String, URL) async throws -> Void) async throws {
        let session = UUID().uuidString
        let dir = try #require(Artifacts.dir(sessionID: session))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await body(session, dir)
    }

    /// 4096 bytes whose value is the offset mod 256, so a slice is checkable.
    private static let clip = Data((0..<4096).map { UInt8($0 % 256) })

    // MARK: - Video

    @Test func videoFullResponseAdvertisesRanges() async throws {
        try await withSessionDir { session, dir in
            try Self.clip.write(to: dir.appendingPathComponent("clip.mp4"))
            try await makeApp().test(.router) { client in
                try await client.execute(uri: "/artifacts/\(session)/clip.mp4", method: .get) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.contentType] == "video/mp4")
                    #expect(response.headers[.acceptRanges] == "bytes")
                    #expect(response.headers[.contentLength] == "4096")
                    #expect(response.headers[.contentDisposition] == "inline")
                    #expect(response.headers[.cacheControl] == "no-store")
                    #expect(response.headers[HTTPField.Name("x-content-type-options")!] == "nosniff")
                    #expect(Data(buffer: response.body) == Self.clip)
                }
            }
        }
    }

    @Test func videoContentTypes() async throws {
        try await withSessionDir { session, dir in
            try Self.clip.write(to: dir.appendingPathComponent("a.webm"))
            try Self.clip.write(to: dir.appendingPathComponent("b.mov"))
            try await makeApp().test(.router) { client in
                try await client.execute(uri: "/artifacts/\(session)/a.webm", method: .get) { response in
                    #expect(response.headers[.contentType] == "video/webm")
                }
                try await client.execute(uri: "/artifacts/\(session)/b.mov", method: .get) { response in
                    #expect(response.headers[.contentType] == "video/quicktime")
                }
            }
        }
    }

    @Test func videoRangeReturnsPartialContent() async throws {
        try await withSessionDir { session, dir in
            try Self.clip.write(to: dir.appendingPathComponent("clip.mp4"))
            try await makeApp().test(.router) { client in
                try await client.execute(
                    uri: "/artifacts/\(session)/clip.mp4", method: .get,
                    headers: [.range: "bytes=0-1023"]
                ) { response in
                    #expect(response.status == .partialContent)
                    #expect(response.headers[.contentRange] == "bytes 0-1023/4096")
                    #expect(response.headers[.contentLength] == "1024")
                    #expect(response.headers[.contentType] == "video/mp4")
                    #expect(Data(buffer: response.body) == Self.clip.subdata(in: 0..<1024))
                }
                // A mid-file range comes from the right offset.
                try await client.execute(
                    uri: "/artifacts/\(session)/clip.mp4", method: .get,
                    headers: [.range: "bytes=1000-1009"]
                ) { response in
                    #expect(response.status == .partialContent)
                    #expect(response.headers[.contentRange] == "bytes 1000-1009/4096")
                    #expect(Data(buffer: response.body) == Self.clip.subdata(in: 1000..<1010))
                }
                // Suffix range: the last 96 bytes.
                try await client.execute(
                    uri: "/artifacts/\(session)/clip.mp4", method: .get,
                    headers: [.range: "bytes=-96"]
                ) { response in
                    #expect(response.status == .partialContent)
                    #expect(response.headers[.contentRange] == "bytes 4000-4095/4096")
                    #expect(Data(buffer: response.body) == Self.clip.subdata(in: 4000..<4096))
                }
            }
        }
    }

    @Test func videoOutOfRangeIs416() async throws {
        try await withSessionDir { session, dir in
            try Self.clip.write(to: dir.appendingPathComponent("clip.mp4"))
            try await makeApp().test(.router) { client in
                try await client.execute(
                    uri: "/artifacts/\(session)/clip.mp4", method: .get,
                    headers: [.range: "bytes=5000-6000"]
                ) { response in
                    #expect(response.status == .rangeNotSatisfiable)
                    #expect(response.headers[.contentRange] == "bytes */4096")
                    #expect(response.body.readableBytes == 0)
                }
            }
        }
    }

    @Test func videoMultiRangeGetsTheFullBody() async throws {
        try await withSessionDir { session, dir in
            try Self.clip.write(to: dir.appendingPathComponent("clip.mp4"))
            try await makeApp().test(.router) { client in
                try await client.execute(
                    uri: "/artifacts/\(session)/clip.mp4", method: .get,
                    headers: [.range: "bytes=0-9,20-29"]
                ) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.contentRange] == nil)
                    #expect(response.body.readableBytes == 4096)
                }
            }
        }
    }

    @Test func headReturnsHeadersWithoutBody() async throws {
        try await withSessionDir { session, dir in
            try Self.clip.write(to: dir.appendingPathComponent("clip.mp4"))
            try await makeApp().test(.router) { client in
                try await client.execute(uri: "/artifacts/\(session)/clip.mp4", method: .head) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.contentType] == "video/mp4")
                    #expect(response.headers[.acceptRanges] == "bytes")
                    #expect(response.headers[.contentLength] == "4096")
                    #expect(response.body.readableBytes == 0)
                }
                try await client.execute(uri: "/artifacts/\(session)/notes.txt", method: .head) { response in
                    #expect(response.status == .notFound || response.status == .badRequest)
                }
            }
        }
    }

    @Test func symlinkedVideoOutsideTheDirIsNotServed() async throws {
        try await withSessionDir { session, dir in
            let outside = FileManager.default.temporaryDirectory
                .appendingPathComponent("crow-artifact-secret-\(UUID().uuidString).json")
            try Data("SECRET".utf8).write(to: outside)
            defer { try? FileManager.default.removeItem(at: outside) }
            try FileManager.default.createSymbolicLink(
                at: dir.appendingPathComponent("clip.mp4"), withDestinationURL: outside)
            try await makeApp().test(.router) { client in
                try await client.execute(uri: "/artifacts/\(session)/clip.mp4", method: .get) { response in
                    #expect(response.status == .notFound)
                    #expect(!String(buffer: response.body).contains("SECRET"))
                }
                try await client.execute(
                    uri: "/artifacts/\(session)/clip.mp4", method: .get,
                    headers: [.range: "bytes=0-5"]
                ) { response in
                    #expect(response.status == .notFound)
                }
            }
        }
    }

    // MARK: - Refusals and images (unchanged behaviour)

    @Test func nonMediaFilesAreRefused() async throws {
        try await withSessionDir { session, dir in
            for name in ["x.txt", "page.html", "data.json", "app.js"] {
                try Data("x".utf8).write(to: dir.appendingPathComponent(name))
            }
            try await makeApp().test(.router) { client in
                for name in ["x.txt", "page.html", "data.json", "app.js"] {
                    try await client.execute(uri: "/artifacts/\(session)/\(name)", method: .get) { response in
                        #expect(response.status == .badRequest, "\(name)")
                    }
                }
            }
        }
    }

    @Test func traversalAndBadSessionAreRefused() async throws {
        try await withSessionDir { session, _ in
            try await makeApp().test(.router) { client in
                try await client.execute(uri: "/artifacts/\(session)/..%2Fclip.mp4", method: .get) { response in
                    #expect(response.status == .badRequest || response.status == .notFound)
                }
                try await client.execute(uri: "/artifacts/not-a-uuid/clip.mp4", method: .get) { response in
                    #expect(response.status == .badRequest)
                }
                try await client.execute(uri: "/artifacts/\(session)/missing.mp4", method: .get) { response in
                    #expect(response.status == .notFound)
                }
            }
        }
    }

    @Test func imagesKeepTheirPath() async throws {
        try await withSessionDir { session, dir in
            try Data("png".utf8).write(to: dir.appendingPathComponent("shot.png"))
            try Data("<svg/>".utf8).write(to: dir.appendingPathComponent("d.svg"))
            try await makeApp().test(.router) { client in
                // A Range on an image is ignored: images keep the whole-body path.
                try await client.execute(
                    uri: "/artifacts/\(session)/shot.png", method: .get,
                    headers: [.range: "bytes=0-0"]
                ) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.contentType] == "image/png")
                    #expect(response.headers[.contentDisposition] == nil)
                    #expect(response.headers[.acceptRanges] == nil)
                    #expect(String(buffer: response.body) == "png")
                }
                try await client.execute(uri: "/artifacts/\(session)/d.svg", method: .get) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.contentDisposition] == "attachment")
                }
            }
        }
    }

    // MARK: - Streaming (#1592)

    /// A 50 MB (sparse) video is written to the response in bounded chunks: no
    /// write is larger than `streamChunkBytes`, so the daemon never holds the
    /// file, only one chunk of it.
    @Test func fiftyMegabyteVideoStreamsInBoundedChunks() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-artifact-stream-\(UUID().uuidString).mp4")
        let size = 50 * 1024 * 1024
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size)) // sparse: no 50 MB write
        try handle.close()

        let stats = WriteStats()
        let rssBefore = Self.maxResidentBytes()
        let body = Artifacts.streamedFile(url, offset: 0, length: size)
        #expect(body.contentLength == size)
        try await body.write(CountingWriter(stats: stats))
        let rssAfter = Self.maxResidentBytes()

        #expect(stats.total == size)
        #expect(stats.maxChunk <= Artifacts.streamChunkBytes)
        #expect(stats.writes == size / Artifacts.streamChunkBytes)
        print("[#1592] streamed \(stats.total) bytes in \(stats.writes) writes, largest \(stats.maxChunk); "
            + "peak RSS grew \((rssAfter - rssBefore) / 1024) KiB")
        // Chunks must be freed as they go. Without the per-read autorelease
        // pool, Darwin kept every chunk alive and peak RSS grew ~52 MB here;
        // with it, ~1 MB. The bound leaves room for other suites running in
        // parallel.
        #expect(rssAfter - rssBefore < 32 * 1024 * 1024)

        // A range streams just its slice.
        let slice = WriteStats()
        try await Artifacts.streamedFile(url, offset: size - 300_000, length: 300_000)
            .write(CountingWriter(stats: slice))
        #expect(slice.total == 300_000)
        #expect(slice.writes == 2)
    }

    private static func maxResidentBytes() -> Int {
        var usage = rusage()
        #if os(Linux)
        // Glibc imports RUSAGE_SELF as an enum; getrusage takes its Int32.
        getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
        return Int(usage.ru_maxrss) * 1024 // KiB on Linux
        #else
        getrusage(RUSAGE_SELF, &usage)
        return Int(usage.ru_maxrss)        // bytes on macOS
        #endif
    }
}

private final class WriteStats: @unchecked Sendable {
    var total = 0
    var maxChunk = 0
    var writes = 0
}

private struct CountingWriter: ResponseBodyWriter {
    let stats: WriteStats
    mutating func write(_ buffer: ByteBuffer) async throws {
        stats.total += buffer.readableBytes
        stats.maxChunk = max(stats.maxChunk, buffer.readableBytes)
        stats.writes += 1
    }
    consuming func finish(_ trailingHeaders: HTTPFields?) async throws {}
}
