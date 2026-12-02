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
            """
    )
    @Option(name: .long, help: "Pull request URL (https://<host>/<owner>/<repo>/pull/<N>)") var pr: String
    @Option(name: .long, help: "The body_file `crow review body-dir` printed") var bodyFile: String
    @Flag(help: "The verdict: --approve or --request-changes (never a comment)") var verdict: Verdict
    @Flag(name: .long, help: "Run every check and print the result, but don't post") var checkOnly = false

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
    }

    public func run() throws {
        guard let target = ReviewBodyPost.Target(prURL: pr) else { throw ExitCode.validationFailure }
        let flag = verdict.flag
        do {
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
}
