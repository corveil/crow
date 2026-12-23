import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The review line (crow#1816): one marked line in a PR's body that says where
/// Crow's review loop stands, rewritten after every round.
///
/// `<!-- crow:review-line --> **Crow review:** Codex · round 2 · diff 4 files,
/// +150 −40 (round 1: 120 lines) · Request Changes`
///
/// It is for people reading the PR. Nothing reads it back: crowd keeps the
/// round count and the growth note's baseline in its own ledger
/// (``ReviewRoundLedger``), so an author who edits or drops the line changes
/// nothing but the display.
public enum ReviewLine {
    /// Starts the line, so the next round finds and replaces it.
    public static let marker = "<!-- crow:review-line -->"

    /// The round's verdict, as the line shows it.
    public enum Verdict: String, CaseIterable, Sendable {
        case approve
        case requestChanges = "request-changes"

        public var label: String {
            switch self {
            case .approve: return "Approve"
            case .requestChanges: return "Request Changes"
            }
        }
    }

    /// A PR's diff as GitHub reports it.
    public struct DiffSize: Equatable, Sendable {
        public var files: Int
        public var additions: Int
        public var deletions: Int

        public init(files: Int, additions: Int, deletions: Int) {
            self.files = files
            self.additions = additions
            self.deletions = deletions
        }
    }

    /// The line for one round. `round` is nil for a review Crow didn't
    /// number; `size` nil when GitHub didn't report one; `baseline` nil when
    /// Crow has none. `growthNote` adds that the diff has grown past
    /// ``ReviewGrowth``'s threshold, after a verdict it has no part in.
    public static func compose(
        agent: String, round: Int?, size: DiffSize?, baseline: ReviewDiffBaseline?, verdict: Verdict,
        growthNote: Bool = false
    ) -> String {
        // Per scalar, not per Character: `\r\n` is one Character (see `replacing`).
        let flattened = agent.unicodeScalars.map { CharacterSet.newlines.contains($0) ? " " : $0 }
        let name = String(String.UnicodeScalarView(flattened)).trimmingCharacters(in: .whitespaces)
        let roundText = round.map { "round \($0)" } ?? "round n/a"
        let sizeText = size.map {
            "diff \($0.files) \($0.files == 1 ? "file" : "files"), +\($0.additions) −\($0.deletions)"
        } ?? "diff size unknown"
        let baselineText = baseline.map { "(round \($0.round): \($0.lines) lines)" } ?? "(no baseline)"
        return "\(marker) **Crow review:** \(name.isEmpty ? "unknown agent" : name) · \(roundText) · \(sizeText) \(baselineText) · \(verdict.label)\(growthNote ? " · growth note" : "")"
    }

    /// `body` with its review line replaced by `line`, or `line` added at the
    /// end after a blank line when it has none. Any further marked lines are
    /// dropped. Everything else is kept byte for byte, `\r\n` endings too.
    ///
    /// Lines are split on the `\n` byte, not on `Character`s: in Swift `\r\n`
    /// is one `Character`, so a character-wise split (and Linux Foundation's
    /// `components(separatedBy:)`) never finds the `\n` inside it, and a body
    /// edited on GitHub's web UI, which saves `\r\n`, would get a second line.
    public static func replacing(in body: String, with line: String) -> String {
        let newline = UInt8(ascii: "\n")
        var kept: [String] = []
        var replaced = false
        for bytes in body.utf8.split(separator: newline, omittingEmptySubsequences: false) {
            let existing = String(decoding: bytes, as: UTF8.self)
            guard existing.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(marker) else {
                kept.append(existing)
                continue
            }
            if !replaced {
                kept.append(bytes.last == UInt8(ascii: "\r") ? line + "\r" : line)
                replaced = true
            }
        }
        if replaced { return kept.joined(separator: "\n") }
        if body.isEmpty { return line }
        return body + (body.utf8.last == newline ? "\n" : "\n\n") + line
    }
}

/// `crow review line` (crow#1816): rewrite a PR's review line in one step.
///
/// The review skill used to do it by hand: print the body, copy it into a
/// file with the line swapped, and save it. A long body could change in the
/// copy, and an author's edit made while the review ran was lost. This reads
/// the body and saves it back in two `gh` calls a moment apart, changing only
/// the marked line.
///
/// CLI-local like ``ReviewBodyPost``: `gh` runs with the agent's own
/// credentials, and the body passes through a private `mkdtemp` directory
/// that is removed afterwards.
public enum ReviewLineUpdate {
    public struct Updated: Equatable, Sendable {
        /// The line as written.
        public let line: String
        /// False when the body already had exactly this line, so nothing was
        /// saved.
        public let changed: Bool
    }

    /// What `gh pr view --json body,additions,deletions,changedFiles`
    /// says about the PR.
    struct View: Equatable {
        var body: String
        var size: ReviewLine.DiffSize?
    }

    /// Reads `gh pr view`'s JSON. Nil when it isn't an object. A missing body
    /// is an empty one; a missing count leaves the size unknown.
    static func parseView(_ output: String) -> View? {
        guard let data = output.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let body = object["body"] as? String ?? ""
        var size: ReviewLine.DiffSize?
        if let additions = object["additions"] as? Int, let deletions = object["deletions"] as? Int,
           let files = object["changedFiles"] as? Int {
            size = ReviewLine.DiffSize(files: files, additions: additions, deletions: deletions)
        }
        return View(body: body, size: size)
    }

    /// Reads the PR, writes the line for this round into its body, and saves
    /// the body when it changed.
    ///
    /// Throws a ``ReviewBodyPost/Refusal`` when `gh` fails, for example when
    /// the viewer may not edit the PR.
    public static func update(
        target: ReviewBodyPost.Target, round: Int?, baseline: ReviewDiffBaseline?,
        verdict: ReviewLine.Verdict, growthNote: Bool = false, agent: String, gh: String, tmpParent: String
    ) throws -> Updated {
        let viewed: (status: Int32, stdout: String, stderr: String)
        do {
            viewed = try ReviewBodyPost.runSplit(
                gh, ["pr", "view", target.url, "--json", "body,additions,deletions,changedFiles"])
        } catch {
            throw ReviewBodyPost.Refusal("could not run \(gh): \(error.localizedDescription)")
        }
        guard viewed.status == 0 else {
            throw ReviewBodyPost.Refusal("gh pr view failed (exit \(viewed.status)): \(viewed.stderr)")
        }
        guard let view = parseView(viewed.stdout) else {
            throw ReviewBodyPost.Refusal("gh pr view printed something that isn't the PR's JSON")
        }
        let line = ReviewLine.compose(
            agent: agent, round: round, size: view.size, baseline: baseline, verdict: verdict,
            growthNote: growthNote)
        let body = ReviewLine.replacing(in: view.body, with: line)
        guard body != view.body else { return Updated(line: line, changed: false) }
        try save(body: body, target: target, gh: gh, tmpParent: tmpParent)
        return Updated(line: line, changed: true)
    }

    /// `gh pr edit <url> --body-file <file>`, the file in a fresh private
    /// directory that is removed afterwards.
    private static func save(body: String, target: ReviewBodyPost.Target, gh: String, tmpParent: String) throws {
        var template = Array((tmpParent as NSString)
            .appendingPathComponent("crow-review-line-\(target.number).XXXXXX").utf8CString)
        let made = template.withUnsafeMutableBufferPointer { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            return mkdtemp(base) != nil
        }
        guard made else {
            throw ReviewBodyPost.Refusal(
                "cannot create a directory under \(tmpParent): \(String(cString: strerror(errno)))")
        }
        let dir = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let file = (dir as NSString).appendingPathComponent("pr-body.md")
        defer {
            unlink(file)
            rmdir(dir)
        }
        guard FileManager.default.createFile(
            atPath: file, contents: Data(body.utf8), attributes: [.posixPermissions: 0o600])
        else {
            throw ReviewBodyPost.Refusal("cannot write \(file)")
        }
        let edited: (status: Int32, stdout: String, stderr: String)
        do {
            edited = try ReviewBodyPost.runSplit(gh, ["pr", "edit", target.url, "--body-file", file])
        } catch {
            throw ReviewBodyPost.Refusal("could not run \(gh): \(error.localizedDescription)")
        }
        guard edited.status == 0 else {
            throw ReviewBodyPost.Refusal("gh pr edit failed (exit \(edited.status)): \(edited.stderr)")
        }
    }
}
