import ArgumentParser
import CrowIPC
import Foundation

// MARK: - crow merge-train (crow#1978)

public struct MergeTrainCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "merge-train",
        abstract: "Show the merge train's plan for each repo's Ship PRs, beside what happened (trial)",
        discussion: """
        One train per repo plans every branch update, ci:full and merge of its \
        Ship PRs, approved ones first, one at a time where the base takes only \
        up-to-date branches. In this version it runs in shadow: it logs the plan \
        and changes nothing on GitHub. A trial, off by default: crow flag on \
        merge.trainShadow. See docs/merge-train.md.
        """,
        subcommands: [MergeTrainStatus.self, MergeTrainCompare.self]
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
        red_checks or stale_approval. next_step is what the train would do now. \
        merged lists the last 24 hours. repos is empty while the trial is off.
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
