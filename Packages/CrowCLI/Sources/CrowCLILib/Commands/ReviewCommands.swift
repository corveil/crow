import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

/// Parent command for review-clone verbs: `crow review <subcommand>`.
public struct Review: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "review",
        abstract: "Act on a PR review session's clone",
        subcommands: [
            ReviewRestrip.self,
            ReviewBodyDir.self,
            ReviewPost.self,
            ReviewSelfStart.self,
            ReviewLineCommand.self,
        ]
    )

    public init() {}
}

/// Remove PR-supplied harness config from a review clone (CROW-1492).
public struct ReviewRestrip: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "restrip",
        abstract: "Remove PR-supplied harness config from a review session's clone",
        discussion: """
            Run right after `gh pr checkout` in a review session. Checkout restores \
            the PR head's harness config (.cursor, .grok, .agents, .gemini, .muse, \
            .codex, .mcp.json, .claude/settings.json, .claude/settings.local.json), \
            and this removes it again (CROW-960).

            The daemon does the removal, outside the agent's sandbox, because \
            Claude Code's sandbox blocks writes to .claude/settings*.json. It acts \
            only on the session's own clone under {devRoot}/crow-reviews/, and \
            refuses any other kind of session. Working tree only: the files stay in \
            git, so `git show HEAD:<path>` still shows them. It never deletes \
            .claude/ itself.

            After removing, it checks every path again. If anything is left, it \
            exits non-zero with the paths and reasons, and the review must stop.
            """
    )
    @Option(name: .long, help: "Review session UUID (usually \"$CROW_SESSION_ID\")") var session: String

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
    }

    public func run() throws {
        let result = try rpc("review-restrip", params: ["session_id": .string(session)])
        printJSON(result)
    }
}

/// Make a private directory for one review's body (CROW-1543).
///
/// CLI-local, no RPC: the directory is the agent user's own, under its
/// `$TMPDIR`. See `ReviewBodyPost`.
public struct ReviewBodyDir: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "body-dir",
        abstract: "Make a private directory for one PR review's body",
        discussion: """
            Creates a new directory under $TMPDIR (mode 0700, random name) and \
            records the PR in it. Write the review body to the printed body_file, \
            then post it with `crow review post`, which refuses a body from any \
            other PR's directory. Every review gets its own directory, so two \
            reviews that overlap can't post each other's text.
            """
    )
    @Option(name: .long, help: "Pull request URL (https://<host>/<owner>/<repo>/pull/<N>)") var pr: String
    @Option(name: .long, help: "Review session UUID, used in the directory name (usually \"$CROW_SESSION_ID\")") var session: String?

    public init() {}

    public func validate() throws {
        guard ReviewBodyPost.Target(prURL: pr) != nil else {
            throw ValidationError("--pr must be a pull request URL, https://<host>/<owner>/<repo>/pull/<N>")
        }
        if let session, !session.isEmpty { try validateUUID(session, label: "session UUID") }
    }

    public func run() throws {
        guard let target = ReviewBodyPost.Target(prURL: pr) else { throw ExitCode.validationFailure }
        let parent = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        do {
            let dir = try ReviewBodyPost.makeBodyDirectory(for: target, sessionID: session, in: parent)
            printJSON([
                "dir": .string(dir),
                "body_file": .string((dir as NSString).appendingPathComponent(ReviewBodyPost.bodyName)),
                "target": .string(target.ref),
            ])
        } catch let refusal as ReviewBodyPost.Refusal {
            FileHandle.standardError.write(Data("crow: \(refusal.reason)\n".utf8))
            throw ExitCode.failure
        }
    }
}

/// Check a review body against its PR and verdict, then post it (CROW-1543).
///
/// CLI-local, no RPC: it runs `gh pr review` with the agent's own `gh`, the
/// same call the skill made before, behind the checks in `ReviewBodyPost`.
public struct ReviewPost: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "post",
        abstract: "Check a review body against its PR and verdict, then post it with gh pr review",
        discussion: """
            Posts only when the body file is the one `crow review body-dir` made \
            for this PR, the body has exactly one `**Recommendation:** Approve` or \
            `**Recommendation:** Request Changes` line matching the flag, and \
            exactly one `**PR:** owner/repo#N` line naming this PR. Otherwise it \
            prints `REFUSED to post:` and why, exits non-zero, calls nothing and \
            keeps the file. After a successful post it removes the body directory.

            With --self-review --head-sha <sha> (CROW-1766), for a PR the gh viewer \
            wrote in a repo a workspace opts in with --self-review-repo: the same \
            checks, then `gh pr review --comment` and the crow/review commit status \
            on that SHA, success for --approve and failure for --request-changes. \
            It refuses a PR someone else wrote and a repo no workspace opts in.
            """
    )
    @Option(name: .long, help: "Pull request URL (https://<host>/<owner>/<repo>/pull/<N>)") var pr: String
    @Option(name: .long, help: "The body_file `crow review body-dir` printed") var bodyFile: String
    @Flag(help: "The verdict: --approve or --request-changes (never a comment)") var verdict: Verdict
    @Flag(name: .long, help: "Run every check and print the result, but don't post") var checkOnly = false
    @Flag(name: .long, help: "Your own PR in a self-review repo: post a comment review and set the crow/review status (needs --head-sha)")
    var selfReview = false
    @Option(name: .long, help: "With --self-review: the full SHA of the commit the review read")
    var headSha: String?

    public enum Verdict: String, EnumerableFlag {
        case approve
        case requestChanges

        var flag: ReviewBodyPost.Flag {
            switch self {
            case .approve: return .approve
            case .requestChanges: return .requestChanges
            }
        }
    }

    public init() {}

    public func validate() throws {
        guard ReviewBodyPost.Target(prURL: pr) != nil else {
            throw ValidationError("--pr must be a pull request URL, https://<host>/<owner>/<repo>/pull/<N>")
        }
        if selfReview {
            guard let headSha else { throw ValidationError("--self-review needs --head-sha <the SHA the review read>") }
            guard ReviewBodyPost.normalizedHeadSHA(headSha) != nil else {
                throw ValidationError("--head-sha must be a full 40-character commit SHA")
            }
        } else if headSha != nil {
            throw ValidationError("--head-sha is only for --self-review")
        }
    }

    public func run() throws {
        guard let target = ReviewBodyPost.Target(prURL: pr) else { throw ExitCode.validationFailure }
        let flag = verdict.flag
        do {
            if selfReview, let headSha {
                try runSelfReview(target: target, flag: flag, headSHA: headSha)
                return
            }
            if checkOnly {
                try ReviewBodyPost.check(bodyFile: bodyFile, target: target, flag: flag)
                printJSON(["ok": .bool(true), "posted": .bool(false), "target": .string(target.ref), "flag": .string(flag.rawValue)])
                return
            }
            guard let gh = ReviewBodyPost.findGH() else {
                throw ReviewBodyPost.Refusal("gh is not on PATH; the body is kept at \(bodyFile)")
            }
            let posted = try ReviewBodyPost.post(bodyFile: bodyFile, target: target, flag: flag, gh: gh)
            printJSON([
                "ok": .bool(true),
                "posted": .bool(true),
                "target": .string(target.ref),
                "flag": .string(flag.rawValue),
                "gh_output": .string(posted.ghOutput),
                "body_dir_removed": .bool(posted.directoryRemoved),
            ])
        } catch let refusal as ReviewBodyPost.Refusal {
            FileHandle.standardError.write(Data("crow: REFUSED to post: \(refusal.reason)\n".utf8))
            throw ExitCode.failure
        }
    }

    private func runSelfReview(target: ReviewBodyPost.Target, flag: ReviewBodyPost.Flag, headSHA: String) throws {
        let patterns = try selfReviewRepoPatterns()
        if checkOnly {
            try ReviewBodyPost.checkSelfReview(
                bodyFile: bodyFile, target: target, flag: flag, headSHA: headSHA, selfReviewRepos: patterns)
            printJSON([
                "ok": .bool(true), "posted": .bool(false), "target": .string(target.ref),
                "flag": .string(flag.rawValue), "self_review": .bool(true),
            ])
            return
        }
        guard let gh = ReviewBodyPost.findGH() else {
            throw ReviewBodyPost.Refusal("gh is not on PATH; the body is kept at \(bodyFile)")
        }
        let posted = try ReviewBodyPost.postSelfReview(
            bodyFile: bodyFile, target: target, flag: flag, headSHA: headSHA, selfReviewRepos: patterns, gh: gh)
        printJSON([
            "ok": .bool(true),
            "posted": .bool(true),
            "target": .string(target.ref),
            "flag": .string(flag.rawValue),
            "self_review": .bool(true),
            "event": .string("--comment"),
            "status_context": .string(ReviewBodyPost.selfReviewContext),
            "status_state": .string(posted.state.rawValue),
            "status_description": .string(posted.description),
            "head_sha": .string(posted.headSHA),
            "gh_output": .string(posted.ghOutput),
            "body_dir_removed": .bool(posted.directoryRemoved),
        ])
    }
}

/// Every workspace's `self_review_repos` (CROW-1766), read from the daemon.
///
/// The one daemon call the review verbs make: the opt-in lives in the
/// workspace config, which only `crowd` reads. A daemon it can't reach is a
/// refusal, never "opted in".
func selfReviewRepoPatterns() throws -> [String] {
    let result: [String: JSONValue]
    do {
        result = try rpc("workspace-list")
    } catch {
        throw ReviewBodyPost.Refusal("could not read the workspaces' self-review repos from the Crow daemon: \(error)")
    }
    return (result["workspaces"]?.arrayValue ?? []).flatMap { workspace in
        (workspace.objectValue?["self_review_repos"]?.arrayValue ?? []).compactMap(\.stringValue)
    }
}

/// Start a review of your own PR: mark `crow/review` pending (CROW-1766).
///
/// CLI-local like `body-dir` and `post`, except for reading the workspaces'
/// opt-in from the daemon. See `ReviewBodyPost`.
public struct ReviewSelfStart: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "self-start",
        abstract: "If this review is of your own PR in a self-review repo, set crow/review to pending",
        discussion: """
            Run after `gh pr checkout` and `crow review restrip`, with --head-sha \
            set to the commit the review will read (`git rev-parse HEAD`). When a \
            workspace opts the repo in with --self-review-repo and the gh viewer \
            wrote the PR, it sets the crow/review commit status to pending on that \
            SHA and prints "self_review": true; post the review later with \
            `crow review post --self-review --head-sha <the same SHA>`. Otherwise \
            it sets nothing and prints "self_review": false with the reason. With \
            "own_pr": false, someone else wrote the PR: post with --approve or \
            --request-changes as usual. With "own_pr": true, the viewer wrote it \
            and self-review is off for the repo: stop the review. If gh or the daemon \
            can't answer, or the status can't be set, it exits non-zero.
            """
    )
    @Option(name: .long, help: "Pull request URL (https://<host>/<owner>/<repo>/pull/<N>)") var pr: String
    @Option(name: .long, help: "The full SHA of the commit the review will read") var headSha: String

    public init() {}

    public func validate() throws {
        guard ReviewBodyPost.Target(prURL: pr) != nil else {
            throw ValidationError("--pr must be a pull request URL, https://<host>/<owner>/<repo>/pull/<N>")
        }
        guard ReviewBodyPost.normalizedHeadSHA(headSha) != nil else {
            throw ValidationError("--head-sha must be a full 40-character commit SHA")
        }
    }

    public func run() throws {
        guard let target = ReviewBodyPost.Target(prURL: pr) else { throw ExitCode.validationFailure }
        do {
            let patterns = try selfReviewRepoPatterns()
            guard let gh = ReviewBodyPost.findGH() else { throw ReviewBodyPost.Refusal("gh is not on PATH") }
            switch try ReviewBodyPost.startSelfReview(
                target: target, headSHA: headSha, selfReviewRepos: patterns, gh: gh) {
            case .started(let identity, let sha):
                printJSON([
                    "self_review": .bool(true),
                    "target": .string(target.ref),
                    "head_sha": .string(sha),
                    "author": .string(identity.author),
                    "status_context": .string(ReviewBodyPost.selfReviewContext),
                    "status_state": .string(ReviewBodyPost.StatusState.pending.rawValue),
                ])
            case .notSelfReview(let why):
                var ownPR = false
                if case .ownPRNotOptedIn = why { ownPR = true }
                printJSON([
                    "self_review": .bool(false),
                    "own_pr": .bool(ownPR),
                    "target": .string(target.ref),
                    "reason": .string(why.reason),
                ])
            }
        } catch let refusal as ReviewBodyPost.Refusal {
            FileHandle.standardError.write(Data("crow: \(refusal.reason)\n".utf8))
            throw ExitCode.failure
        }
    }
}

/// Rewrite the PR body's review line after a round (crow#1816).
///
/// CLI-local like `body-dir` and `post`: the agent's own `gh` reads the PR and
/// saves the body, behind `ReviewLineUpdate`. The values are crowd's, passed
/// through from the review's own arguments; the command measures the diff
/// itself and takes the budget from `--round`.
public struct ReviewLineCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "line",
        abstract: "Write this round's review line into the PR body",
        discussion: """
            Reads the PR with `gh pr view`, replaces the line that starts with \
            `<!-- crow:review-line -->` (or adds one at the end), and saves the body \
            with `gh pr edit --body-file`, changing nothing else. The line names the \
            reviewing agent, the round and the PR's round budget (the M of --round \
            N/M, which carries the workspace's budget; --round N, with no M, means the \
            repo has no budget and the line says "round N"), the diff size, the growth stop's \
            baseline and the verdict. Pass --round and --baseline exactly as Crow passed them to \
            the review. Nothing reads the line back: Crow keeps the round count and \
            the baseline itself. Exits non-zero when gh can't read or save the PR.
            """
    )
    @Option(name: .long, help: "Pull request URL (https://<host>/<owner>/<repo>/pull/<N>)") var pr: String
    @Option(name: .long, help: "The round Crow passed to the review: N/M with a round budget, N without one") var round: String?
    @Option(name: .long, help: "The baseline Crow passed to the review, <lines>@<round>") var baseline: String?
    @Flag(help: "The round's verdict") var verdict: Verdict
    @Option(name: .long, help: "The reviewing agent's name (default: from CROW_AGENT_DISPLAY_NAME / CROW_AGENT_KIND)")
    var agent: String?

    public enum Verdict: String, EnumerableFlag {
        case approve
        case requestChanges
        case growthStop

        var line: ReviewLine.Verdict {
            switch self {
            case .approve: return .approve
            case .requestChanges: return .requestChanges
            case .growthStop: return .growthStop
            }
        }
    }

    public init() {}

    /// The round number from `N/M` or `N`, or nil when `text` is neither.
    static func roundNumber(_ text: String) -> Int? {
        roundAndBudget(text)?.round
    }

    /// The budget from `N/M` (crow#1885), or nil for `N`, a round with no
    /// budget (crow#1894), and for anything else.
    static func roundBudget(_ text: String) -> Int? {
        roundAndBudget(text)?.budget
    }

    private static func roundAndBudget(_ text: String) -> (round: Int, budget: Int?)? {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let round = Int(parts[0]), round >= 1 else { return nil }
        guard parts.count == 2 else { return (round, nil) }
        guard let budget = Int(parts[1]), budget >= 1 else { return nil }
        return (round, budget)
    }

    public func validate() throws {
        guard ReviewBodyPost.Target(prURL: pr) != nil else {
            throw ValidationError("--pr must be a pull request URL, https://<host>/<owner>/<repo>/pull/<N>")
        }
        if let round, Self.roundNumber(round) == nil {
            throw ValidationError("--round must be N/M or N, as Crow passed it (e.g. 2/3, or 2 with no budget)")
        }
        if let baseline, ReviewDiffBaseline(token: baseline) == nil {
            throw ValidationError("--baseline must be <lines>@<round>, as Crow passed it (e.g. 120@1)")
        }
    }

    public func run() throws {
        guard let target = ReviewBodyPost.Target(prURL: pr) else { throw ExitCode.validationFailure }
        let environment = ProcessInfo.processInfo.environment
        let name = agent.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? CrowAttribution.agentDisplayName(fromEnvironment: environment)
        let parent = environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
        do {
            guard let gh = ReviewBodyPost.findGH() else { throw ReviewBodyPost.Refusal("gh is not on PATH") }
            let updated = try ReviewLineUpdate.update(
                target: target, round: round.flatMap(Self.roundNumber), budget: round.flatMap(Self.roundBudget),
                baseline: baseline.flatMap { ReviewDiffBaseline(token: $0) }, verdict: verdict.line,
                agent: name, gh: gh, tmpParent: parent)
            printJSON([
                "ok": .bool(true),
                "target": .string(target.ref),
                "line": .string(updated.line),
                "changed": .bool(updated.changed),
            ])
        } catch let refusal as ReviewBodyPost.Refusal {
            FileHandle.standardError.write(Data("crow: \(refusal.reason)\n".utf8))
            throw ExitCode.failure
        }
    }
}
