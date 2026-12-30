import Foundation
import CrowCore
import CrowEngine
import HTTPTypes
import Hummingbird
import NIOCore

/// Serves per-session generated images and videos ("artifacts") from an
/// ephemeral scratch dir outside any git worktree —
/// `$TMPDIR/crow/artifacts/<sessionID>/` — so a client can view a
/// diagram/screenshot (CROW-593) or play a rendered video (#1592) an agent
/// dropped there, and hosts the write side of a drag-and-drop into the composer
/// (#644 images, #652 any file).
///
/// Read-only *serve* side and hard-sandboxed: the session segment must be a real
/// UUID and the served file must be a bare media name (no separators, no `..`,
/// image or video extension only). The *upload* side accepts any file type
/// (#652) but stores it under a sanitized, traversal-proof name and never serves
/// a non-media file back over HTTP. Combined with the daemon's loopback-only
/// bind, nothing outside this scratch tree is reachable.
enum Artifacts {
    /// What a served artifact is, by extension. Drives the serve route's headers
    /// and the `kind` each `list-artifacts` entry carries (#1592).
    enum Kind: String {
        case image
        case video
    }

    /// Extensions the *serve* route (`GET`) and the Artifacts *panel* recognize
    /// as images. The upload route accepts far more than this (#652); these are
    /// only the types rendered back to the client.
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "svg"]

    /// Video types the serve route streams (with byte ranges) and the panel
    /// plays (#1592). Served inline: a `video/*` body can't run script, so it
    /// doesn't need the forced download SVG gets.
    static let videoExtensions: Set<String> = ["mp4", "webm", "mov"]

    /// Raster image types served *inline*. Anything else the serve route hands
    /// back with `Content-Disposition: attachment` (SVG is script-bearing; the
    /// rest are generic downloads), so a served file can never render as a
    /// top-level document in the daemon origin.
    static let inlineImageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    /// Video bodies go out in chunks of this size, so serving a film never
    /// holds more than one chunk of it in daemon memory (#1592).
    static let streamChunkBytes = 256 * 1024

    /// The kind of a served artifact from its name's extension, or nil when the
    /// serve route must refuse it.
    static func kind(forName name: String) -> Kind? {
        let ext = (name as NSString).pathExtension.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }

    /// Cap for a single dropped file (10 MB). Screenshots blow past the 1 MB
    /// WebSocket frame limit, which is why uploads take this dedicated HTTP route
    /// rather than the `/rpc` or `/terminal` sockets.
    static let maxUploadBytes = 10 * 1024 * 1024

    /// Cap for a video (500 MB, #2069): ten minutes of a recorded screen is
    /// about 190 MB at the bitrate New asks for. It is written to disk as it
    /// arrives, so its size isn't crowd's memory.
    static let maxVideoUploadBytes = 500 * 1024 * 1024

    /// The cap for a file stored with this extension.
    static func uploadLimit(ext: String) -> Int {
        videoExtensions.contains(ext) ? maxVideoUploadBytes : maxUploadBytes
    }

    /// A session's dir, or nil if `sessionID` isn't a valid UUID (traversal guard).
    /// Shares `CrowCore.ArtifactPaths` with the terminal-env injection so the
    /// serve path and the write path can't drift.
    static func dir(sessionID: String) -> URL? {
        guard let uuid = UUID(uuidString: sessionID) else { return nil }
        return ArtifactPaths.dir(sessionID: uuid)
    }

    /// Whether a file is the runner's copy of an image the agent opened,
    /// `viewed-<32 hex>.<ext>` (`viewedImageSaver` in
    /// agent-runtime/image-files.mjs). The SDK view shows it under the call
    /// that opened it; the serve route treats it as any other image.
    static func isViewedImage(_ name: String) -> Bool {
        let stem = (name as NSString).deletingPathExtension
        guard stem.hasPrefix("viewed-") else { return false }
        let digest = stem.dropFirst("viewed-".count)
        return digest.count == 32 && digest.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// Image and video files in a session's dir, newest first, without the
    /// images the agent only opened (``isViewedImage(_:)``): the list is what
    /// it chose to show.
    static func list(sessionID: String) -> [(name: String, size: Int, mtime: Date, kind: Kind)] {
        guard let dir = dir(sessionID: sessionID) else { return [] }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { url -> (String, Int, Date, Kind)? in
            let name = url.lastPathComponent
            guard let kind = kind(forName: name), !isViewedImage(name) else { return nil }
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url.lastPathComponent, v?.fileSize ?? 0,
                    v?.contentModificationDate ?? Date(timeIntervalSince1970: 0), kind)
        }.sorted { $0.2 > $1.2 }
    }

    /// Mount `GET`/`HEAD /artifacts/:session/:file` (view) and
    /// `POST /artifacts/:session` (drop a file into the composer, #644) and
    /// `POST /artifacts/:session/:file/transcript` (#2069). All sit
    /// behind `WebAuthMiddleware`; the write side additionally requires a
    /// same-origin request (anti-CSRF).
    static func mount(
        on router: Router<CrowHTTPContext>, boundHost: String,
        transcribe: @escaping Transcribe = { try await SpeechToText.transcribe(file: $0, locale: $1) }
    ) {
        router.get("/artifacts/:session/:file") { request, context -> Response in
            serve(request: request, context: context)
        }
        // HEAD answers with GET's status and headers and no body (#1592), so a
        // player or `curl -I` can learn a video's size and range support
        // without pulling the file.
        router.head("/artifacts/:session/:file") { request, context -> Response in
            serve(request: request, context: context).createHeadResponse()
        }

        // Write side of the same scratch dir: a dropped image is stored here so
        // the agent (running on the host) can read it at an absolute path, and it
        // shows up in the client's Artifacts panel too (#644). The middleware
        // already requires a valid session; the Origin check blocks a cross-site
        // page from driving an upload+inject via the ambient cookie.
        router.post("/artifacts/:session") { request, context -> Response in
            guard WebSocketOriginGuard.isAllowedOrigin(
                request.headers[.origin],
                boundHost: boundHost,
                forwardedHost: request.headers[HTTPField.Name("x-forwarded-host")!],
                peerIsLoopback: WebAuthGuard.isLoopbackPeer(context.remoteAddress)) else {
                return Response(status: .forbidden)
            }
            guard let session = context.parameters.get("session"),
                  let dir = dir(sessionID: session) else {
                return Response(status: .badRequest)
            }
            let filename = request.headers[HTTPField.Name("x-filename")!]
                .flatMap { $0.removingPercentEncoding ?? $0 }
            // Any file type is accepted (#652); the extension names the stored
            // file and picks its cap.
            let ext = uploadExtension(contentType: request.headers[.contentType], filename: filename)
            let name = sanitizedUploadName(filename: filename, ext: ext)
            guard isSafeUploadName(name) else { return Response(status: .badRequest) }
            let limit = uploadLimit(ext: ext)
            // A declared length over the cap is refused before a byte is read.
            if let declared = request.headers[.contentLength].flatMap({ Int($0) }), declared > limit {
                return Response(status: .init(code: 413)) // Content Too Large
            }
            do {
                try await store(request.body, as: name, in: dir, limit: limit)
            } catch UploadProblem.tooLarge {
                return Response(status: .init(code: 413))
            } catch UploadProblem.empty {
                return Response(status: .badRequest)
            } catch {
                return Response(status: .internalServerError)
            }
            let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            return json([
                "name": name,
                "path": dir.appendingPathComponent(name).path,
                "url": "/artifacts/\(session)/\(encoded)",
            ])
        }

        // What is said in an uploaded video, with the times (#2069). The page
        // can't make it, and an agent can't watch a video.
        router.post("/artifacts/:session/:file/transcript") { request, context -> Response in
            guard WebSocketOriginGuard.isAllowedOrigin(
                request.headers[.origin],
                boundHost: boundHost,
                forwardedHost: request.headers[HTTPField.Name("x-forwarded-host")!],
                peerIsLoopback: WebAuthGuard.isLoopbackPeer(context.remoteAddress)) else {
                return Response(status: .forbidden)
            }
            guard let session = context.parameters.get("session"),
                  let dir = dir(sessionID: session),
                  let file = context.parameters.get("file"),
                  isSafeMediaName(file), kind(forName: file) == .video else {
                return Response(status: .badRequest)
            }
            guard let video = resolvedPathInside(dir: dir, file: dir.appendingPathComponent(file)) else {
                return Response(status: .notFound)
            }
            let language = request.uri.queryParameters["lang"].map(String.init) ?? "en-US"
            return await transcript(of: video, named: file, in: dir, language: language, transcribe: transcribe)
        }
    }

    // MARK: - Upload (POST)

    enum UploadProblem: Error, Equatable {
        case tooLarge
        case empty
    }

    /// Writes an upload to disk as it arrives. It has a hidden name, which no
    /// list or route shows, until the whole of it is there; a refused or
    /// broken-off upload leaves nothing behind.
    static func store<Body: AsyncSequence>(
        _ body: Body, as name: String, in dir: URL, limit: Int
    ) async throws where Body.Element == ByteBuffer {
        let files = FileManager.default
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let partial = dir.appendingPathComponent(".upload-\(UUID().uuidString)")
        guard files.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            var size = 0
            for try await chunk in body {
                size += chunk.readableBytes
                guard size <= limit else { throw UploadProblem.tooLarge }
                try writeChunk(chunk, to: handle)
            }
            guard size > 0 else { throw UploadProblem.empty }
            try files.moveItem(at: partial, to: dir.appendingPathComponent(name))
        } catch {
            try? files.removeItem(at: partial)
            throw error
        }
    }

    /// In its own pool, for the reason ``readChunk(_:count:)`` has one.
    private static func writeChunk(_ chunk: ByteBuffer, to handle: FileHandle) throws {
        #if canImport(ObjectiveC)
        try autoreleasepool { try handle.write(contentsOf: Data(chunk.readableBytesView)) }
        #else
        try handle.write(contentsOf: Data(chunk.readableBytesView))
        #endif
    }

    // MARK: - Transcript

    /// What turns a video's speech into text, and the language it is in.
    typealias Transcribe = @Sendable (_ video: URL, _ locale: Locale) async throws -> [SpeechSegment]

    /// Writes the transcript beside the video and answers
    /// `{"name": "<file>", "lines": 3}`, or `{"name": null, "reason": "…"}`
    /// when there is none: a video is worth attaching without one, so that is
    /// an answer, not a failed request.
    static func transcript(
        of video: URL, named file: String, in dir: URL, language: String, transcribe: Transcribe
    ) async -> Response {
        func none(_ reason: String) -> Response { json(["name": NSNull(), "reason": reason]) }
        do {
            let segments = try await transcribe(video, Locale(identifier: language))
            let text = StartTranscript.text(segments.map { ($0.start, $0.text) })
            guard !text.isEmpty else { return none("Nothing was said in it.") }
            let name = StartTranscript.fileName(forVideo: file)
            try Data(text.utf8).write(to: dir.appendingPathComponent(name), options: .atomic)
            return json(["name": name, "lines": segments.count])
        } catch {
            CrowLog.info("[artifacts] no transcript of \(file): \(error.localizedDescription)")
            return none(error.localizedDescription)
        }
    }

    // MARK: - Serve (GET / HEAD)

    /// The one serve path for images and videos, with the same guards for every
    /// kind: a real-UUID session and a bare media name (no separator, no `..`,
    /// image or video extension), both refused with `400` before the disk is
    /// touched, so the status never says whether a non-media file (an upload,
    /// a `.env`) exists in the dir. Then a symlink-resolved path that must stay
    /// inside the session dir. Only then is the file read, the extension picking
    /// how (#1592).
    static func serve(request: Request, context: CrowHTTPContext) -> Response {
        guard let session = context.parameters.get("session"),
              let dir = dir(sessionID: session),
              let file = context.parameters.get("file"),
              isSafeMediaName(file),
              let kind = kind(forName: file) else {
            return Response(status: .badRequest)
        }
        // Resolve symlinks and require the final path stay inside `dir` —
        // otherwise a planted `shot.png` (or `clip.mp4`) → `~/.claude/config.json`
        // symlink would leak secrets that strippedForTransport keeps off every
        // other transport (review Yellow / CROW-593).
        let candidate = dir.appendingPathComponent(file)
        guard let resolved = resolvedPathInside(dir: dir, file: candidate) else {
            return Response(status: .notFound)
        }
        switch kind {
        case .image:
            return serveImage(
                resolved, name: file,
                ifNoneMatch: request.headers[.ifNoneMatch],
                ifModifiedSince: request.headers[.ifModifiedSince])
        case .video: return serveVideo(resolved, name: file, rangeHeader: request.headers[.range])
        }
    }

    /// `Cache-Control` for a served image (#1772). `private`: a per-user
    /// scratch file no shared cache may keep. `no-cache`: the browser may keep
    /// it but must ask again before each use, answered by a cheap `304` while
    /// the file is unchanged. Under `no-store` WebKit fetched and decoded every
    /// thumbnail again each time the web UI's Artifacts strip redrew, and
    /// showed the tile blank meanwhile — the iPad flicker.
    static let imageCacheControl = "private, no-cache"

    /// A token for a file at this size and modification time, to the
    /// millisecond: a new write changes one or the other. `list-artifacts`
    /// ships it as each file's `version`, which the web UI keys its tiles on
    /// and appends to an image's URL, so a rewrite of the same name and size
    /// within one second (`mtime` there is whole seconds) still reads as new
    /// (#1772). The image `ETag` is this token, quoted.
    static func version(size: Int, mtime: Date) -> String {
        let millis = Int64((mtime.timeIntervalSince1970 * 1000).rounded())
        return "\(String(size, radix: 16))-\(String(millis, radix: 16))"
    }

    /// A validator for a file at this size and modification time. Strong,
    /// quoted, opaque to the client.
    static func entityTag(size: Int, mtime: Date) -> String {
        "\"\(version(size: size, mtime: mtime))\""
    }

    /// Whether a conditional `GET` may be answered `304 Not Modified`
    /// (RFC 9110 §13.1). `If-None-Match` wins when present (`*` or any listed
    /// tag, compared weakly as §13.1.2 asks); only without it does
    /// `If-Modified-Since` count, at one-second resolution since that's all an
    /// HTTP date carries.
    static func notModified(etag: String, mtime: Date, ifNoneMatch: String?, ifModifiedSince: String?) -> Bool {
        if let ifNoneMatch {
            let wanted = opaqueTag(etag)
            return ifNoneMatch.split(separator: ",").contains { raw in
                let tag = raw.trimmingCharacters(in: .whitespaces)
                return tag == "*" || opaqueTag(tag) == wanted
            }
        }
        if let ifModifiedSince, let since = httpDate(from: ifModifiedSince) {
            return mtime.timeIntervalSince1970.rounded(.down) <= since.timeIntervalSince1970
        }
        return false
    }

    /// A tag without its weak `W/` prefix, for the weak comparison.
    private static func opaqueTag(_ tag: String) -> String {
        tag.hasPrefix("W/") ? String(tag.dropFirst(2)) : tag
    }

    /// IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`), the form `Last-Modified`
    /// is sent in and the only one read back.
    private static func httpDateFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }

    static func httpDate(_ date: Date) -> String {
        httpDateFormatter().string(from: date)
    }

    static func httpDate(from string: String) -> Date? {
        httpDateFormatter().date(from: string.trimmingCharacters(in: .whitespaces))
    }

    /// Images: read whole and sent as one body, as before #1592 (they're small,
    /// and the panel never seeks them). Cacheable with an `ETag` and
    /// `Last-Modified`, so a browser that already holds the file gets a
    /// bodiless `304` (#1772).
    private static func serveImage(
        _ resolved: URL, name file: String, ifNoneMatch: String?, ifModifiedSince: String?
    ) -> Response {
        // FileManager, not URL.resourceValues: the latter caches per URL
        // instance and can report a stale size or date.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              let mtime = attrs[.modificationDate] as? Date else {
            return Response(status: .notFound)
        }
        let etag = entityTag(size: size, mtime: mtime)
        var headers: HTTPFields = [
            .contentType: contentType(for: file),
            .cacheControl: imageCacheControl,
            .eTag: etag,
            .lastModified: httpDate(mtime),
            // Never let the browser MIME-sniff a served artifact into a
            // script/HTML context (defense in depth alongside the disposition
            // below).
            HTTPField.Name("x-content-type-options")!: "nosniff",
        ]
        // Only raster images render inline (the Artifacts panel). Everything
        // else — SVG (can carry inline <script>) and any non-raster that
        // reached the serve gate — is forced to download so it can never run
        // as a top-level document in the daemon origin (review / CROW-593).
        if !inlineImageExtensions.contains((file as NSString).pathExtension.lowercased()) {
            headers[.contentDisposition] = "attachment"
        }
        if notModified(etag: etag, mtime: mtime, ifNoneMatch: ifNoneMatch, ifModifiedSince: ifModifiedSince) {
            return Response(status: .notModified, headers: headers)
        }
        guard let data = try? Data(contentsOf: resolved) else {
            return Response(status: .notFound)
        }
        return Response(
            status: .ok,
            headers: headers,
            body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }

    /// Videos: streamed from a file handle in ``streamChunkBytes`` chunks, with
    /// a single `Range: bytes=…` honoured as `206 Partial Content` so a player
    /// can seek and start before the whole file arrives (#1592).
    private static func serveVideo(_ resolved: URL, name file: String, rangeHeader: String?) -> Response {
        // FileManager, not URL.resourceValues: the latter caches per URL
        // instance and can report a stale size.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              let size = (attrs[.size] as? NSNumber)?.intValue else {
            return Response(status: .notFound)
        }
        var headers: HTTPFields = [
            .contentType: contentType(for: file),
            .cacheControl: "no-store",
            HTTPField.Name("x-content-type-options")!: "nosniff",
            .contentDisposition: "inline",
            .acceptRanges: "bytes",
        ]
        switch parseByteRange(rangeHeader, size: size) {
        case .unsatisfiable:
            headers[.contentRange] = "bytes */\(size)"
            return Response(status: .rangeNotSatisfiable, headers: headers)
        case .full:
            return Response(
                status: .ok,
                headers: headers,
                body: streamedFile(resolved, offset: 0, length: size))
        case .partial(let first, let last):
            headers[.contentRange] = "bytes \(first)-\(last)/\(size)"
            return Response(
                status: .partialContent,
                headers: headers,
                body: streamedFile(resolved, offset: first, length: last - first + 1))
        }
    }

    /// The outcome of reading a `Range` request header against a file's size.
    enum ByteRange: Equatable {
        /// Serve the whole file with `200`: no header, a unit other than
        /// `bytes`, a malformed spec, or a multi-range request (RFC 9110 lets a
        /// server ignore `Range`; we don't build multipart bodies).
        case full
        /// Serve bytes `first...last` (inclusive) with `206`.
        case partial(first: Int, last: Int)
        /// Answer `416` with `Content-Range: bytes */size`.
        case unsatisfiable
    }

    /// Parse a single `bytes=a-b`, `bytes=a-` or suffix `bytes=-n` range
    /// (RFC 9110 §14.1.2). `last` is clamped to the end of the file; a first
    /// byte at or past the end, or a zero-length suffix, is unsatisfiable.
    static func parseByteRange(_ header: String?, size: Int) -> ByteRange {
        guard let header else { return .full }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard let eq = trimmed.firstIndex(of: "="),
              trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == "bytes" else {
            return .full
        }
        let spec = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if spec.contains(",") { return .full }
        guard let dash = spec.firstIndex(of: "-") else { return .full }
        let lhs = String(spec[..<dash]).trimmingCharacters(in: .whitespaces)
        let rhs = String(spec[spec.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
        func number(_ s: String) -> Int? {
            guard !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(s) ?? Int.max // an absurdly long run of digits is "past the end"
        }
        if lhs.isEmpty {
            // Suffix: the last n bytes.
            guard let n = number(rhs) else { return .full }
            guard n > 0, size > 0 else { return .unsatisfiable }
            return .partial(first: max(0, size - n), last: size - 1)
        }
        guard let first = number(lhs) else { return .full }
        if rhs.isEmpty {
            return first < size ? .partial(first: first, last: size - 1) : .unsatisfiable
        }
        guard let last = number(rhs) else { return .full }
        guard first <= last else { return .full } // invalid spec: ignore the header
        guard first < size else { return .unsatisfiable }
        return .partial(first: first, last: min(last, size - 1))
    }

    /// Stream `length` bytes of `url` from `offset`, ``streamChunkBytes`` at a
    /// time. Never loads the file into daemon memory. Declares the length up
    /// front so the response carries `Content-Length`. If the file shrinks
    /// mid-stream the body ends early and the client sees a short read.
    static func streamedFile(_ url: URL, offset: Int, length: Int, chunkBytes: Int = streamChunkBytes) -> ResponseBody {
        ResponseBody(contentLength: length) { writer in
            guard length > 0 else { return }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            var remaining = length
            while remaining > 0 {
                let chunk = try readChunk(handle, count: min(chunkBytes, remaining))
                if chunk.readableBytes == 0 { break }
                remaining -= chunk.readableBytes
                try await writer.write(chunk)
            }
        }
    }

    /// One chunk as a `ByteBuffer`. On Darwin, `FileHandle.read` hands back an
    /// autoreleased buffer, and nothing drains the pool between the `await`s of
    /// a streaming loop, so every chunk would stay alive until the response
    /// ends: a 50 MB film would cost 50 MB after all. A pool per read frees
    /// each chunk as soon as it's copied out.
    private static func readChunk(_ handle: FileHandle, count: Int) throws -> ByteBuffer {
        #if canImport(ObjectiveC)
        return try autoreleasepool {
            ByteBuffer(bytes: try handle.read(upToCount: count) ?? Data())
        }
        #else
        return ByteBuffer(bytes: try handle.read(upToCount: count) ?? Data())
        #endif
    }

    // MARK: - Name guards

    /// A bare filename: non-empty, no separators, no `..`. The first guard on
    /// both the serve and the write side. The router percent-decodes before this
    /// runs, so `%2e%2e`/`%2f` are caught.
    static func isBareName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("..")
    }

    /// A bare name the serve route would hand back: an image or a video (#1592).
    static func isSafeMediaName(_ name: String) -> Bool {
        isBareName(name) && kind(forName: name) != nil
    }

    /// A bare image filename: non-empty, no separators, no `..`, image ext.
    static func isSafeImageName(_ name: String) -> Bool {
        isBareName(name) && kind(forName: name) == .image
    }

    /// A bare stored filename safe to *write* into the scratch dir: non-empty, no
    /// separators, no `..`. Unlike ``isSafeImageName`` this does not require an
    /// image extension — ordinary dropped files (source, docs, archives) are
    /// stored here too (#652). Names always come from ``sanitizedUploadName``,
    /// which strips everything but `[A-Za-z0-9_-]` from the stem and a validated
    /// extension, so this is belt-and-suspenders.
    static func isSafeUploadName(_ name: String) -> Bool {
        isBareName(name)
    }

    /// Resolve `file` (following symlinks) and return it only when the final
    /// path is still under `dir`. Rejects dangling / escaping symlinks.
    static func resolvedPathInside(dir: URL, file: URL) -> URL? {
        let root = dir.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = file.resolvingSymlinksInPath().standardizedFileURL.path
        // Exact match (file is the dir itself — shouldn't happen) or a child.
        guard resolved == root || resolved.hasPrefix(root + "/") else { return nil }
        // The resolved path must still exist as a regular file (not a dir).
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: resolved)
    }

    private static func contentType(for file: String) -> String {
        switch (file as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "mov": return "video/quicktime"
        default: return "application/octet-stream"
        }
    }

    // MARK: - Upload helpers (#644 images, #652 any file)

    /// Resolve a safe storage extension for a dropped file of *any* type (#652).
    /// The filename's own extension wins when it looks like a real extension
    /// (`[a-z0-9]`, ≤ 16 chars) — so `shot.png` → `png`, `notes.txt` → `txt`,
    /// `data.tar.gz` → `gz`. Otherwise fall back to the `Content-Type` image map,
    /// which recovers the type of a pasted screenshot that arrives with an
    /// `image/*` body and no filename. Returns `""` (no extension) for
    /// extensionless files like `Makefile` — the stored name stays safe and the
    /// pasted host path still resolves. Never returns nil: #652 lifted the
    /// raster-only 415 gate, so ordinary files are accepted.
    static func uploadExtension(contentType: String?, filename: String?) -> String {
        if let filename {
            let ext = (filename as NSString).pathExtension.lowercased()
            if isSafeExtension(ext) { return ext }
        }
        // Media type only — strip any `; charset=…`/params.
        if let media = contentType?
            .split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased() {
            switch media {
            case "image/png": return "png"
            case "image/jpeg", "image/jpg": return "jpg"
            case "image/gif": return "gif"
            case "image/webp": return "webp"
            default: break
            }
        }
        return ""
    }

    /// A plausible, safe file extension: 1–16 chars of lowercase `[a-z0-9]` only.
    /// Rejecting `.`, separators, and metacharacters keeps ``sanitizedUploadName``
    /// from ever producing a name with a separator or `..` via the extension.
    static func isSafeExtension(_ ext: String) -> Bool {
        !ext.isEmpty && ext.count <= 16
            && ext.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    /// A collision-free, traversal-proof name for a dropped file:
    /// `drop-<8hex>-<sanitized-stem>[.<ext>]`. The stem keeps only `[A-Za-z0-9_-]`
    /// from the original filename (spaces/slashes/dots/`..` dropped) and the
    /// extension is re-validated, so the result always satisfies
    /// ``isSafeUploadName``. A missing/unsafe extension is simply omitted
    /// (`Makefile` → `drop-<hex>-Makefile`). The random token keeps repeated drops
    /// of the same name from overwriting each other.
    static func sanitizedUploadName(filename: String?, ext: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let stem = filename.map { ($0 as NSString).lastPathComponent } ?? ""
        let base = (stem as NSString).deletingPathExtension
        let cleaned = String(String.UnicodeScalarView(base.unicodeScalars.filter { allowed.contains($0) }))
        let safeStem = cleaned.isEmpty ? "file" : String(cleaned.prefix(48))
        let token = UUID().uuidString.prefix(8).lowercased()
        let safeExt = isSafeExtension(ext) ? ext : ""
        return safeExt.isEmpty ? "drop-\(token)-\(safeStem)" : "drop-\(token)-\(safeStem).\(safeExt)"
    }

    private static func json(_ dict: [String: Any], status: HTTPResponse.Status = .ok) -> Response {
        let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
        return Response(
            status: status,
            headers: [.contentType: "application/json; charset=utf-8"],
            body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}
