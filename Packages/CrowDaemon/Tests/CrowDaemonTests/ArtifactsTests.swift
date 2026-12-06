import Foundation
import Testing
@testable import CrowDaemon

/// The artifacts route is a file server, so its guards are the security surface:
/// only real-UUID sessions, only bare image or video names, no traversal
/// (CROW-593, #1592).
@Suite struct ArtifactsTests {
    @Test func rejectsNonUUIDSessionAndTraversal() {
        #expect(Artifacts.dir(sessionID: UUID().uuidString) != nil)
        #expect(Artifacts.dir(sessionID: "not-a-uuid") == nil)
        #expect(Artifacts.dir(sessionID: "../../etc") == nil)
        #expect(Artifacts.dir(sessionID: "") == nil)
    }

    @Test func safeImageNameGuard() {
        #expect(Artifacts.isSafeImageName("diagram.png"))
        #expect(Artifacts.isSafeImageName("a.b.jpeg"))
        #expect(!Artifacts.isSafeImageName("../secret.png"))
        #expect(!Artifacts.isSafeImageName("sub/dir.png"))
        #expect(!Artifacts.isSafeImageName("notes.txt"))
        #expect(!Artifacts.isSafeImageName("plain"))
        #expect(!Artifacts.isSafeImageName(""))
    }

    @Test func rejectsSymlinkEscapingTheScratchDir() throws {
        // A planted shot.png → ~/.ssh/id_rsa (or config.json) must not be served
        // (review Yellow — Data(contentsOf:) follows symlinks).
        let session = UUID().uuidString
        let dir = Artifacts.dir(sessionID: session)!
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-artifact-secret-\(UUID().uuidString).txt")
        try Data("SECRET".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }

        let link = dir.appendingPathComponent("shot.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        #expect(Artifacts.resolvedPathInside(dir: dir, file: link) == nil)

        // A real in-tree file still resolves.
        let real = dir.appendingPathComponent("ok.png")
        try Data("png".utf8).write(to: real)
        let resolved = Artifacts.resolvedPathInside(dir: dir, file: real)
        #expect(resolved != nil)
        #expect(resolved?.lastPathComponent == "ok.png")
    }

    @Test func listsOnlyMediaWithKinds() throws {
        let session = UUID().uuidString
        let dir = Artifacts.dir(sessionID: session)!
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("x".utf8).write(to: dir.appendingPathComponent("a.png"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("b.svg"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("clip.mp4"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("Take.MOV"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("page.html"))

        let items = Artifacts.list(sessionID: session)
        var kinds: [String: Artifacts.Kind] = [:]
        for item in items { kinds[item.name] = item.kind }
        // .txt / .html excluded; videos listed as videos (#1592).
        #expect(kinds == ["a.png": .image, "b.svg": .image, "clip.mp4": .video, "Take.MOV": .video])
    }

    @Test func newestFirst() throws {
        let session = UUID().uuidString
        let dir = Artifacts.dir(sessionID: session)!
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old.png")
        let new = dir.appendingPathComponent("new.mp4")
        try Data("x".utf8).write(to: old)
        try Data("x".utf8).write(to: new)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: old.path)
        #expect(Artifacts.list(sessionID: session).map(\.name) == ["new.mp4", "old.png"])
    }

    // MARK: - Media kinds (#1592)

    @Test func extensionSets() {
        #expect(Artifacts.videoExtensions == ["mp4", "webm", "mov"])
        #expect(Artifacts.imageExtensions.isDisjoint(with: Artifacts.videoExtensions))
        #expect(Artifacts.inlineImageExtensions.isSubset(of: Artifacts.imageExtensions))
    }

    @Test func kindByExtension() {
        #expect(Artifacts.kind(forName: "a.png") == .image)
        #expect(Artifacts.kind(forName: "a.SVG") == .image)
        #expect(Artifacts.kind(forName: "clip.mp4") == .video)
        #expect(Artifacts.kind(forName: "clip.WebM") == .video)
        #expect(Artifacts.kind(forName: "clip.mov") == .video)
        for name in ["notes.txt", "page.html", "data.json", "app.js", "song.mp3", "plain", ""] {
            #expect(Artifacts.kind(forName: name) == nil, "\(name)")
        }
    }

    @Test func safeMediaNameGuard() {
        #expect(Artifacts.isSafeMediaName("clip.mp4"))
        #expect(Artifacts.isSafeMediaName("shot.png"))
        #expect(!Artifacts.isSafeMediaName("../clip.mp4"))
        #expect(!Artifacts.isSafeMediaName("sub/clip.mp4"))
        #expect(!Artifacts.isSafeMediaName("notes.txt"))
        // A video is media but not an image.
        #expect(!Artifacts.isSafeImageName("clip.mp4"))
    }

    @Test func rejectsSymlinkedVideoEscapingTheScratchDir() throws {
        let session = UUID().uuidString
        let dir = Artifacts.dir(sessionID: session)!
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-artifact-secret-\(UUID().uuidString).json")
        try Data("SECRET".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = dir.appendingPathComponent("clip.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(Artifacts.resolvedPathInside(dir: dir, file: link) == nil)
    }

    // MARK: - Range parsing (#1592)

    @Test func rangeAbsentOrIgnoredServesFull() {
        #expect(Artifacts.parseByteRange(nil, size: 100) == .full)
        #expect(Artifacts.parseByteRange("items=0-9", size: 100) == .full)   // other unit
        #expect(Artifacts.parseByteRange("bytes=0-9,20-29", size: 100) == .full) // multi-range
        #expect(Artifacts.parseByteRange("bytes=abc", size: 100) == .full)
        #expect(Artifacts.parseByteRange("bytes=a-9", size: 100) == .full)
        #expect(Artifacts.parseByteRange("bytes=9-3", size: 100) == .full)   // first > last
        #expect(Artifacts.parseByteRange("bytes=-", size: 100) == .full)
        #expect(Artifacts.parseByteRange("bytes=-٣", size: 100) == .full)    // non-ASCII digit
    }

    @Test func rangeClosedOpenAndSuffix() {
        #expect(Artifacts.parseByteRange("bytes=0-1023", size: 4096) == .partial(first: 0, last: 1023))
        #expect(Artifacts.parseByteRange("BYTES = 10-19", size: 100) == .partial(first: 10, last: 19))
        #expect(Artifacts.parseByteRange("bytes=0-0", size: 1) == .partial(first: 0, last: 0))
        // `last` past the end is clamped.
        #expect(Artifacts.parseByteRange("bytes=90-500", size: 100) == .partial(first: 90, last: 99))
        #expect(Artifacts.parseByteRange("bytes=90-99999999999999999999999", size: 100)
            == .partial(first: 90, last: 99))
        // Open-ended.
        #expect(Artifacts.parseByteRange("bytes=50-", size: 100) == .partial(first: 50, last: 99))
        // Suffix: the last n bytes, the whole file when n ≥ size.
        #expect(Artifacts.parseByteRange("bytes=-10", size: 100) == .partial(first: 90, last: 99))
        #expect(Artifacts.parseByteRange("bytes=-500", size: 100) == .partial(first: 0, last: 99))
    }

    @Test func rangeUnsatisfiable() {
        #expect(Artifacts.parseByteRange("bytes=100-", size: 100) == .unsatisfiable)
        #expect(Artifacts.parseByteRange("bytes=100-200", size: 100) == .unsatisfiable)
        #expect(Artifacts.parseByteRange("bytes=99999999999999999999999-", size: 100) == .unsatisfiable)
        #expect(Artifacts.parseByteRange("bytes=-0", size: 100) == .unsatisfiable)
        #expect(Artifacts.parseByteRange("bytes=0-", size: 0) == .unsatisfiable)
        #expect(Artifacts.parseByteRange("bytes=-5", size: 0) == .unsatisfiable)
    }

    // MARK: - Upload helpers (#644 images, #652 any file)

    @Test func uploadExtensionPrefersFilenameThenContentType() {
        // The filename's own extension wins whenever it's a plausible extension.
        #expect(Artifacts.uploadExtension(contentType: "image/png", filename: "shot.PNG") == "png")
        #expect(Artifacts.uploadExtension(contentType: nil, filename: "a.jpeg") == "jpeg")
        #expect(Artifacts.uploadExtension(contentType: nil, filename: "b.gif") == "gif")
        #expect(Artifacts.uploadExtension(contentType: nil, filename: "c.webp") == "webp")
        #expect(Artifacts.uploadExtension(contentType: nil, filename: "data.tar.gz") == "gz")
        // Filename wins over a mismatched Content-Type guess (store what the user
        // dropped, not the browser's sniff): notes.txt stays `.txt`.
        #expect(Artifacts.uploadExtension(contentType: "image/jpeg; charset=binary", filename: "notes.txt") == "txt")
        // Falls back to the Content-Type image map when the filename has no usable
        // extension (params stripped) — recovers a pasted screenshot's type.
        #expect(Artifacts.uploadExtension(contentType: "image/png", filename: nil) == "png")
        #expect(Artifacts.uploadExtension(contentType: "image/jpeg; charset=binary", filename: nil) == "jpg")
    }

    @Test func uploadExtensionAcceptsAnyFile() {
        // #652 lifted the raster-only gate: ordinary files keep their extension.
        #expect(Artifacts.uploadExtension(contentType: "image/svg+xml", filename: "logo.svg") == "svg")
        #expect(Artifacts.uploadExtension(contentType: "application/pdf", filename: "doc.pdf") == "pdf")
        #expect(Artifacts.uploadExtension(contentType: "text/plain", filename: "notes.txt") == "txt")
        #expect(Artifacts.uploadExtension(contentType: "application/zip", filename: "archive.zip") == "zip")
        // Extensionless files (Makefile, LICENSE) → no extension, still accepted.
        #expect(Artifacts.uploadExtension(contentType: "text/plain", filename: "Makefile") == "")
        #expect(Artifacts.uploadExtension(contentType: nil, filename: nil) == "")
        // A metacharacter-bearing "extension" is rejected as unsafe, then the
        // Content-Type map (nil here) yields no extension — never a bad name.
        #expect(Artifacts.uploadExtension(contentType: nil, filename: "weird.p<n>g") == "")
    }

    @Test func isSafeExtensionGuard() {
        #expect(Artifacts.isSafeExtension("png"))
        #expect(Artifacts.isSafeExtension("tar"))
        #expect(Artifacts.isSafeExtension("mp4"))
        #expect(!Artifacts.isSafeExtension(""))              // no extension
        #expect(!Artifacts.isSafeExtension("p n g"))         // whitespace
        #expect(!Artifacts.isSafeExtension("sh/x"))          // separator
        #expect(!Artifacts.isSafeExtension(".."))            // traversal
        #expect(!Artifacts.isSafeExtension(String(repeating: "a", count: 17))) // too long
    }

    @Test func isSafeUploadNameGuard() {
        // The write-side gate accepts any bare name (no image-ext requirement).
        #expect(Artifacts.isSafeUploadName("drop-abcd1234-notes.txt"))
        #expect(Artifacts.isSafeUploadName("drop-abcd1234-archive.zip"))
        #expect(Artifacts.isSafeUploadName("drop-abcd1234-Makefile"))  // no extension
        #expect(!Artifacts.isSafeUploadName("../secret"))
        #expect(!Artifacts.isSafeUploadName("sub/dir.txt"))
        #expect(!Artifacts.isSafeUploadName(""))
    }

    @Test func sanitizedUploadNameIsSafeUniqueAndTraversalProof() {
        // Spaces/metachars stripped from the stem; result is always a safe name.
        let a = Artifacts.sanitizedUploadName(filename: "my shot!.png", ext: "png")
        #expect(a.hasPrefix("drop-"))
        #expect(a.hasSuffix(".png"))
        #expect(Artifacts.isSafeImageName(a))
        #expect(!a.contains(" "))

        // A non-image file keeps its extension and is a safe upload name (but not
        // an image name, so the serve route won't hand it back).
        let doc = Artifacts.sanitizedUploadName(filename: "quarterly report.pdf", ext: "pdf")
        #expect(doc.hasSuffix(".pdf"))
        #expect(Artifacts.isSafeUploadName(doc))
        #expect(!Artifacts.isSafeImageName(doc))
        #expect(!doc.contains(" "))

        // A traversal-y name collapses to its bare component and stays safe.
        let b = Artifacts.sanitizedUploadName(filename: "../../etc/passwd", ext: "png")
        #expect(Artifacts.isSafeImageName(b))
        #expect(!b.contains("/"))
        #expect(!b.contains(".."))

        // Empty/nil stem defaults to "file".
        #expect(Artifacts.sanitizedUploadName(filename: nil, ext: "gif").contains("-file.gif"))

        // No/empty extension → no trailing dot, still a safe upload name.
        let noExt = Artifacts.sanitizedUploadName(filename: "Makefile", ext: "")
        #expect(noExt.hasPrefix("drop-"))
        #expect(!noExt.hasSuffix("."))
        #expect(noExt.hasSuffix("-Makefile"))
        #expect(Artifacts.isSafeUploadName(noExt))

        // An unsafe extension is dropped rather than injected into the name.
        let bad = Artifacts.sanitizedUploadName(filename: "x", ext: "../sh")
        #expect(!bad.contains("/"))
        #expect(!bad.contains(".."))
        #expect(Artifacts.isSafeUploadName(bad))

        // Unique token → repeated drops of the same file don't collide.
        let c = Artifacts.sanitizedUploadName(filename: "x.png", ext: "png")
        let d = Artifacts.sanitizedUploadName(filename: "x.png", ext: "png")
        #expect(c != d)
    }
}
