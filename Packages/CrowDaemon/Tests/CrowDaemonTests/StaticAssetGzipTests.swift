import CrowCore
import CrowIPC
import CrowPersistence
import CrowTerminal
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing

@testable import CrowDaemon

/// crowd's static files go out gzipped to a client that takes it. The bytes the
/// page ends up with, the security headers, the auth gate and `--web-dir` live
/// editing must be what they were.
@Suite("Static asset gzip")
struct StaticAssetGzipTests {
    private func makeApp(webDir: String? = nil) -> some ApplicationProtocol {
        let router = Router(context: CrowHTTPContext.self)
        StaticAssets.mount(on: router, webDir: webDir)
        return Application(router: router)
    }

    /// Every static file crowd can serve, from the folders it ships.
    private static func allPaths() throws -> [String] {
        let web = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CrowDaemon/Resources/web")
        func files(_ dir: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
                .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true }
                .map(\.lastPathComponent)
                .filter { !$0.hasPrefix(".") }
        }
        // Served under other names, not at a path of its own (remote-off.html), or
        // added by a build (version.json).
        let renamed: Set<String> = [
            "login.html", "brand-gold.svg", "brand-pink.svg", "remote-off.html", "version.json",
        ]
        var paths = try files(web).filter { !renamed.contains($0) }.map { "/\($0)" }
        paths += ["/", "/login", "/brand.svg?color=gold", "/brand.svg?color=pink", "/skins.json"]
        paths += try files(web.appendingPathComponent("skins"))
            .map { "/skins/\(($0 as NSString).deletingPathExtension).css" }
        paths += try files(web.appendingPathComponent("fonts")).map { "/fonts/\($0)" }
        paths += try files(#require(BundledResources.xtermDirectoryURL)).map { "/xterm/\($0)" }
        return paths.sorted()
    }

    private static let compressedTypes = [
        "text/", "application/json", "application/manifest+json", "image/svg+xml",
    ]

    @Test("Every static file is the same bytes after gunzip, with the same headers, and 304s on both tags")
    func everyFileSurvivesGzip() async throws {
        let paths = try Self.allPaths()
        #expect(paths.count > 90)
        try await makeApp().test(.router) { client in
            for path in paths {
                let plain = try await client.execute(uri: path, method: .get) { $0 }
                let gzipped = try await client.execute(
                    uri: path, method: .get, headers: [.acceptEncoding: "gzip, deflate, br, zstd"]) { $0 }
                #expect(plain.status == .ok && gzipped.status == .ok, "\(path)")
                #expect(plain.headers[.contentEncoding] == nil, "\(path)")

                let type = try #require(plain.headers[.contentType])
                let plainBytes = Data(plain.body.readableBytesView)
                let sentBytes = Data(gzipped.body.readableBytesView)
                let plainTag = try #require(plain.headers[.eTag])
                let sentTag = try #require(gzipped.headers[.eTag])

                if Self.compressedTypes.contains(where: { type.hasPrefix($0) }) {
                    #expect(gzipped.headers[.contentEncoding] == "gzip", "\(path)")
                    #expect(Gzip.decompress(sentBytes) == plainBytes, "\(path) changed in transit")
                    #expect(sentBytes.count < plainBytes.count, "\(path)")
                    #expect(sentTag != plainTag, "\(path): two bodies share a strong tag")
                    #expect(plain.headers[.vary] == "Accept-Encoding", "\(path)")
                } else {
                    // PNG, WOFF2, and xterm's LICENSE and VERSION.
                    #expect(gzipped.headers[.contentEncoding] == nil, "\(path)")
                    #expect(sentBytes == plainBytes && sentTag == plainTag, "\(path)")
                    #expect(plain.headers[.vary] == nil, "\(path)")
                }

                // Only the encoding, its tag and the length may differ.
                var a = plain.headers, b = gzipped.headers
                for name in [HTTPField.Name.contentEncoding, .eTag, .contentLength] { a[name] = nil; b[name] = nil }
                #expect(a == b, "\(path)")
                #expect(a[.xContentTypeOptions] == "nosniff", "\(path)")
                #expect(a[.cacheControl] == "no-cache", "\(path)")
                #expect((a[.contentSecurityPolicy] == StaticAssets.contentSecurityPolicy)
                    == (path == "/" || path == "/index.html"), "\(path)")

                for (tag, accept) in [(plainTag, "identity"), (plainTag, "gzip"), (sentTag, "gzip"), ("W/\(sentTag)", "gzip")] {
                    let again = try await client.execute(
                        uri: path, method: .get, headers: [.ifNoneMatch: tag, .acceptEncoding: accept]) { $0 }
                    #expect(again.status == .notModified, "\(path) \(tag) \(accept)")
                    #expect(again.body.readableBytes == 0, "\(path)")
                    #expect(again.headers[.eTag].map { tag.hasSuffix($0) } == true, "\(path): the 304 names the tag held")
                    #expect(again.headers[.contentEncoding] == nil, "\(path)")
                    #expect(again.headers[.vary] == plain.headers[.vary], "\(path)")
                    #expect(again.headers[.contentSecurityPolicy] == plain.headers[.contentSecurityPolicy], "\(path)")
                }
            }
        }
    }

    /// A gzip copy is no use to a client that refuses gzip, so its tag must not
    /// be confirmed to one.
    @Test func aGzipTagIsNotConfirmedToAClientThatRefusesGzip() async throws {
        try await makeApp().test(.router) { client in
            let tag = try await client.execute(
                uri: "/app.js", method: .get, headers: [.acceptEncoding: "gzip"]
            ) { try #require($0.headers[.eTag]) }
            for refusal: HTTPFields in [[.ifNoneMatch: tag], [.ifNoneMatch: tag, .acceptEncoding: "gzip;q=0"]] {
                try await client.execute(uri: "/app.js", method: .get, headers: refusal) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.contentEncoding] == nil)
                    #expect(response.body.readableBytes > 0)
                }
            }
        }
    }

    @Test("Accept-Encoding: what counts as taking gzip", arguments: [
        ("gzip", true), ("GZIP", true), ("x-gzip", true), ("gzip, deflate, br, zstd", true),
        ("br;q=1.0, gzip;q=0.8, *;q=0.1", true), ("*", true), ("*;q=0.5", true),
        ("deflate , gzip ; q=0.001", true), ("gzip;Q=1.000", true), ("gzip, *;q=0", true),
        ("gzip;q=0", false), ("gzip;q=0.000", false), ("*;q=0", false), ("gzip;q=0, *", false),
        ("identity", false), ("br, deflate", false), ("identity;q=0", false), ("", false), (" , ,", false),
        // Malformed: the plain file is always readable.
        ("gzip;q=", false), ("gzip;q=abc", false), ("gzip;q=-1", false), ("gzip;q=2", false), ("gzip;q=nan", false),
        ("gzip;q=inf", false), ("gzip;q=1e0", false), ("gzip;q=0.5.5", false), ("gzip;", false), ("gzip;level=9", false),
        (";q=1", false), ("gzipp", false), ("notgzip", false), ("gzip deflate", false),
    ])
    func acceptEncoding(value: String, accepted: Bool) async throws {
        #expect(StaticAssetGzip.isAccepted(value) == accepted, "\(value)")
        try await makeApp().test(.router) { client in
            try await client.execute(uri: "/app.css", method: .get, headers: [.acceptEncoding: value]) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentEncoding] == (accepted ? "gzip" : nil), "\(value)")
                #expect(response.headers[.vary] == "Accept-Encoding")
            }
        }
    }

    @Test func noAcceptEncodingIsServedPlain() {
        #expect(!StaticAssetGzip.isAccepted(nil))
    }

    @Test("The xterm path guard refuses as before", arguments: [
        "/xterm/..%2F..%2FPackage.swift", "/xterm/%2e%2e", "/xterm/nope.js", "/fonts/..%2Fapp.js",
    ])
    func pathGuard(uri: String) async throws {
        try await makeApp().test(.router) { client in
            try await client.execute(uri: uri, method: .get, headers: [.acceptEncoding: "gzip"]) { response in
                #expect(response.status == .badRequest || response.status == .notFound, "\(uri)")
                #expect(response.headers[.contentEncoding] == nil)
                #expect(response.body.readableBytes == 0)
            }
        }
    }

    @Test("--web-dir: an edit shows on the next refresh, gzipped or not")
    func webDirEditsShowOnRefresh() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("crow-webdir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("app.js")
        let filler = String(repeating: "// some text that compresses\n", count: 50)

        try await makeApp(webDir: dir.path).test(.router) { client in
            var held: String?
            // The same length each time, and back to the first text at the end:
            // only the content may decide.
            for text in ["let v = 1;", "let v = 2;", "let v = 1;"] {
                try Data((filler + text).utf8).write(to: file)
                var headers: HTTPFields = [.acceptEncoding: "gzip"]
                headers[.ifNoneMatch] = held
                held = try await client.execute(uri: "/app.js", method: .get, headers: headers) { response in
                    #expect(response.status == .ok, "\(text)")
                    let body = Gzip.decompress(Data(response.body.readableBytesView))
                    #expect(body == Data((filler + text).utf8))
                    return try #require(response.headers[.eTag])
                }
                try await client.execute(uri: "/app.js", method: .get) { response in
                    #expect(String(buffer: response.body).hasSuffix(text))
                }
            }
        }
    }

    // MARK: - Auth

    private func withGatedApp(
        password: Bool, sessions: SessionStore = SessionStore(), live: Bool = false,
        _ body: @Sendable (any TestClientProtocol) async throws -> Void
    ) async throws {
        let devRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-gzip-auth-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        var config = AppConfig()
        if password { config.webAuth = PasswordHash.make(password: "pw", iterations: 1000) }
        try ConfigStore.saveConfig(config, devRoot: devRoot)

        let router = Router(context: CrowHTTPContext.self)
        router.add(middleware: WebAuthMiddleware<CrowHTTPContext>(
            sessions: sessions, devRoot: devRoot, webDir: nil))
        StaticAssets.mount(on: router)
        try await Application(router: router).test(live ? .live : .router) { try await body($0) }
    }

    /// `.router` requests have no peer address, so they count as remote.
    @Test func gatedFilesStayGated() async throws {
        try await withGatedApp(password: true) { client in
            for path in ["/app.js", "/app.css", "/xterm/xterm.js", "/index.html"] {
                // Holding a copy is no way past the gate, either.
                for headers: HTTPFields in [[.acceptEncoding: "gzip"], [.acceptEncoding: "gzip", .ifNoneMatch: "*"]] {
                    try await client.execute(uri: path, method: .get, headers: headers) { response in
                        #expect(response.status == .unauthorized, "\(path)")
                        #expect(response.body.readableBytes == 0, "\(path)")
                        #expect(response.headers[.eTag] == nil, "\(path)")
                    }
                }
            }
        }
    }

    @Test func theLoginPageAndItsFilesLoadBeforeSignIn() async throws {
        try await withGatedApp(password: true) { client in
            for path in ["/login", "/theme.css", "/theme.js", "/skins.json", "/brand.svg", "/manifest.webmanifest"] {
                try await client.execute(uri: path, method: .get, headers: [.acceptEncoding: "gzip"]) { response in
                    #expect(response.status == .ok, "\(path)")
                    #expect(response.headers[.contentEncoding] == "gzip", "\(path)")
                }
            }
            // A navigation to the app gets the login page, readable.
            try await client.execute(
                uri: "/", method: .get, headers: [.accept: "text/html", .acceptEncoding: "gzip"]
            ) { response in
                #expect(response.status == .ok)
                let html = try #require(Gzip.decompress(Data(response.body.readableBytesView)))
                #expect(String(decoding: html, as: UTF8.self).contains("password"))
            }
        }
    }

    /// A signed-in phone behind an HTTPS proxy, over a real socket.
    @Test func aSignedInRemotePageLoadIsGzippedAndRevalidates() async throws {
        let sessions = SessionStore()
        let headers: HTTPFields = [
            .acceptEncoding: "gzip, deflate, br", .cookie: "crow_session=\(sessions.issue())",
            HTTPField.Name("x-forwarded-for")!: "203.0.113.9", HTTPField.Name("x-forwarded-proto")!: "https",
        ]
        try await withGatedApp(password: true, sessions: sessions, live: true) { client in
            var headers = headers
            let response = try await client.execute(uri: "/xterm/xterm.js", method: .get, headers: headers) { $0 }
            #expect(response.status == .ok)
            #expect(response.headers[.contentLength] == "\(response.body.readableBytes)")
            let dir = try #require(BundledResources.xtermDirectoryURL)
            #expect(Gzip.decompress(Data(response.body.readableBytesView))
                == (try Data(contentsOf: dir.appendingPathComponent("xterm.js"))))
            headers[.ifNoneMatch] = response.headers[.eTag]
            let again = try await client.execute(uri: "/xterm/xterm.js", method: .get, headers: headers) { $0 }
            #expect(again.status == .notModified && again.body.readableBytes == 0)
        }
    }

    /// The 403 page reuses a static file's body under headers of its own, so that
    /// body must never be the compressed one.
    @Test func theRemoteAccessOffPageStaysPlainAndUncached() async throws {
        try await withGatedApp(password: false) { client in
            try await client.execute(
                uri: "/", method: .get, headers: [.accept: "text/html", .acceptEncoding: "gzip"]
            ) { response in
                #expect(response.status == .forbidden)
                #expect(response.headers[.contentEncoding] == nil)
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(response.headers[.eTag] == nil)
                #expect(String(buffer: response.body).contains("</html>"))
            }
        }
    }

    /// Replies that can hold a secret beside caller-chosen text must not be
    /// compressed (BREACH).
    @Test func dynamicRepliesAreNotCompressed() async throws {
        let devRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-gzip-rpc-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(AppConfig(), devRoot: devRoot)
        let router = Router(context: CrowHTTPContext.self)
        StaticAssets.mount(on: router)
        RPCHTTPHandler.mount(
            on: router,
            commandRouter: CommandRouter(handlers: [
                "list-sessions": { _ in ["text": .string(String(repeating: "compressible ", count: 500))] },
            ]),
            boundHost: "127.0.0.1", devRoot: devRoot)
        let request = JSONRPCRequest(id: 1, method: "list-sessions", params: nil)
        let body = ByteBuffer(bytes: try JSONEncoder().encode(request))
        try await Application(router: router).test(.router) { client in
            try await client.execute(
                uri: "/rpc", method: .post,
                headers: [.contentType: "application/json", .acceptEncoding: "gzip"], body: body
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentEncoding] == nil)
                #expect(response.body.readableBytes > 6000)
            }
        }
    }
}

@Suite("Static gzip cache")
struct StaticGzipCacheTests {
    private func text(_ seed: Int, bytes: Int = 4000) -> Data {
        // Random letters: compresses, but not to nothing.
        var rng = SplitMix(state: UInt64(seed))
        return Data((0..<bytes).map { _ in UInt8(97 + rng.next() % 26) })
    }

    private struct SplitMix {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test func aFileIsCompressedOnce() throws {
        let cache = StaticGzipCache()
        let first = try #require(cache.body(for: text(1), hash: "a"))
        #expect(Gzip.decompress(Data(first.readableBytesView)) == text(1))
        // A second call that hands over other bytes under the same hash still
        // gets the first body, so it was not compressed again.
        #expect(cache.body(for: text(2), hash: "a") == first)
        #expect(cache.usage.entries == 1)
    }

    @Test func aFileGzipCannotShrinkGoesOutPlain() {
        let cache = StaticGzipCache()
        for data in [Data(), Data("ab".utf8)] {
            #expect(cache.body(for: data, hash: "\(data.count)") == nil)
            #expect(cache.body(for: data, hash: "\(data.count)") == nil)
        }
        #expect(cache.usage.entries == 2, "and that is remembered")
    }

    /// A long `--web-dir` session makes a new key per edit.
    @Test func staysInsideItsBoundAndKeepsWhatIsUsed() throws {
        let limit = 64 * 1024
        let cache = StaticGzipCache(maxBytes: limit)
        for edit in 0..<500 {
            _ = cache.body(for: text(edit), hash: "edit-\(edit)")
            // In use throughout, so never the least recently used.
            _ = cache.body(for: text(65_535), hash: "steady")
            #expect(cache.usage.bytes <= limit)
        }
        let before = cache.usage
        #expect(before.entries > 1 && before.entries < 500)
        _ = cache.body(for: Data(), hash: "steady")
        #expect(cache.usage == before, "steady was still held")
        // Larger than the whole bound: served, not kept.
        let big = text(9, bytes: 400_000)
        let body = try #require(cache.body(for: big, hash: "big"))
        #expect(Gzip.decompress(Data(body.readableBytesView)) == big)
        #expect(cache.usage == before)
    }

    @Test func concurrentRequestsAgree() async {
        let cache = StaticGzipCache(maxBytes: 40 * 1024)
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<400 {
                group.addTask {
                    let data = text(i % 20)
                    let body = cache.body(for: data, hash: "\(i % 20)")
                    return body.flatMap { Gzip.decompress(Data($0.readableBytesView)) } == data
                }
            }
            for await ok in group { #expect(ok) }
        }
        #expect(cache.usage.bytes <= 40 * 1024)
    }
}
