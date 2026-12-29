import ArgumentParser
import CrowIPC
import Foundation

// The CI queue controller (crow#1787, experimental) as CLI verbs: the
// Settings → Experimental toggle, the queue view on the Merge train page, and
// every button on the queue's notifications. `status` reads `get-ci-queue`, `set` writes
// `ciQueue.enabled` through `ci-queue-set`, and the rest are one
// `ci-queue-control` action each, so a button and its verb run the same code.

// MARK: - crow ci-queue

public struct CIQueue: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "ci-queue",
        abstract: "Serialize the ci:full suite across session PRs (experimental)",
        discussion: """
        Experimental and off by default. While on, crowd keeps at most one queued \
        session PR per CI Gate repo carrying ci:full (the holder), strips it from \
        the others, and labels the next ready PR (updated from its base first) when \
        the holder merges, with no agent in the loop. Queued means: an open PR of an \
        active or in-review work session, on that session's branch, carrying \
        crow:merge, in a repo that follows the CI Gate convention. Other PRs are \
        reported, never touched.

        Decisions only you can make (a holder lost ci:full, a failure got no fix, \
        a session PR has no crow:merge, a green PR won't merge) arrive as \
        ciQueueDecision notifications, with their buttons on the Merge train page; \
        each button is one of these verbs. Hold, order, let-run and stop choices live in \
        {devRoot}/.claude/ci-queues/{owner}-{name}.json. See docs/ci-queue-controller.md.
        """,
        subcommands: [
            CIQueueStatus.self, CIQueueSet.self, CIQueueHold.self, CIQueueRelease.self,
            CIQueueOrder.self, CIQueueStop.self, CIQueueStart.self, CIQueueLetRun.self,
            CIQueueAck.self, CIQueueRelabel.self, CIQueueLeave.self,
        ]
    )

    public init() {}
}

/// `owner/name`, as the queue files and GitHub spell it.
func validateCIQueueRepo(_ repo: String) throws {
    let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, parts.allSatisfy({ part in
        !part.isEmpty && part != "." && part != ".."
            && part.allSatisfy { $0.isLetter || $0.isNumber || "_.-".contains($0) }
    }) else {
        throw ValidationError("--repo must be owner/name (got \(repo))")
    }
}

struct CIQueueRepoArgs: ParsableArguments {
    @Option(name: .customLong("repo"), help: "The repo, as owner/name")
    var repo: String

    func validate() throws { try validateCIQueueRepo(repo) }
}

struct CIQueuePRArgs: ParsableArguments {
    @Option(name: .customLong("repo"), help: "The repo, as owner/name")
    var repo: String

    @Option(name: .customLong("pr"), help: "The PR number")
    var pr: Int

    func validate() throws {
        try validateCIQueueRepo(repo)
        guard pr > 0 else { throw ValidationError("--pr must be a positive PR number") }
    }
}

/// Send one `ci-queue-control` action and print the receipt.
func runCIQueueAction(_ action: String, repo: String, pr: Int?) throws {
    var params: [String: JSONValue] = ["action": .string(action), "repo": .string(repo)]
    if let pr { params["pr"] = .int(pr) }
    printJSON(try rpc("ci-queue-control", params: params))
}

public struct CIQueueStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show each repo's CI queue: holder, order, why PRs aren't ready, open decisions",
        discussion: """
        Reads crowd's last pass (every minute, sooner while a PR is being \
        advanced). enabled is the ciQueue.enabled setting; repos is empty while it \
        is off. ignored lists the session PR links the queue doesn't take, with \
        the reason. decisions lists the questions waiting on you, each with the \
        verb that answers it (cli).
        """
    )

    @Option(name: .customLong("repo"), help: "Show one repo only (owner/name)")
    var repo: String?

    public init() {}

    public func validate() throws {
        if let repo { try validateCIQueueRepo(repo) }
    }

    public func run() throws {
        var params: [String: JSONValue] = [:]
        if let repo { params["repo"] = .string(repo) }
        printJSON(try rpc("get-ci-queue", params: params))
    }
}

public struct CIQueueSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Turn the CI queue controller on or off",
        discussion: """
        Writes ciQueue.enabled in config.json, the Settings → Experimental toggle. \
        Off stops every queue write at once and leaves each PR as it is (at most \
        one ci:full per repo). No restart needed.
        """
    )

    @Option(name: .customLong("enabled"), help: "Serialize the ci:full suite across session PRs (true or false)")
    var enabled: Bool

    public init() {}

    public func run() throws {
        printJSON(try rpc("ci-queue-set", params: ["enabled": .bool(enabled)]))
    }
}

public struct CIQueueHold: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "hold",
        abstract: "Hold a PR: never labeled, and stripped if it carries ci:full",
        discussion: "The \"Skip\" answer to a holder whose ci:full was removed or whose failure got no fix: the queue moves on to the next PR."
    )
    @OptionGroup var args: CIQueuePRArgs
    public init() {}
    public func run() throws { try runCIQueueAction("hold", repo: args.repo, pr: args.pr) }
}

public struct CIQueueRelease: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "release",
        abstract: "Release a PR: off hold, back from let-run or merged-by-hand, into the queue"
    )
    @OptionGroup var args: CIQueuePRArgs
    public init() {}
    public func run() throws { try runCIQueueAction("release", repo: args.repo, pr: args.pr) }
}

public struct CIQueueOrder: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "order",
        abstract: "Move a PR to the front of its repo's queue",
        discussion: "The rest stay oldest first. The PR runs next once the holder merges, if it's ready."
    )
    @OptionGroup var args: CIQueuePRArgs
    public init() {}
    public func run() throws { try runCIQueueAction("order", repo: args.repo, pr: args.pr) }
}

public struct CIQueueStop: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Stop one repo's queue: no more queue writes there",
        discussion: "Every PR is left as it is. crow ci-queue start resumes it. To stop every repo, use crow ci-queue set --enabled false."
    )
    @OptionGroup var args: CIQueueRepoArgs
    public init() {}
    public func run() throws { try runCIQueueAction("stop", repo: args.repo, pr: nil) }
}

public struct CIQueueStart: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Resume a stopped repo's queue"
    )
    @OptionGroup var args: CIQueueRepoArgs
    public init() {}
    public func run() throws { try runCIQueueAction("start", repo: args.repo, pr: nil) }
}

public struct CIQueueLetRun: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "let-run",
        abstract: "Let a PR run outside the queue: ci:full back on, never stripped, never labeled",
        discussion: """
        The rule for a PR you labeled by hand (for early signal before approval): \
        you and the coder sessions share one GitHub identity, so the queue can't \
        tell your label from an approval's. It strips any queued PR that isn't the \
        holder and tells you; let-run is the answer. crow ci-queue release puts it \
        back in the queue.
        """
    )
    @OptionGroup var args: CIQueuePRArgs
    public init() {}
    public func run() throws { try runCIQueueAction("let-run", repo: args.repo, pr: args.pr) }
}

public struct CIQueueAck: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "ack",
        abstract: "Keep waiting on the holder's failed suite for another 45 minutes",
        discussion: "The \"Keep waiting\" answer when a failed holder gets no new commit in 45 minutes."
    )
    @OptionGroup var args: CIQueuePRArgs
    public init() {}
    public func run() throws { try runCIQueueAction("ack", repo: args.repo, pr: args.pr) }
}

public struct CIQueueRelabel: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "relabel",
        abstract: "Re-add ci:full to a PR and make it the holder",
        discussion: "The \"Re-add\" answer when someone removed ci:full from the holder. The queue never re-adds it on its own."
    )
    @OptionGroup var args: CIQueuePRArgs
    public init() {}
    public func run() throws { try runCIQueueAction("relabel", repo: args.repo, pr: args.pr) }
}

public struct CIQueueLeave: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "leave",
        abstract: "Put a session's PR on Hold: the queue and the rest of Crow leave it alone",
        discussion: "The same as crow set-autonomy --session <uuid> hold. To queue the PR instead, set it to ship."
    )
    @OptionGroup var args: CIQueuePRArgs
    public init() {}
    public func run() throws { try runCIQueueAction("leave", repo: args.repo, pr: args.pr) }
}
