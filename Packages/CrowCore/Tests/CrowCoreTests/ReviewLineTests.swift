import Foundation
import Testing
@testable import CrowCore

/// `crow review line` (crow#1816): the PR body's review line, composed and
/// swapped by code instead of copied by the model.
@Suite("Review line")
struct ReviewLineTests {
    private let url = "https://github.com/acme/app/pull/9"

    // MARK: - Compose

    @Test func lineSaysAgentRoundDiffBaselineAndVerdict() {
        let line = ReviewLine.compose(
            agent: "Codex", round: 2, budget: 3,
            size: ReviewLine.DiffSize(files: 4, additions: 150, deletions: 40),
            baseline: ReviewDiffBaseline(round: 1, lines: 120), verdict: .requestChanges)
        #expect(line == "<!-- crow:review-line --> **Crow review:** Codex · round 2 of 3 · diff 4 files, +150 −40 (round 1: 120 lines) · Request Changes")
    }

    @Test func lineSaysWhatItDoesNotKnow() {
        let line = ReviewLine.compose(
            agent: "Claude Code", round: nil, budget: 3, size: nil, baseline: nil, verdict: .growthStop)
        #expect(line == "<!-- crow:review-line --> **Crow review:** Claude Code · round n/a · diff size unknown (no baseline) · Request Changes (growth stop)")
    }

    /// An agent name can't break the line onto a second one.
    @Test func agentNameStaysOnOneLine() {
        let line = ReviewLine.compose(
            agent: "Codex\nInjected", round: 1, budget: 3,
            size: ReviewLine.DiffSize(files: 1, additions: 1, deletions: 0),
            baseline: ReviewDiffBaseline(round: 1, lines: 1), verdict: .approve)
        #expect(!line.contains("\n"))
        #expect(line.contains("Codex Injected · round 1 of 3 · diff 1 file, +1 −0"))
        let crlf = ReviewLine.compose(
            agent: "Codex\r\nInjected", round: nil, budget: 3, size: nil, baseline: nil, verdict: .approve)
        #expect(!crlf.utf8.contains(UInt8(ascii: "\n")) && !crlf.utf8.contains(UInt8(ascii: "\r")))
    }

    // MARK: - Swap

    /// A body saved from GitHub's web UI has `\r\n` endings. In Swift `\r\n`
    /// is one `Character`, so the swap splits on the `\n` byte; a
    /// character-wise split missed the line on Linux and appended a second one.
    @Test func swapReplacesTheMarkedLineAndNothingElse() {
        let body = "Closes #9\r\n\r\nSome text.\r\n<!-- crow:review-line --> old\r\nTail"
        let swapped = ReviewLine.replacing(in: body, with: "<!-- crow:review-line --> new")
        let expected = "Closes #9\r\n\r\nSome text.\r\n<!-- crow:review-line --> new\r\nTail"
        #expect(swapped == expected)
        #expect(Array(swapped.utf8) == Array(expected.utf8))
    }

    @Test func swapAddsTheLineAfterABlankLineWhenThereIsNone() {
        let line = "<!-- crow:review-line --> new"
        #expect(ReviewLine.replacing(in: "Closes #9", with: line) == "Closes #9\n\n\(line)")
        #expect(ReviewLine.replacing(in: "Closes #9\n", with: line) == "Closes #9\n\n\(line)")
        #expect(Array(ReviewLine.replacing(in: "Closes #9\r\n", with: line).utf8)
            == Array("Closes #9\r\n\n\(line)".utf8))
        #expect(ReviewLine.replacing(in: "", with: line) == line)
    }

    @Test func swapDropsExtraMarkedLines() {
        let body = "A\n<!-- crow:review-line --> one\nB\n  <!-- crow:review-line --> two\nC"
        #expect(ReviewLine.replacing(in: body, with: "<!-- crow:review-line --> new")
            == "A\n<!-- crow:review-line --> new\nB\nC")
    }

    // MARK: - gh pr view

    @Test func viewReadsBodyAndSize() {
        let view = ReviewLineUpdate.parseView(
            #"{"body":"Hi","additions":150,"deletions":40,"changedFiles":4}"#)
        #expect(view == ReviewLineUpdate.View(
            body: "Hi", size: ReviewLine.DiffSize(files: 4, additions: 150, deletions: 40)))
        #expect(ReviewLineUpdate.parseView(#"{"body":null}"#)
            == ReviewLineUpdate.View(body: "", size: nil))
        #expect(ReviewLineUpdate.parseView("not json") == nil)
    }

    // MARK: - Update, against a fake gh

    @Test func updateSwapsTheLineAndSavesTheBody() throws {
        let scratch = try FakeGH(view: #"{"body":"Closes #9\n\n<!-- crow:review-line --> old","additions":150,"deletions":40,"changedFiles":4}"#)
        let target = try #require(ReviewBodyPost.Target(prURL: url))
        let updated = try ReviewLineUpdate.update(
            target: target, round: 1, budget: 5, baseline: ReviewDiffBaseline(round: 1, lines: 190), verdict: .approve,
            agent: "Codex", gh: scratch.gh, tmpParent: scratch.tmp)
        #expect(updated.changed)
        #expect(updated.line.contains("round 1 of 5"))
        #expect(scratch.saved == "Closes #9\n\n\(updated.line)")
        #expect(scratch.calls.first == "pr view \(url) --json body,additions,deletions,changedFiles")
        #expect(scratch.calls.last?.hasPrefix("pr edit \(url) --body-file ") == true)
        // The private directory is gone afterwards.
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.tmp).isEmpty)
    }

    /// crow#1885: the `M` of `--round N/M` carries the workspace budget, so
    /// the line uses it.
    @Test func updateUsesTheBudgetCrowPassed() throws {
        let scratch = try FakeGH(view: #"{"body":"Closes #9","additions":10,"deletions":2,"changedFiles":1}"#)
        let target = try #require(ReviewBodyPost.Target(prURL: url))
        let updated = try ReviewLineUpdate.update(
            target: target, round: 2, budget: 2, baseline: nil, verdict: .requestChanges,
            agent: "Codex", gh: scratch.gh, tmpParent: scratch.tmp)
        #expect(updated.line.contains("round 2 of 2"))
    }

    /// crow#1894: a repo with no round budget. The line says "round N", never
    /// a guessed "of 3" or "of 5".
    @Test func updateWithNoBudgetSaysOnlyTheRound() throws {
        let scratch = try FakeGH(view: #"{"body":"Closes #9","additions":10,"deletions":2,"changedFiles":1}"#)
        let target = try #require(ReviewBodyPost.Target(prURL: url))
        let updated = try ReviewLineUpdate.update(
            target: target, round: 6, baseline: nil, verdict: .approve,
            agent: "Codex", gh: scratch.gh, tmpParent: scratch.tmp)
        #expect(updated.line.contains("Codex · round 6 · diff 1 file"))
        #expect(!updated.line.contains(" of "))
    }

    @Test func updateSavesNothingWhenTheLineIsAlreadyThere() throws {
        let line = ReviewLine.compose(
            agent: "Codex", round: 2, budget: 3, size: ReviewLine.DiffSize(files: 4, additions: 150, deletions: 40),
            baseline: ReviewDiffBaseline(round: 1, lines: 120), verdict: .approve)
        let body = "Closes #9\n\n\(line)"
        let json = String(data: try JSONSerialization.data(withJSONObject: [
            "body": body, "additions": 150, "deletions": 40, "changedFiles": 4,
        ]), encoding: .utf8)!
        let scratch = try FakeGH(view: json)
        let updated = try ReviewLineUpdate.update(
            target: try #require(ReviewBodyPost.Target(prURL: url)), round: 2, budget: 3,
            baseline: ReviewDiffBaseline(round: 1, lines: 120), verdict: .approve,
            agent: "Codex", gh: scratch.gh, tmpParent: scratch.tmp)
        #expect(!updated.changed)
        #expect(scratch.calls.count == 1)
    }

    @Test func aFailedEditIsARefusal() throws {
        let scratch = try FakeGH(view: #"{"body":"x","additions":1,"deletions":0,"changedFiles":1}"#, editExit: 1)
        let target = try #require(ReviewBodyPost.Target(prURL: url))
        #expect(throws: ReviewBodyPost.Refusal.self) {
            try ReviewLineUpdate.update(
                target: target, round: 1, baseline: nil,
                verdict: .approve, agent: "Codex", gh: scratch.gh, tmpParent: scratch.tmp)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.tmp).isEmpty)
    }
}

/// A fake GitHub CLI (`fake-gh`, not `gh`: a script under a real tool's name
/// trips Parental Controls, CROW-1641). `pr view` prints `view`; `pr edit`
/// copies the body file it is given to `saved`. Every call's arguments go to
/// `calls`.
private final class FakeGH: Sendable {
    let root: String
    let tmp: String
    let gh: String
    private let savedPath: String
    private let callsPath: String

    init(view: String, editExit: Int32 = 0) throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("crow-1816-line-\(UUID().uuidString)")
        tmp = (root as NSString).appendingPathComponent("tmp")
        gh = (root as NSString).appendingPathComponent("fake-gh")
        savedPath = (root as NSString).appendingPathComponent("saved")
        callsPath = (root as NSString).appendingPathComponent("calls")
        let viewPath = (root as NSString).appendingPathComponent("view.json")
        let fm = FileManager.default
        try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        try view.write(toFile: viewPath, atomically: true, encoding: .utf8)
        let script = """
            #!/bin/sh
            echo "$*" >> "\(callsPath)"
            if [ "$2" = "view" ]; then cat "\(viewPath)"; exit 0; fi
            if [ "$2" = "edit" ]; then cat "$5" > "\(savedPath)"; exit \(editExit); fi
            exit 2
            """
        try script.write(toFile: gh, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    var saved: String? { try? String(contentsOfFile: savedPath, encoding: .utf8) }
    var calls: [String] {
        ((try? String(contentsOfFile: callsPath, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
}
