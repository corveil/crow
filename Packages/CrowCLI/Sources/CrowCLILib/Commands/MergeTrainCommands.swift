import ArgumentParser
import CrowIPC
import Foundation

// MARK: - crow merge-train (crow#1978, crow#1983)

public struct MergeTrainCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "merge-train",
        abstract: "Merge each repo's Ship PRs as one train, or only plan it",
        discussion: """
        One train per repo takes every branch update, ci:full and merge of its \
        Ship PRs, approved ones first, one at a time where the base takes only \
        up-to-date branches. It does this only in the repos you turn on with crow \
        merge-train set, and nothing else in crowd takes these steps there. \
        Elsewhere it can only plan: with the trial flag merge.trainShadow on, it \
        logs what it would do and changes nothing on GitHub. See \
        docs/merge-train.md.
        """,
        subcommands: [MergeTrainStatus.self, MergeTrainCompare.self, MergeTrainSet.self]
    )

    public init() {}
}

public struct MergeTrainStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show each repo's train: every PR's place, state, next step and why it waits",
        discussion: """
        Reads crowd's last pass (every minute). state is queued, ready, updating, \
        testing, merging or needs_you, and stop says what needs you: conflict, \
        red_checks or stale_approval. next_step is what the train does next, or \
        would do where it only plans. acting_repos are the repos where it acts, and \
        each repo's acting says the same. merged lists the last 24 hours. A repo \
        where the train doesn't act is in repos only while the trial is on.
        """
    )

    @Option(name: .customLong("repo"), help: "Show one repo only (owner/name)")
    var repo: String?

    public init() {}

    public func validate() throws {
        if let repo { try validateCIQueueRepo(repo) }
    }

    public func run() throws {
        printJSON(try rpc("get-merge-train", params: repo.map { ["repo": .string($0)] } ?? [:]))
    }
}

public struct MergeTrainSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Turn the merge train on for a repo, or back to only planning",
        discussion: """
        With --acting true the train updates, labels (ci:full) and merges the \
        repo's Ship PRs. The auto-merge watcher, auto-rebase (but for conflicts) \
        and the CI queue then leave the repo to it, and Merge PR puts a PR at its \
        front. With --acting false they take over again, and the train at most \
        plans. Writes mergeTrain.actingRepos in config.json and takes effect at \
        once, without a restart. If several people run Crow on one repo, each \
        train sees only its own Crow's PRs.
        """
    )

    @Option(name: .customLong("repo"), help: "The repo (owner/name)")
    var repo: String

    @Option(name: .customLong("acting"), help: "Whether the train acts in the repo (true or false)")
    var acting: Bool

    public init() {}

    public func validate() throws { try validateCIQueueRepo(repo) }

    public func run() throws {
        printJSON(try rpc("merge-train-set", params: ["repo": .string(repo), "acting": .bool(acting)]))
    }
}

public struct MergeTrainCompare: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "compare",
        abstract: "Compare what the merge train planned with what happened, per PR",
        discussion: """
        planned and happened have the suites per merged PR for the PRs both sides \
        have numbers for (compared). merges_refused counts merges the gate \
        stopped right before the train would have planned them. forced_suites are \
        ones another PR's merge out of turn cost, which the train would not have \
        made. What happened is read every minute, so a suite that started and was \
        replaced within one can be missed: crow get-merge-numbers has the exact \
        counts.
        """
    )

    @Option(name: .customLong("repo"), help: "Compare one repo only (owner/name)")
    var repo: String?

    @Option(name: .customLong("days"), help: "How far back to look, 1 to 14 days")
    var days: Int = 7

    public init() {}

    public func validate() throws {
        if let repo { try validateCIQueueRepo(repo) }
        guard (1...14).contains(days) else { throw ValidationError("--days must be 1 to 14") }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["days": .int(days)]
        if let repo { params["repo"] = .string(repo) }
        printJSON(try rpc("get-merge-train-comparison", params: params))
    }
}
