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

/// The body `fake-gh` read, without the `ARGS` line it records first.
private func postedText(_ record: String) -> String {
    String(record.drop { $0 != "\n" }.dropFirst())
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
        // The text after the ARGS line, compared whole. Searching the record for the
        // other PR's number also searched the temp path in ARGS, whose random UUID
        // now and then holds those four digits.
        #expect(postedText(a) == body("acme/api#4173", "Approve"))
        #expect(postedText(b) == body("acme/api#4370", "Request Changes"))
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

// MARK: - Self-review (CROW-1766)

private let headSHA = "0123456789abcdef0123456789abcdef01234567"

/// A scratch `$TMPDIR` plus a fake GitHub CLI (`fake-gh`, never `gh`:
/// CROW-1641) that answers the four calls a self-review makes. Every call's
/// arguments go to `calls`, one line each, in order; a `pr review` call also
/// copies the body it was handed into `posted/`.
private final class SelfScratch: Sendable {
    let root: String
    let tmp: String
    let gh: String
    let calls: String
    let posted: String

    init(viewer: String = "dgershman", author: String = "dgershman",
         reviewExit: Int32 = 0, statusExit: Int32 = 0, viewerExit: Int32 = 0) throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("crow-1766-\(UUID().uuidString)")
        tmp = (root as NSString).appendingPathComponent("tmp")
        calls = (root as NSString).appendingPathComponent("calls")
        posted = (root as NSString).appendingPathComponent("posted")
        gh = (root as NSString).appendingPathComponent("fake-gh")
        let fm = FileManager.default
        try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: posted, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            printf '%s\\n' "$*" >> "\(calls)"
            case "$1 $2" in
              "api --hostname")
                case "$*" in
                  *" user --jq .login")
                    echo "A new release of gh is available" >&2
                    echo "\(viewer)"; exit \(viewerExit) ;;
                  *"/statuses/"*) echo '{"state":"ok"}'; exit \(statusExit) ;;
                esac ;;
              "pr view") echo "\(author)"; exit 0 ;;
              "pr review") cat "$6" > "\(posted)/body"; echo "reviewed $3"; exit \(reviewExit) ;;
            esac
            echo "unexpected: $*" >&2
            exit 99
            """
        try script.write(toFile: gh, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    /// Each call's arguments, in order.
    var callLog: [String] {
        ((try? String(contentsOfFile: calls, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    var postedBody: String? {
        try? String(contentsOfFile: (posted as NSString).appendingPathComponent("body"), encoding: .utf8)
    }

    func bodyFile(for url: String, text: String) throws -> String {
        let target = try #require(ReviewBodyPost.Target(prURL: url))
        let dir = try ReviewBodyPost.makeBodyDirectory(for: target, sessionID: session, in: tmp)
        let file = (dir as NSString).appendingPathComponent(ReviewBodyPost.bodyName)
        try text.write(toFile: file, atomically: false, encoding: .utf8)
        return file
    }
}

@Suite("Self-review post (CROW-1766)")
struct ReviewSelfReviewPostTests {
    private let optedIn = ["acme/*"]

    private func statusCall(_ state: String, sha: String = headSHA) -> String {
        "api --hostname github.com --method POST repos/acme/api/statuses/\(sha) -f state=\(state) -f context=crow/review"
    }

    @Test func approvePostsACommentThenSetsSuccessOnTheReadSHA() throws {
        let s = try SelfScratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        let posted = try ReviewBodyPost.postSelfReview(
            bodyFile: file, target: target(urlA), flag: .approve, headSHA: headSHA,
            selfReviewRepos: optedIn, gh: s.gh)

        let calls = s.callLog
        #expect(calls.count == 4, "\(calls)")
        #expect(calls[0] == "api --hostname github.com user --jq .login")
        #expect(calls[1] == "pr view \(urlA) --json author --jq .author.login")
        // The comment goes first, then the status, so a status never claims a
        // verdict whose body didn't post.
        #expect(calls[2].hasPrefix("pr review \(urlA) --comment --body-file "))
        #expect(calls[3].hasPrefix(statusCall("success")))
        #expect(calls[3].contains("-f description=Approve: 0 Red, 1 Yellow, 0 Green findings"))
        #expect(calls[3].hasSuffix("-f target_url=\(urlA)"))
        #expect(!calls.contains { $0.contains("--approve") || $0.contains("--request-changes") })

        #expect(s.postedBody?.contains("**Recommendation:** Approve") == true)
        #expect(posted.state == .success)
        #expect(posted.headSHA == headSHA)
        #expect(posted.description == "Approve: 0 Red, 1 Yellow, 0 Green findings")
        #expect(posted.directoryRemoved)
        #expect(!FileManager.default.fileExists(atPath: (file as NSString).deletingLastPathComponent))
    }

    @Test func requestChangesSetsFailure() throws {
        let s = try SelfScratch()
        let text = body("acme/api#4173", "Request Changes")
            .replacingOccurrences(of: "[0 Red, 1 Yellow, 0 Green]", with: "[2 Red, 0 Yellow, 3 Green]")
        let file = try s.bodyFile(for: urlA, text: text)
        let posted = try ReviewBodyPost.postSelfReview(
            bodyFile: file, target: target(urlA), flag: .requestChanges, headSHA: headSHA,
            selfReviewRepos: optedIn, gh: s.gh)
        #expect(posted.state == .failure)
        let status = try #require(s.callLog.last)
        #expect(status.hasPrefix(statusCall("failure")))
        #expect(status.contains("-f description=Request Changes: 2 Red, 0 Yellow, 3 Green findings"))
    }

    /// The status goes on the SHA the review read, never a later head: the
    /// fake never reports a head, and the only SHA in any call is the one
    /// passed in. An uppercase SHA is normalised, not refused.
    @Test func theStatusLandsOnTheSHATheReviewRead() throws {
        let s = try SelfScratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try ReviewBodyPost.postSelfReview(
            bodyFile: file, target: target(urlA), flag: .approve, headSHA: headSHA.uppercased(),
            selfReviewRepos: optedIn, gh: s.gh)
        let statusCalls = s.callLog.filter { $0.contains("/statuses/") }
        #expect(statusCalls.count == 1)
        #expect(statusCalls.first?.contains("/statuses/\(headSHA) ") == true)
        #expect(!s.callLog.contains { $0.contains("headRefOid") })
    }

    // MARK: Refusals

    private func expectRefused(
        _ s: SelfScratch, file: String, flag: ReviewBodyPost.Flag = .approve, sha: String = headSHA,
        repos: [String] = ["acme/*"], _ needle: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let t = try target(urlA)
        let reason = refusal {
            try ReviewBodyPost.postSelfReview(
                bodyFile: file, target: t, flag: flag, headSHA: sha, selfReviewRepos: repos, gh: s.gh)
        }
        #expect(reason?.contains(needle) == true, "got: \(reason ?? "posted")", sourceLocation: sourceLocation)
        #expect(!s.callLog.contains { $0.hasPrefix("pr review") }, "a review was posted", sourceLocation: sourceLocation)
        #expect(!s.callLog.contains { $0.contains("/statuses/") }, "a status was set", sourceLocation: sourceLocation)
        #expect(FileManager.default.fileExists(atPath: file), "a refused body is kept", sourceLocation: sourceLocation)
    }

    @Test func refusesAPRSomeoneElseWrote() throws {
        let s = try SelfScratch(viewer: "dgershman", author: "dhilgaertner")
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try expectRefused(s, file: file, "written by dhilgaertner, not by the gh viewer dgershman")
        try expectRefused(s, file: file, "post with --approve or --request-changes instead")
    }

    /// The fake prints gh's update notice to stderr on the viewer lookup;
    /// the login is read from stdout alone (every post here passes with it).
    @Test func aStderrNoticeDoesNotSpoilTheViewersLogin() throws {
        let s = try SelfScratch()
        let result = try ReviewBodyPost.startSelfReview(
            target: target(urlA), headSHA: headSHA, selfReviewRepos: optedIn, gh: s.gh)
        #expect(result == .started(.init(viewer: "dgershman", author: "dgershman"), headSHA: headSHA))
    }

    @Test func authorMatchIsCaseInsensitive() throws {
        let s = try SelfScratch(viewer: "DGershman", author: "dgershman")
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try ReviewBodyPost.postSelfReview(
            bodyFile: file, target: target(urlA), flag: .approve, headSHA: headSHA,
            selfReviewRepos: optedIn, gh: s.gh)
        #expect(s.callLog.contains { $0.contains("/statuses/") })
    }

    /// Not opted in: refused before `gh` is asked anything.
    @Test func refusesARepoNoWorkspaceOptsIn() throws {
        let s = try SelfScratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try expectRefused(s, file: file, repos: [], "self-review is off for acme/api")
        try expectRefused(s, file: file, repos: ["other/*", "acme/web"], "self-review is off for acme/api")
        #expect(s.callLog.isEmpty)
    }

    @Test func theVerdictLineMustStillMatchTheFlag() throws {
        let s = try SelfScratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try expectRefused(s, file: file, flag: .requestChanges, "recommends 'Approve' but the flag is --request-changes")
        #expect(s.callLog.isEmpty)
    }

    @Test func refusesAShortOrMalformedSHA() throws {
        let s = try SelfScratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try expectRefused(s, file: file, sha: "0123456", "full 40-character commit SHA")
        try expectRefused(s, file: file, sha: String(repeating: "g", count: 40), "full 40-character commit SHA")
        #expect(ReviewBodyPost.normalizedHeadSHA(String(repeating: "a", count: 64)) != nil, "SHA-256 repos")
    }

    @Test func aGHThatCantNameTheViewerPostsNothing() throws {
        let s = try SelfScratch(viewerExit: 1)
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try expectRefused(s, file: file, "could not read the gh viewer's login")
    }

    @Test func aFailedCommentKeepsTheBodyAndSetsNoStatus() throws {
        let s = try SelfScratch(reviewExit: 1)
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        let reason = refusal {
            try ReviewBodyPost.postSelfReview(
                bodyFile: file, target: try target(urlA), flag: .approve, headSHA: headSHA,
                selfReviewRepos: optedIn, gh: s.gh)
        }
        #expect(reason?.contains("gh pr review failed (exit 1)") == true)
        #expect(FileManager.default.fileExists(atPath: file))
        #expect(!s.callLog.contains { $0.contains("/statuses/") })
    }

    /// The comment is up; posting again would only duplicate it.
    @Test func aFailedStatusSaysTheCommentPostedAndNotToRepost() throws {
        let s = try SelfScratch(statusExit: 1)
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Request Changes"))
        let reason = refusal {
            try ReviewBodyPost.postSelfReview(
                bodyFile: file, target: try target(urlA), flag: .requestChanges, headSHA: headSHA,
                selfReviewRepos: optedIn, gh: s.gh)
        }
        #expect(reason?.contains("the comment review is posted") == true, "\(reason ?? "")")
        #expect(reason?.contains("Do not post the review again") == true)
        #expect(reason?.contains("crow/review to failure on \(headSHA)") == true)
        #expect(!FileManager.default.fileExists(atPath: file))
    }

    // MARK: self-start

    @Test func selfStartSetsPendingOnTheSHA() throws {
        let s = try SelfScratch()
        let result = try ReviewBodyPost.startSelfReview(
            target: target(urlA), headSHA: headSHA, selfReviewRepos: optedIn, gh: s.gh)
        #expect(result == .started(.init(viewer: "dgershman", author: "dgershman"), headSHA: headSHA))
        let status = try #require(s.callLog.last)
        #expect(status.hasPrefix(statusCall("pending")))
        #expect(status.contains("-f description=Crow review in progress"))
    }

    @Test func selfStartSetsNothingForSomeoneElsesPROrAnUnlistedRepo() throws {
        let other = try SelfScratch(author: "dhilgaertner")
        let notMine = try ReviewBodyPost.startSelfReview(
            target: target(urlA), headSHA: headSHA, selfReviewRepos: optedIn, gh: other.gh)
        #expect(notMine == .notSelfReview(.notAuthor(author: "dhilgaertner", viewer: "dgershman")))
        #expect(!other.callLog.contains { $0.contains("/statuses/") })

        let s = try SelfScratch()
        let unlisted = try ReviewBodyPost.startSelfReview(
            target: target(urlA), headSHA: headSHA, selfReviewRepos: [], gh: s.gh)
        #expect(unlisted == .notSelfReview(.ownPRNotOptedIn(repo: "acme/api")))
        #expect(!s.callLog.contains { $0.contains("/statuses/") })

        // Someone else's PR in an unlisted repo is an ordinary review.
        let ordinary = try ReviewBodyPost.startSelfReview(
            target: target(urlA), headSHA: headSHA, selfReviewRepos: [], gh: other.gh)
        #expect(ordinary == .notSelfReview(.notAuthor(author: "dhilgaertner", viewer: "dgershman")))
    }

    /// crow#1916: agents read these, so neither names the opt-in command.
    @Test func theOffReasonsNameNoWayToTurnItOn() {
        for why in [ReviewBodyPost.NotSelfReview.notOptedIn(repo: "acme/api"), .ownPRNotOptedIn(repo: "acme/api")] {
            #expect(why.reason.contains("self-review is off for acme/api"))
            #expect(!why.reason.contains("crow workspace"))
            #expect(!why.reason.contains("--self-review-repo"))
        }
    }

    @Test func selfStartFailsWhenThePendingStatusCantBeSet() throws {
        let s = try SelfScratch(statusExit: 1)
        let reason = refusal {
            _ = try ReviewBodyPost.startSelfReview(
                target: try target(urlA), headSHA: headSHA, selfReviewRepos: ["acme/api"], gh: s.gh)
        }
        #expect(reason?.contains("setting crow/review to pending") == true)
    }

    // MARK: Pieces

    @Test func checkOnlyRunsNoGH() throws {
        let s = try SelfScratch()
        let file = try s.bodyFile(for: urlA, text: body("acme/api#4173", "Approve"))
        try ReviewBodyPost.checkSelfReview(
            bodyFile: file, target: target(urlA), flag: .approve, headSHA: headSHA, selfReviewRepos: optedIn)
        #expect(s.callLog.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file))
    }

    @Test func descriptionFallsBackToTheVerdictWithoutCounts() {
        #expect(ReviewBodyPost.statusDescription(body: "**Recommendation:** Approve\n", flag: .approve) == "Approve")
        #expect(ReviewBodyPost.statusDescription(
            body: "**Recommendation:** Request Changes — driven by [1 Red, 0 Yellow, 0 Green] findings.",
            flag: .requestChanges) == "Request Changes: 1 Red, 0 Yellow, 0 Green findings")
    }

    @Test func gheHostsAskTheirOwnHost() throws {
        let t = try target("https://ghe.example.com/acme/api/pull/7")
        #expect(t.host == "ghe.example.com")
        #expect(t.repoSlug == "acme/api")
    }

    @Test func optInMatchesTheWorkspacesGlobs() {
        #expect(ReviewBodyPost.selfReviewOptedIn(repoSlug: "dgershman/pndr", patterns: ["dgershman/pndr"]))
        #expect(ReviewBodyPost.selfReviewOptedIn(repoSlug: "DGershman/Pndr", patterns: ["dgershman/*"]))
        #expect(!ReviewBodyPost.selfReviewOptedIn(repoSlug: "dgershman/pndr", patterns: ["corveil/*"]))
        #expect(!ReviewBodyPost.selfReviewOptedIn(repoSlug: "", patterns: ["*"]))
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "rm", selfReviewRepos: ["dgershman/pndr"]),
            WorkspaceInfo(name: "Corveil"),
        ])
        #expect(config.selfReviews(repoSlug: "dgershman/pndr"))
        #expect(!config.selfReviews(repoSlug: "corveil/crow"))
    }
}
