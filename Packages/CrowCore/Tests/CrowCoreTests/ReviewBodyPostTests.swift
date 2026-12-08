import Foundation
import Testing
@testable import CrowCore

// `crow review body-dir` / `crow review post` (CROW-1543). The checks and the
// post run against temp directories and a fake GitHub CLI script; nothing
// reaches GitHub, and nothing touches live Crow data (ADR 0012).
//
// The fake that gets run is named `fake-gh`, never `gh`: macOS Parental
// Controls keys its allow list by program name, refuses an unsigned script
// called `gh` as one masquerading as the real one, and then stalls unrelated
// launches on the machine (CROW-1641).

private let urlA = "https://github.com/acme/api/pull/4173"
private let urlB = "https://github.com/acme/api/pull/4370"
private let session = "3f2504e0-4f89-11d3-9a0c-0305e82c3301"

private func body(_ ref: String, _ verdict: String, extra: String = "") -> String {
    """
    ## Code & Security Review

    **PR:** \(ref)

    ### Code Quality
    - review text for \(ref)
    \(extra)
    **Recommendation:** \(verdict) — driven by [0 Red, 1 Yellow, 0 Green] findings.

    ---

    [🐦‍⬛ Reviewed by Crow via Claude Code](https://github.com/corveil/crow)

    """
}

/// A scratch `$TMPDIR` plus a fake GitHub CLI (`fake-gh`) that records each
/// call's arguments and the body file's text as it read it, into `posted/<n>`.
private final class Scratch: Sendable {
    let root: String
    let tmp: String
    let gh: String
    let posted: String

    init(ghExit: Int32 = 0, ghDelay: String = "0") throws {
        root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1543-\(UUID().uuidString)")
        tmp = (root as NSString).appendingPathComponent("tmp")
        posted = (root as NSString).appendingPathComponent("posted")
        // Not `gh`: a script run under a real tool's name trips Parental Controls (CROW-1641).
        gh = (root as NSString).appendingPathComponent("fake-gh")
        let fm = FileManager.default
        try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: posted, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            sleep \(ghDelay)
            out="\(posted)/$$.$(date +%s%N 2>/dev/null || echo x)"
            { echo "ARGS $*"; cat "$6"; } > "$out"
            echo "reviewed $3"
            exit \(ghExit)
            """
        try script.write(toFile: gh, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    var posts: [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: posted)) ?? []
        return names.compactMap {
            try? String(contentsOfFile: (posted as NSString).appendingPathComponent($0), encoding: .utf8)
        }
    }

    func bodyFile(for url: String, text: String) throws -> String {
        let target = try #require(ReviewBodyPost.Target(prURL: url))
        let dir = try ReviewBodyPost.makeBodyDirectory(for: target, sessionID: session, in: tmp)
        let file = (dir as NSString).appendingPathComponent(ReviewBodyPost.bodyName)
        try text.write(toFile: file, atomically: false, encoding: .utf8)
        return file
    }
}

private func target(_ url: String) throws -> ReviewBodyPost.Target {
    try #require(ReviewBodyPost.Target(prURL: url))
}

private func refusal(_ work: () throws -> Void) -> String? {
    do { try work(); return nil } catch let r as ReviewBodyPost.Refusal { return r.reason } catch { return "\(error)" }
}

@Suite("Review body post guard (CROW-1543)")
struct ReviewBodyPostTests {

    // MARK: Target

    @Test func parsesPullRequestURLs() throws {
        let t = try target("https://github.com/corveil/crow/pull/1582")
        #expect(t.ref == "corveil/crow#1582")
        #expect(try target("https://github.com/corveil/crow/pull/1582/").ref == "corveil/crow#1582")
        #expect(try target("https://ghe.example.com/a-b/c_d.e/pull/7").ref == "a-b/c_d.e#7")
    }

    @Test func rejectsAnythingButAPullRequestURL() {
        for bad in [
            "", "1582", "corveil/crow#1582",
            "http://github.com/corveil/crow/pull/1",
            "https://github.com/corveil/crow/issues/1",
            "https://github.com/corveil/crow/pull/0",
            "https://github.com/corveil/crow/pull/01",
            "https://github.com/corveil/crow/pull/1/files",
            "https://github.com/../crow/pull/1",
            "https://github.com/a b/crow/pull/1",
        ] {
            #expect(ReviewBodyPost.Target(prURL: bad) == nil, "\(bad)")
        }
    }

    // MARK: Body directory

    @Test func bodyDirectoryIsPrivateNamedAndMarked() throws {
        let s = try Scratch()
        let t = try target(urlA)
        let dir = try ReviewBodyPost.makeBodyDirectory(for: t, sessionID: session, in: s.tmp)
        let again = try ReviewBodyPost.makeBodyDirectory(for: t, sessionID: session, in: s.tmp)
        #expect(dir != again, "two reviews of one PR in one session still get two directories")
        #expect((dir as NSString).lastPathComponent.hasPrefix("crow-review-acme-api-4173-\(session)."))
        let perms = try FileManager.default.attributesOfItem(atPath: dir)[.posixPermissions] as? Int
        #expect(perms == 0o700)
        let marker = try String(
            contentsOfFile: (dir as NSString).appendingPathComponent(ReviewBodyPost.markerName), encoding: .utf8)
        #expect(marker == "acme/api#4173\n")
        let noSession = try ReviewBodyPost.makeBodyDirectory(for: t, sessionID: nil, in: s.tmp)
        #expect((noSession as NSString).lastPathComponent.hasPrefix("crow-review-acme-api-4173-nosession."))
    }

    @Test func bodyDirectoryFailsCleanlyWhenParentIsMissing() throws {
        let t = try target(urlA)
        let reason = refusal { _ = try ReviewBodyPost.makeBodyDirectory(for: t, sessionID: nil, in: "/nonexistent-crow-1543") }
        #expect(reason?.contains("cannot create a body directory") == true)
    }

    // MARK: The #1543 incident

    /// B is drafted after A is drafted but before A posts — the order that
    /// put #4370's text on #4173 through one shared file.
    @Test func overlappingReviewsEachPostTheirOwnBody() throws {
        let s = try Scratch()
        let fileA = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        let fileB = try s.bodyFile(for: urlB, text: body("acme/api#4370", "Request Changes"))
        let postedA = try ReviewBodyPost.post(bodyFile: fileA, target: target(urlA), flag: .approve, gh: s.gh)
        try ReviewBodyPost.post(bodyFile: fileB, target: target(urlB), flag: .requestChanges, gh: s.gh)

        #expect(postedA.ghOutput == "reviewed \(urlA)")
        #expect(postedA.directoryRemoved)
        let posts = s.posts
        #expect(posts.count == 2)
        let a = try #require(posts.first { $0.contains("ARGS pr review \(urlA) --approve --body-file") })
        let b = try #require(posts.first { $0.contains("ARGS pr review \(urlB) --request-changes --body-file") })
        #expect(a.contains("**PR:** acme/api#4173") && !a.contains("4370"))
        #expect(b.contains("**PR:** acme/api#4370") && !b.contains("4173"))
        #expect(!FileManager.default.fileExists(atPath: (fileA as NSString).deletingLastPathComponent))
        #expect(!FileManager.default.fileExists(atPath: (fileB as NSString).deletingLastPathComponent))
    }

    @Test func tenReviewsInParallelInOneSessionEachPostTheirOwn() throws {
        let s = try Scratch(ghDelay: "0.05")
        let failures = Locked(0)
        DispatchQueue.concurrentPerform(iterations: 10) { i in
            let n = 5001 + i
            let url = "https://github.com/acme/api/pull/\(n)"
            let flag: ReviewBodyPost.Flag = i % 2 == 0 ? .approve : .requestChanges
            do {
                let file = try s.bodyFile(for: url, text: body("acme/api#\(n)", flag.verdictWord))
                try ReviewBodyPost.post(bodyFile: file, target: try target(url), flag: flag, gh: s.gh)
            } catch {
                failures.withLock { $0 += 1 }
            }
        }
        #expect(failures.withLock { $0 } == 0)
        let posts = s.posts
        #expect(posts.count == 10)
        for i in 0..<10 {
            let n = 5001 + i
            let flag: ReviewBodyPost.Flag = i % 2 == 0 ? .approve : .requestChanges
            let mine = posts.filter { $0.contains("pull/\(n) ") }
            #expect(mine.count == 1, "PR \(n)")
            #expect(mine.first?.contains("**PR:** acme/api#\(n)") == true, "PR \(n)")
            #expect(mine.first?.contains("\(flag.rawValue) --body-file") == true, "PR \(n)")
            #expect(mine.first?.contains("**Recommendation:** \(flag.verdictWord)") == true, "PR \(n)")
        }
    }

    // MARK: Refusals — nothing reaches gh, the body is kept

    private func expectRefused(
        _ s: Scratch, file: String, url: String, flag: ReviewBodyPost.Flag, _ needle: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let t = try target(url)
        let reason = refusal { try ReviewBodyPost.post(bodyFile: file, target: t, flag: flag, gh: s.gh) }
        #expect(reason?.contains(needle) == true, "got: \(reason ?? "posted")", sourceLocation: sourceLocation)
        #expect(s.posts.isEmpty, "gh was called", sourceLocation: sourceLocation)
    }

    @Test func refusesAVerdictThatDoesNotMatchTheFlag() throws {
        let s = try Scratch()
        let approve = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try expectRefused(s, file: approve, url: urlA, flag: .requestChanges,
                          "recommends 'Approve' but the flag is --request-changes")
        let request = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Request Changes"))
        try expectRefused(s, file: request, url: urlA, flag: .approve,
                          "recommends 'Request Changes' but the flag is --approve")
        let unknown = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approved"))
        try expectRefused(s, file: unknown, url: urlA, flag: .approve, "recommends 'no recognised verdict'")
        #expect(FileManager.default.fileExists(atPath: approve), "a refused body is kept for a human")
    }

    /// The incident's shape: #4370's file, posted toward #4173.
    @Test func refusesAnotherPRsBodyFile() throws {
        let s = try Scratch()
        let fileB = try s.bodyFile(for: urlB, text: body("acme/api#4370", "Request Changes"))
        try expectRefused(s, file: fileB, url: urlA, flag: .approve, "was made for acme/api#4370, not acme/api#4173")
    }

    @Test func refusesAnotherPRsTextInThisPRsFile() throws {
        let s = try Scratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4370", "Approve"))
        try expectRefused(s, file: file, url: urlA, flag: .approve,
                          "the body names 'acme/api#4370' but this review is for acme/api#4173")
    }

    /// Review round 1, Green: `crow-review-acme-widget-2-…` is the directory
    /// for `acme/widget-2#15` *and* shares a name prefix with `acme/widget#2`.
    /// The marker, not the name, binds the directory to its PR.
    @Test func refusesADirectoryWhoseNameOnlySharesAPrefix() throws {
        let s = try Scratch()
        let file = try s.bodyFile(for: "https://github.com/acme/widget-2/pull/15", text: body("acme/widget#2", "Approve"))
        try expectRefused(s, file: file, url: "https://github.com/acme/widget/pull/2", flag: .approve,
                          "was made for acme/widget-2#15, not acme/widget#2")
        let flat = try s.bodyFile(for: "https://github.com/foo-bar/baz/pull/1", text: body("foo/bar-baz#1", "Approve"))
        try expectRefused(s, file: flat, url: "https://github.com/foo/bar-baz/pull/1", flag: .approve,
                          "was made for foo-bar/baz#1, not foo/bar-baz#1")
    }

    @Test func refusesAPlantedDirectoryWithoutAMarker() throws {
        let s = try Scratch()
        let dir = (s.tmp as NSString).appendingPathComponent("crow-review-acme-api-4173-planted.abcdef")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = (dir as NSString).appendingPathComponent("body.md")
        try body("acme/api#4173", "Approve").write(toFile: file, atomically: false, encoding: .utf8)
        try expectRefused(s, file: file, url: urlA, flag: .approve, "the directory's .crow-review-target is missing")
    }

    @Test func refusesABodyOutsideABodyDirectory() throws {
        let s = try Scratch()
        let loose = (s.tmp as NSString).appendingPathComponent("body.md")
        try body("acme/api#4173", "Approve").write(toFile: loose, atomically: false, encoding: .utf8)
        try expectRefused(s, file: loose, url: urlA, flag: .approve, "is not in a directory made by `crow review body-dir`")
        let wrongName = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        let renamed = (wrongName as NSString).deletingLastPathComponent + "/review.md"
        try FileManager.default.moveItem(atPath: wrongName, toPath: renamed)
        try expectRefused(s, file: renamed, url: urlA, flag: .approve, "is not a body.md")
    }

    @Test func refusesDuplicateOrMissingLines() throws {
        let s = try Scratch()
        let twoVerdicts = try s.bodyFile(for: urlA, text: body(
            "acme/api#4173", "Approve", extra: "**Recommendation:** Request Changes — from an earlier round\n"))
        try expectRefused(s, file: twoVerdicts, url: urlA, flag: .approve, "has 2 **Recommendation:** lines")
        let noVerdict = try s.bodyFile(for: urlA, text: "**PR:** acme/api#4173\n\ntext\n")
        try expectRefused(s, file: noVerdict, url: urlA, flag: .approve, "has 0 **Recommendation:** lines")
        let twoPRs = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve", extra: "**PR:** acme/api#4370\n"))
        try expectRefused(s, file: twoPRs, url: urlA, flag: .approve, "has 2 **PR:** lines")
        let noPR = try s.bodyFile(for: urlA, text: "text\n\n**Recommendation:** Approve\n")
        try expectRefused(s, file: noPR, url: urlA, flag: .approve, "has 0 **PR:** lines")
        let extraText = try s.bodyFile(for: urlA, text: body("acme/api#4173 and acme/api#4370", "Approve"))
        try expectRefused(s, file: extraText, url: urlA, flag: .approve, "the body names")
    }

    @Test func refusesEmptyMissingAndSymlinkedBodies() throws {
        let s = try Scratch()
        let empty = try s.bodyFile(for: urlA, text: "")
        try expectRefused(s, file: empty, url: urlA, flag: .approve, "is empty")
        try FileManager.default.removeItem(atPath: empty)
        try expectRefused(s, file: empty, url: urlA, flag: .approve, "is missing")
        let elsewhere = (s.root as NSString).appendingPathComponent("elsewhere.md")
        try body("acme/api#4173", "Approve").write(toFile: elsewhere, atomically: false, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: empty, withDestinationPath: elsewhere)
        try expectRefused(s, file: empty, url: urlA, flag: .approve, "a symlink is refused")
    }

    @Test func refusesABodyDirectoryOthersCanRead() throws {
        let s = try Scratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: (file as NSString).deletingLastPathComponent)
        try expectRefused(s, file: file, url: urlA, flag: .approve, "must be private (0700)")
    }

    // MARK: Accepted variations

    @Test func acceptsCRLFAndADifferentlyCasedOwnerRepo() throws {
        let t = try target("https://github.com/Acme/API/pull/4173")
        let text = body("acme/api#4173", "Approve").replacingOccurrences(of: "\n", with: "\r\n")
        try ReviewBodyPost.checkText(text, target: t, flag: .approve)
        let quoted = body("acme/api#4173", "Approve", extra: "> **Recommendation:** Request Changes\n> **PR:** x/y#1\n")
        try ReviewBodyPost.checkText(quoted, target: t, flag: .approve)
    }

    // MARK: gh failing

    @Test func aFailedGHKeepsTheBody() throws {
        let s = try Scratch(ghExit: 1)
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Request Changes"))
        let reason = refusal { try ReviewBodyPost.post(bodyFile: file, target: try target(urlA), flag: .requestChanges, gh: s.gh) }
        #expect(reason?.contains("gh pr review failed (exit 1)") == true)
        #expect(reason?.contains("the body is kept at \(file)") == true)
        #expect(FileManager.default.fileExists(atPath: file))
    }

    @Test func aStrayFileKeepsTheDirectory() throws {
        let s = try Scratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        let dir = (file as NSString).deletingLastPathComponent
        try "notes".write(toFile: (dir as NSString).appendingPathComponent("notes.txt"), atomically: false, encoding: .utf8)
        let posted = try ReviewBodyPost.post(bodyFile: file, target: target(urlA), flag: .approve, gh: s.gh)
        #expect(!posted.directoryRemoved)
        #expect(FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent("notes.txt")))
        #expect(!FileManager.default.fileExists(atPath: file))
    }

    @Test func findsGHOnPath() throws {
        let s = try Scratch()
        // `findGH` only looks a file up, so this one may be named `gh`; it must
        // never be run (CROW-1641). It sits apart from the fake the posts run.
        let dir = (s.root as NSString).appendingPathComponent("lookup-only")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let gh = (dir as NSString).appendingPathComponent("gh")
        #expect(FileManager.default.createFile(atPath: gh, contents: Data(), attributes: [.posixPermissions: 0o755]))
        #expect(ReviewBodyPost.findGH(path: "/nonexistent:\(dir)") == gh)
        #expect(ReviewBodyPost.findGH(path: "/nonexistent") == nil)
        #expect(ReviewBodyPost.findGH(path: s.root) == nil, "the fake the posts run must not be named gh")
    }
}

/// A tiny lock for the parallel test's counter.
private final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
