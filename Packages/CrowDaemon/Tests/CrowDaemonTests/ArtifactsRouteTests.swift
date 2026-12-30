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

    private func makeApp(transcribe: @escaping Artifacts.Transcribe) -> some ApplicationProtocol {
        let router = Router(context: CrowHTTPContext.self)
        Artifacts.mount(on: router, boundHost: "127.0.0.1", transcribe: transcribe)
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
                    #expect(response.status == .badRequest)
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

    /// A non-media name is `400` whether or not the file exists, so the status
    /// can't be used to probe for uploads or an agent's `.env` in the dir
    /// (review Yellow on #1593).
    @Test func nonMediaFilesAreRefusedWhetherOrNotTheyExist() async throws {
        let present = ["x.txt", "page.html", "data.json", "app.js", ".env"]
        let absent = ["missing.txt", "nope.html", "gone.json", "none.js", ".netrc"]
        try await withSessionDir { session, dir in
            for name in present {
                try Data("x".utf8).write(to: dir.appendingPathComponent(name))
            }
            try await makeApp().test(.router) { client in
                for name in present + absent {
                    for method in [HTTPRequest.Method.get, .head] {
                        try await client.execute(uri: "/artifacts/\(session)/\(name)", method: method) { response in
                            #expect(response.status == .badRequest, "\(method) \(name)")
                            #expect(response.body.readableBytes == 0, "\(method) \(name)")
                        }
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

    // MARK: - Image caching (#1772)

    /// An image is cacheable: `private, no-cache` with an `ETag` and a
    /// `Last-Modified`, never `no-store`, so the web UI's strip redraw doesn't
    /// make the browser fetch and decode it again. The content type, `nosniff`
    /// and the SVG `attachment` rule are unchanged.
    @Test func imagesAreCacheableWithValidators() async throws {
        try await withSessionDir { session, dir in
            try Data("png".utf8).write(to: dir.appendingPathComponent("shot.png"))
            try Data("<svg/>".utf8).write(to: dir.appendingPathComponent("d.svg"))
            try await makeApp().test(.router) { client in
                try await client.execute(uri: "/artifacts/\(session)/shot.png", method: .get) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.cacheControl] == "private, no-cache")
                    #expect(!(response.headers[.cacheControl] ?? "").contains("no-store"))
                    let etag = try #require(response.headers[.eTag])
                    #expect(etag.hasPrefix("\"") && etag.hasSuffix("\""))
                    let lastModified = try #require(response.headers[.lastModified])
                    #expect(Artifacts.httpDate(from: lastModified) != nil)
                    #expect(response.headers[.contentType] == "image/png")
                    #expect(response.headers[HTTPField.Name("x-content-type-options")!] == "nosniff")
                    #expect(response.headers[.contentDisposition] == nil)
                }
                try await client.execute(uri: "/artifacts/\(session)/d.svg", method: .get) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.cacheControl] == "private, no-cache")
                    #expect(response.headers[.contentType] == "image/svg+xml")
                    #expect(response.headers[.contentDisposition] == "attachment")
                    #expect(response.headers[HTTPField.Name("x-content-type-options")!] == "nosniff")
                }
            }
        }
    }

    /// A conditional request for an unchanged image is answered `304` with no
    /// body and the same validators; a changed file or a stale tag gets `200`.
    @Test func conditionalImageRequestsGet304() async throws {
        try await withSessionDir { session, dir in
            let file = dir.appendingPathComponent("shot.png")
            try Data("png".utf8).write(to: file)
            try await makeApp().test(.router) { client in
                let uri = "/artifacts/\(session)/shot.png"
                var etag = ""
                var lastModified = ""
                try await client.execute(uri: uri, method: .get) { response in
                    etag = response.headers[.eTag] ?? ""
                    lastModified = response.headers[.lastModified] ?? ""
                }
                #expect(!etag.isEmpty && !lastModified.isEmpty)

                try await client.execute(uri: uri, method: .get, headers: [.ifNoneMatch: etag]) { response in
                    #expect(response.status == .notModified)
                    #expect(response.body.readableBytes == 0)
                    #expect(response.headers[.eTag] == etag)
                    #expect(response.headers[.cacheControl] == "private, no-cache")
                    #expect(response.headers[HTTPField.Name("x-content-type-options")!] == "nosniff")
                }
                // A weak form of the tag, one of a list, and `*` all match.
                for value in ["W/\(etag)", "\"nope\", \(etag)", "*"] {
                    try await client.execute(uri: uri, method: .get, headers: [.ifNoneMatch: value]) { response in
                        #expect(response.status == .notModified, "If-None-Match: \(value)")
                    }
                }
                try await client.execute(uri: uri, method: .get, headers: [.ifNoneMatch: "\"nope\""]) { response in
                    #expect(response.status == .ok)
                    #expect(String(buffer: response.body) == "png")
                }
                try await client.execute(uri: uri, method: .get, headers: [.ifModifiedSince: lastModified]) { response in
                    #expect(response.status == .notModified)
                }
                try await client.execute(
                    uri: uri, method: .get,
                    headers: [.ifModifiedSince: Artifacts.httpDate(Date(timeIntervalSince1970: 0))]
                ) { response in
                    #expect(response.status == .ok)
                }

                // The web UI versions image URLs (`?v=<version>`); the route
                // reads only the path.
                try await client.execute(uri: uri + "?v=3-abc", method: .get) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.eTag] == etag)
                    #expect(String(buffer: response.body) == "png")
                }

                // The file is rewritten: the old tag no longer matches.
                try Data("png, redrawn".utf8).write(to: file)
                try await client.execute(uri: uri, method: .get, headers: [.ifNoneMatch: etag]) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.eTag] != etag)
                    #expect(String(buffer: response.body) == "png, redrawn")
                }
            }
        }
    }

    /// `If-None-Match` wins over `If-Modified-Since` (RFC 9110 §13.1.3): a
    /// stale tag gets the body even when the date would have matched.
    @Test func ifNoneMatchWinsOverIfModifiedSince() {
        let mtime = Date(timeIntervalSince1970: 1_700_000_000.25)
        let etag = Artifacts.entityTag(size: 3, mtime: mtime)
        let date = Artifacts.httpDate(mtime)
        #expect(Artifacts.notModified(etag: etag, mtime: mtime, ifNoneMatch: nil, ifModifiedSince: date))
        #expect(!Artifacts.notModified(etag: etag, mtime: mtime, ifNoneMatch: "\"other\"", ifModifiedSince: date))
        #expect(!Artifacts.notModified(etag: etag, mtime: mtime, ifNoneMatch: nil, ifModifiedSince: "not a date"))
        #expect(!Artifacts.notModified(etag: etag, mtime: mtime, ifNoneMatch: nil, ifModifiedSince: nil))
        #expect(Artifacts.entityTag(size: 4, mtime: mtime) != etag)
        #expect(Artifacts.entityTag(size: 3, mtime: mtime.addingTimeInterval(0.5)) != etag)
    }

    // MARK: - Uploads and transcripts (#2069)

    private static let uploadHeaders: HTTPFields = [
        HTTPField.Name("x-filename")!: "clip.mp4", .contentType: "video/mp4",
    ]

    @Test func anUploadIsStoredWholeAndLeavesNoPartialFile() async throws {
        try await withSessionDir { session, dir in
            try await makeApp().test(.router) { client in
                try await client.execute(
                    uri: "/artifacts/\(session)", method: .post, headers: Self.uploadHeaders,
                    body: ByteBuffer(bytes: Self.clip)
                ) { response in
                    #expect(response.status == .ok)
                }
                // An empty one is refused, as before.
                try await client.execute(
                    uri: "/artifacts/\(session)", method: .post, headers: Self.uploadHeaders, body: ByteBuffer()
                ) { response in
                    #expect(response.status == .badRequest)
                }
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(names.count == 1)
            let name = try #require(names.first)
            #expect(name.hasPrefix("drop-") && name.hasSuffix("-clip.mp4"))
            #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == Self.clip)
        }
    }

    @Test func aVideoHasItsOwnCap() async throws {
        #expect(Artifacts.uploadLimit(ext: "mp4") == Artifacts.maxVideoUploadBytes)
        #expect(Artifacts.uploadLimit(ext: "zip") == Artifacts.maxUploadBytes)
        try await withSessionDir { session, dir in
            let over = ByteBuffer(repeating: 7, count: Artifacts.maxUploadBytes + 1)
            try await makeApp().test(.router) { client in
                for (name, status) in [("a.mp4", HTTPResponse.Status.ok), ("a.zip", .init(code: 413))] {
                    try await client.execute(
                        uri: "/artifacts/\(session)", method: .post,
                        headers: [HTTPField.Name("x-filename")!: name], body: over
                    ) { response in
                        #expect(response.status == status, "\(name)")
                    }
                }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
        }
    }

    /// A body that goes over the cap, or breaks off, leaves nothing; and one
    /// larger than any buffer is written as it comes.
    @Test func storeStreamsAndCleansUp() async throws {
        struct Broken: Error {}
        try await withSessionDir { _, dir in
            func body(chunks: Int, failing: Bool = false) -> AsyncThrowingStream<ByteBuffer, any Error> {
                var left = chunks
                return AsyncThrowingStream {
                    guard left > 0 else { if failing { throw Broken() } else { return nil } }
                    left -= 1
                    return ByteBuffer(repeating: 1, count: 1024)
                }
            }
            await #expect(throws: Artifacts.UploadProblem.tooLarge) {
                try await Artifacts.store(body(chunks: 5), as: "a.mp4", in: dir, limit: 4096)
            }
            await #expect(throws: Broken.self) {
                try await Artifacts.store(body(chunks: 2, failing: true), as: "a.mp4", in: dir, limit: 4096)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
            try await Artifacts.store(body(chunks: 4), as: "a.mp4", in: dir, limit: 4096)
            #expect(try Data(contentsOf: dir.appendingPathComponent("a.mp4")).count == 4096)
        }
    }

    private struct TranscriptAnswer: Decodable { var name: String?; var reason: String? }

    @Test func aTranscriptIsWrittenBesideItsVideo() async throws {
        try await withSessionDir { session, dir in
            try Self.clip.write(to: dir.appendingPathComponent("clip.mp4"))
            let app = makeApp { video, locale in
                #expect(video.lastPathComponent == "clip.mp4")
                #expect(locale.identifier.hasPrefix("nl"))
                return [SpeechSegment(start: 0, end: 2, text: "Kijk"), SpeechSegment(start: 61, end: 62, text: "stuk")]
            }
            try await app.test(.router) { client in
                try await client.execute(
                    uri: "/artifacts/\(session)/clip.mp4/transcript?lang=nl-NL", method: .post
                ) { response in
                    #expect(response.status == .ok)
                    let answer = try JSONDecoder().decode(TranscriptAnswer.self, from: Data(buffer: response.body))
                    #expect(answer.name == "clip.mp4.transcript.txt")
                }
            }
            let text = try String(contentsOf: dir.appendingPathComponent("clip.mp4.transcript.txt"), encoding: .utf8)
            #expect(text == "[0:00] Kijk\n[1:01] stuk")
        }
    }

    /// None is an answer with a reason; a name that isn't a video here is refused.
    @Test func noTranscriptSaysWhy() async throws {
        try await withSessionDir { session, dir in
            for name in ["silent.mp4", "bad.mp4", "shot.png"] {
                try Self.clip.write(to: dir.appendingPathComponent(name))
            }
            let app = makeApp { video, _ in
                if video.lastPathComponent == "bad.mp4" { throw RecordingUnreadable("It is damaged.") }
                return []
            }
            try await app.test(.router) { client in
                for (name, reason) in [("silent.mp4", "Nothing was said in it."), ("bad.mp4", "It is damaged.")] {
                    try await client.execute(uri: "/artifacts/\(session)/\(name)/transcript", method: .post) { response in
                        let answer = try JSONDecoder().decode(TranscriptAnswer.self, from: Data(buffer: response.body))
                        #expect(answer.name == nil && answer.reason == reason, "\(name)")
                    }
                }
                for (path, status) in [
                    ("\(session)/shot.png", HTTPResponse.Status.badRequest), ("\(session)/gone.mp4", .notFound),
                    ("nope/silent.mp4", .badRequest),
                ] {
                    try await client.execute(uri: "/artifacts/\(path)/transcript", method: .post) { response in
                        #expect(response.status == status, "\(path)")
                    }
                }
                try await client.execute(
                    uri: "/artifacts/\(session)/silent.mp4/transcript", method: .post,
                    headers: [.origin: "https://evil.example"]
                ) { response in
                    #expect(response.status == .forbidden)
                }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 3)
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
        let body = Artifacts.streamedFile(url, offset: 0, length: size)
        #expect(body.contentLength == size)
        try await body.write(CountingWriter(stats: stats))

        // The assertions that pin streaming: every byte, in bounded chunks.
        #expect(stats.total == size)
        #expect(stats.maxChunk <= Artifacts.streamChunkBytes)
        #expect(stats.writes == size / Artifacts.streamChunkBytes)
        print("[#1592] streamed \(stats.total) bytes in \(stats.writes) writes, largest \(stats.maxChunk); "
            + "heap in use grew at most \(stats.maxHeapGrowth / 1024) KiB mid-stream")
        #if canImport(Darwin)
        // Chunks must also be *freed* as they go. Without the per-read
        // autorelease pool every chunk stayed alive until the stream ended, so
        // heap in use climbed past 50 MB by the last write. This samples bytes
        // currently allocated (not the ru_maxrss high-water mark, which an
        // earlier test can already have raised past any leak) at each write.
        // The figure covers the whole process, so suites allocating in parallel
        // can push one stream past the bound. A leak shows in every stream.
        let bound = 32 * 1024 * 1024
        var growth = stats.maxHeapGrowth
        for _ in 0..<2 where growth >= bound {
            let again = WriteStats()
            try await Artifacts.streamedFile(url, offset: 0, length: size).write(CountingWriter(stats: again))
            growth = min(growth, again.maxHeapGrowth)
        }
        #expect(growth < bound)
        #endif

        // A range streams just its slice.
        let slice = WriteStats()
        try await Artifacts.streamedFile(url, offset: size - 300_000, length: 300_000)
            .write(CountingWriter(stats: slice))
        #expect(slice.total == 300_000)
        #expect(slice.writes == 2)
    }
}

private final class WriteStats: @unchecked Sendable {
    var total = 0
    var maxChunk = 0
    var writes = 0
    /// Largest rise in heap bytes currently in use, from the first write to
    /// any later one (Darwin; 0 elsewhere).
    var maxHeapGrowth = 0
    var heapBaseline: Int?
}

/// Bytes currently allocated across every malloc zone — a live figure that
/// falls when memory is freed, unlike `ru_maxrss`.
private func heapBytesInUse() -> Int? {
    #if canImport(Darwin)
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    return Int(stats.size_in_use)
    #else
    return nil
    #endif
}

private struct CountingWriter: ResponseBodyWriter {
    let stats: WriteStats
    mutating func write(_ buffer: ByteBuffer) async throws {
        stats.total += buffer.readableBytes
        stats.maxChunk = max(stats.maxChunk, buffer.readableBytes)
        stats.writes += 1
        if let now = heapBytesInUse() {
            let base = stats.heapBaseline ?? now
            stats.heapBaseline = base
            stats.maxHeapGrowth = max(stats.maxHeapGrowth, now - base)
        }
    }
    consuming func finish(_ trailingHeaders: HTTPFields?) async throws {}
}
