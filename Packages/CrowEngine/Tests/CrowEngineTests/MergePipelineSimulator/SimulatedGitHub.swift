import CrowCore
import CrowGit
import CrowProvider
import Foundation
@testable import CrowEngine

/// One GitHub repo that follows the CI Gate convention, in memory (crow#1974).
///
/// It holds only what GitHub decides: which events start a suite, when a PR is
/// behind, what an approval still covers, when an armed PR merges. What Crow
/// decides is never restated here; the real controllers read this repo and
/// write to it. Every PR, name and time is made up.
///
/// `@unchecked Sendable`: the simulation awaits one call at a time.
final class SimulatedGitHub: @unchecked Sendable {
    static let repo = "acme/widgets"
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    struct Settings {
        /// "Require branches to be up to date before merging".
        var strict = true
        /// "Dismiss stale pull request approvals when new commits are pushed".
        var dismissesStaleApprovals = true
        /// A full suite. A run without `ci:full` only skips, and is quick.
        var suiteDuration: TimeInterval = 12 * 60
        var skippedRunDuration: TimeInterval = 30
    }

    enum Trigger: Equatable {
        case opened
        /// The author pushed new content.
        case contentPush
        /// The base was brought into the branch: no new content.
        case branchUpdate
        case fullSuiteLabel
        case otherLabel(String)
    }

    struct Run {
        enum State { case running, success, failure, cancelled }
        var createdAt: Date
        var endsAt: Date
        var full: Bool
        var state: State = .running
    }

    struct Approval {
        var content: Int
        var head: String
    }

    struct PR {
        var number: Int
        var createdAt: Date
        var state = "OPEN"
        var draft = false
        var labels: [String] = []
        /// Base commits the branch contains.
        var baseSeen: Int
        /// Counts the author's pushes. A branch update doesn't change it.
        var content = 1
        var push = 1
        /// Content versions whose suite fails.
        var brokenContent: Set<Int> = []
        var approval: Approval?
        var approvedAt: Date?
        var reviewRequested = false
        var mergedAt: Date?
        var armed = false
        /// Runs on the current head.
        var runs: [Run] = []
        var labelEvents: [(added: Bool, label: String, at: Date)] = []
        /// The review the head's `crow/reviewing` status says is running.
        var running: ReviewingLabel.Running?

        var branch: String { "branch-\(number)" }
        var head: String { "head-\(number)-\(push)" }
        var url: String { SimulatedGitHub.url(number) }
    }

    /// A full suite that started, for the metrics.
    struct Suite {
        var pr: Int
        var trigger: Trigger
        var held: Bool
    }

    struct Merge {
        var pr: Int
        /// What the merge gate reads, as it stood when the PR merged.
        var facts: MergeGateFacts
    }

    let settings: Settings
    private(set) var now = start
    private(set) var prs: [Int: PR] = [:]
    private(set) var suites: [Suite] = []
    private(set) var merges: [Merge] = []
    private(set) var branchUpdates: [Int] = []
    /// Who asked for each merge, branch update and `ci:full` change.
    private(set) var writers: [(writer: Writer, what: String, pr: Int)] = []
    enum Writer: String { case watcher, queue, train }
    private var baseCommits: [Date] = [start]
    /// The queue's last read of each PR, dropped when the PR or the base
    /// changes: building and parsing the JSON is most of a run's cost.
    private var parsed: [Int: CIQueuePR] = [:]

    /// PRs Crow may not merge: their sessions are on Hold.
    var held: Set<Int> = []
    /// Review was requested on a PR; people act on it later.
    private(set) var reviewRequests: [Int] = []

    init(settings: Settings = Settings()) { self.settings = settings }

    static func url(_ number: Int) -> String { "https://github.com/\(repo)/pull/\(number)" }

    static func number(_ url: String) -> Int { Int(url.split(separator: "/").last ?? "") ?? 0 }

    // MARK: Time

    /// Move the clock to `date`: finish the runs that end by then, and merge
    /// the armed PRs that are ready.
    func advance(to date: Date) {
        now = max(now, date)
        for n in prs.keys.sorted() {
            guard var pr = prs[n], let i = pr.runs.indices.last, pr.runs[i].state == .running,
                  pr.runs[i].endsAt <= now else { continue }
            // Without `ci:full` every job skips and `CI Gate` fails closed.
            pr.runs[i].state = pr.runs[i].full && !pr.brokenContent.contains(pr.content) ? .success : .failure
            prs[n] = pr
            parsed[n] = nil
        }
        mergeArmed()
    }

    // MARK: What people do

    func open(_ number: Int, labels: [String] = [], brokenContent: Set<Int> = []) {
        write(number, create: PR(
            number: number, createdAt: now, labels: labels, baseSeen: baseCommits.count, brokenContent: brokenContent)
        ) { self.startRun(&$0, .opened) }
    }

    /// The author pushes new content. An approval of the old content is stale.
    func pushContent(_ number: Int) {
        write(number) {
            $0.content += 1
            self.newHead(&$0, .contentPush)
        }
    }

    func approve(_ number: Int) {
        write(number) {
            $0.approval = Approval(content: $0.content, head: $0.head)
            $0.approvedAt = $0.approvedAt ?? self.now
            $0.reviewRequested = false
        }
        mergeArmed()
    }

    /// The review requests made since the last call.
    func takeReviewRequests() -> [Int] {
        defer { reviewRequests = [] }
        return reviewRequests
    }

    // MARK: Writes Crow makes

    func note(_ writer: Writer, _ what: String, _ pr: Int) { writers.append((writer, what, pr)) }

    func requestReview(_ number: Int) {
        write(number) { $0.reviewRequested = true }
        reviewRequests.append(number)
    }

    /// GitHub sends `labeled` and `unlabeled` for every label, and the gated
    /// workflow listens to both. A label the PR already has sends nothing.
    func setLabel(_ number: Int, _ label: String, on: Bool) {
        guard let pr = prs[number], pr.labels.contains(label) != on else { return }
        write(number) {
            if on { $0.labels.append(label) } else { $0.labels.removeAll { $0 == label } }
            $0.labelEvents.append((on, label, self.now))
            self.startRun(&$0, label == CIGateConvention.fullSuiteLabel ? .fullSuiteLabel : .otherLabel(label))
        }
    }

    /// `crow/reviewing`, always a `success` status: GitHub starts no run for it
    /// and the merge state stays as it was (checked on a real repo, crow#1975).
    func setRunning(_ number: Int, _ running: ReviewingLabel.Running?) {
        write(number) { $0.running = running }
    }

    /// Bring the base into the branch, by update-branch, rebase or merge.
    /// False when it already has every base commit.
    @discardableResult
    func updateFromBase(_ number: Int) -> Bool {
        guard let pr = prs[number], pr.state == "OPEN", behind(pr) > 0 else { return false }
        branchUpdates.append(number)
        write(number) {
            $0.baseSeen = self.baseCommits.count
            // A clean update carries the approval to the new head, as GitHub
            // does (crow#1973), unless it was already stale.
            let carries = $0.approval?.head == $0.head
            self.newHead(&$0, .branchUpdate)
            let head = $0.head
            if carries { $0.approval?.head = head }
        }
        return true
    }

    /// `gh pr merge --auto`: merges at once when the PR is ready, else arms it.
    func enableAutoMerge(_ number: Int) {
        write(number) { $0.armed = true }
        mergeArmed()
    }

    func disableAutoMerge(_ number: Int) { write(number) { $0.armed = false } }
    func isAutoMergeOff(_ number: Int) -> Bool { prs[number]?.armed != true }

    /// `gh pr merge`. GitHub's own rules refuse it, never Crow's.
    func mergeNow(_ number: Int, matchHead: String? = nil) throws {
        guard let pr = prs[number] else { throw Refused("no such pull request") }
        if let matchHead, matchHead != pr.head { throw Refused("Head branch was modified. Review and try again.") }
        guard mergeState(pr) == "CLEAN" else { throw Refused("Pull request is not mergeable") }
        merge(number)
    }

    struct Refused: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    // MARK: GitHub's rules

    func behind(_ pr: PR) -> Int { baseCommits.count - pr.baseSeen }

    /// The commit date of the oldest base commit the branch lacks.
    func behindSince(_ pr: PR) -> Date? { behind(pr) > 0 ? baseCommits[pr.baseSeen] : nil }

    func reviewDecision(_ pr: PR) -> String {
        guard let approval = pr.approval, approval.content == pr.content || !settings.dismissesStaleApprovals
        else { return "REVIEW_REQUIRED" }
        return "APPROVED"
    }

    /// GitHub names one reason, and a missing review or check outranks BEHIND.
    func mergeState(_ pr: PR) -> String {
        guard pr.state == "OPEN" else { return "UNKNOWN" }
        if pr.draft { return "DRAFT" }
        if reviewDecision(pr) != "APPROVED" || pr.runs.last?.state != .success { return "BLOCKED" }
        return settings.strict && behind(pr) > 0 ? "BEHIND" : "CLEAN"
    }

    private func mergeArmed() {
        while let ready = prs.values.filter({ $0.armed && mergeState($0) == "CLEAN" }).map(\.number).min() {
            merge(ready)
        }
    }

    private func merge(_ number: Int) {
        guard let record = record(number) else { return }
        merges.append(Merge(pr: number, facts: MergeGateFacts(record)))
        write(number) {
            $0.state = "MERGED"
            $0.mergedAt = self.now
            $0.armed = false
        }
        baseCommits.append(now)
        parsed = [:]
    }

    private func newHead(_ pr: inout PR, _ trigger: Trigger) {
        pr.push += 1
        pr.runs = []
        pr.running = nil
        startRun(&pr, trigger)
    }

    /// `cancel-in-progress`: the PR's newest run replaces the one running.
    private func startRun(_ pr: inout PR, _ trigger: Trigger) {
        guard pr.state == "OPEN" else { return }
        if let i = pr.runs.indices.last, pr.runs[i].state == .running {
            pr.runs[i].state = .cancelled
            pr.runs[i].endsAt = now
        }
        let full = pr.labels.contains(CIGateConvention.fullSuiteLabel)
        pr.runs.append(Run(
            createdAt: now, endsAt: now + (full ? settings.suiteDuration : settings.skippedRunDuration), full: full))
        if full { suites.append(Suite(pr: pr.number, trigger: trigger, held: held.contains(pr.number))) }
    }

    /// Every write takes a second, so no two events share a timestamp.
    private func write(_ number: Int, create: PR? = nil, _ change: (inout PR) -> Void) {
        guard var pr = prs[number] ?? create else { return }
        now += 1
        change(&pr)
        prs[number] = pr
        parsed[number] = nil
    }

    // MARK: What Crow reads

    /// The board poll's record of a PR.
    func record(_ number: Int) -> PRRecord? {
        guard let pr = prs[number] else { return nil }
        let run = pr.runs.last
        let suiteFailed = run?.full == true && run?.state == .failure
        let checks: String
        switch run?.state {
        case .success: checks = "SUCCESS"
        case .running: checks = "PENDING"
        case .failure, .cancelled: checks = "FAILURE"
        case nil: checks = ""
        }
        return PRRecord(
            number: number, url: pr.url, state: pr.state, mergeable: "MERGEABLE", mergeStateStatus: mergeState(pr),
            reviewDecision: reviewDecision(pr), isDraft: pr.draft, headRefName: pr.branch, headRefOid: pr.head,
            baseRefName: "main", repoNameWithOwner: Self.repo, labels: pr.labels.map { LabelInfo(name: $0) },
            checksState: checks,
            failedCheckNames: run?.state == .failure
                ? (suiteFailed ? ["Test", CIGateConvention.checkName] : [CIGateConvention.checkName]) : [],
            latestReviewStates: reviewStates(pr), approvedCommitOids: pr.approval.map { [$0.head] } ?? [],
            approvedReviewerLogins: pr.approval == nil ? [] : ["reviewer"],
            pendingReviewerLogins: pr.reviewRequested ? ["reviewer"] : [], hasPendingReviewRequest: pr.reviewRequested,
            reviewsFetched: true, repoAutoMergeAllowed: true, ciGatePresent: run != nil,
            anyCheckPending: run?.state == .running, hasNonGateTerminalNonSuccess: suiteFailed,
            reviewingStatus: pr.running)
    }

    private func reviewStates(_ pr: PR) -> [String] {
        guard pr.approval != nil else { return [] }
        return [reviewDecision(pr) == "APPROVED" ? "APPROVED" : "DISMISSED"]
    }

    /// The CI queue's read: GitHub's JSON through the queue's own parser, so
    /// what counts as a labeled suite is the queue's decision too.
    func queueRead(_ number: Int) throws -> CIQueuePR {
        if let read = parsed[number] { return read }
        guard let pr = prs[number] else { throw Refused("no such pull request") }
        let data = try JSONSerialization.data(withJSONObject: ["data": ["repository": ["pullRequest": json(pr)]]])
        let read = try CIQueueGitHubParse.parsePR(String(decoding: data, as: UTF8.self))
        parsed[number] = read
        return read
    }

    private func json(_ pr: PR) -> [String: Any] {
        func date(_ d: Date?) -> Any { d.map { $0.formatted(.iso8601) } ?? NSNull() }
        func nodes(_ list: [[String: Any]]) -> [String: Any] { ["nodes": list] }
        let suites: [[String: Any]] = pr.runs.map { run in
            let done = run.state != .running
            func check(_ name: String, _ conclusion: String) -> [String: Any] {
                ["name": name, "status": done ? "COMPLETED" : "QUEUED", "conclusion": done ? conclusion : NSNull()]
            }
            let conclusion: String
            switch run.state {
            case .running, .success: conclusion = "SUCCESS"
            case .failure: conclusion = "FAILURE"
            case .cancelled: conclusion = "CANCELLED"
            }
            return [
                "status": done ? "COMPLETED" : "IN_PROGRESS", "conclusion": done ? conclusion : NSNull(),
                "createdAt": date(run.createdAt), "updatedAt": date(done ? run.endsAt : run.createdAt),
                "workflowRun": ["url": "https://example.test/run", "workflow": ["name": "Test"]] as [String: Any],
                "checkRuns": nodes([
                    check("Test", run.full ? conclusion : "SKIPPED"), check(CIGateConvention.checkName, conclusion),
                ]),
            ]
        }
        return [
            "number": pr.number, "url": pr.url, "title": "PR \(pr.number)", "state": pr.state, "isDraft": pr.draft,
            "createdAt": date(pr.createdAt), "mergedAt": date(pr.mergedAt), "author": ["login": "author"],
            "baseRefName": "main", "headRefName": pr.branch, "headRefOid": pr.head,
            "reviewDecision": reviewDecision(pr), "mergeable": "MERGEABLE", "mergeStateStatus": mergeState(pr),
            "autoMergeRequest": pr.armed ? ["enabledAt": date(now)] : NSNull(),
            "labels": nodes(pr.labels.map { ["name": $0] }),
            "latestReviews": nodes(reviewStates(pr).map {
                ["author": ["login": "reviewer"], "state": $0, "commit": ["oid": pr.approval?.head ?? ""]]
            }),
            "reviewRequests": [
                "totalCount": pr.reviewRequested ? 1 : 0,
                "nodes": pr.reviewRequested ? [["requestedReviewer": ["login": "reviewer"]]] : [],
            ] as [String: Any],
            "timelineItems": nodes(pr.labelEvents.map {
                ["__typename": $0.added ? "LabeledEvent" : "UnlabeledEvent", "createdAt": date($0.at),
                 "actor": ["login": "crow"], "lbl": ["name": $0.label]]
            }),
            "commits": nodes([["commit": [
                "statusCheckRollup": [
                    "state": record(pr.number)?.checksState ?? "",
                    "contexts": nodes([["name": CIGateConvention.checkName]]),
                ] as [String: Any],
                "checkSuites": nodes(suites),
            ] as [String: Any]]]),
        ]
    }
}

// MARK: - The three doors Crow uses

/// `gh`, as the auto-merge watcher, auto-rebase and the reviewing status use it.
struct SimulatedCodeBackend: CodeBackend {
    let github: SimulatedGitHub
    /// The session that wrote each PR, for its commits' trailers.
    let sessionIDs: [Int: UUID]

    let provider: Provider = .github
    let cliName = "gh"
    let capabilities = GitHubCodeBackend.declaredCapabilities

    private func n(_ url: String) -> Int { SimulatedGitHub.number(url) }

    func disableAutoMerge(prURL: String) async throws { github.disableAutoMerge(n(prURL)) }
    func isAutoMergeOff(prURL: String) async throws -> Bool { github.isAutoMergeOff(n(prURL)) }
    func merge(prURL: String, method: PRMergeMethod, matchHeadCommit: String) async throws {
        github.note(.watcher, "merge", n(prURL))
        try github.mergeNow(n(prURL), matchHead: matchHeadCommit)
    }
    func updateBranch(prURL: String) async throws {
        github.note(.watcher, "update", n(prURL))
        guard github.updateFromBase(n(prURL)) else { throw SimulatedGitHub.Refused("already up to date") }
    }
    func baseRequiresUpToDateBranch(prURL: String, baseBranch: String) async throws -> Bool? { github.settings.strict }
    func requestReviewers(prURL: String, logins: [String]) async throws { github.requestReview(n(prURL)) }
    func ensureMergeLabel(repo: String) async throws {}
    func addMergeLabel(prURL: String) async throws {
        github.setLabel(n(prURL), AutoMergeController.autoMergeLabel, on: true)
    }
    func addFullSuiteLabel(prURL: String) async throws {
        github.note(.watcher, "label", n(prURL))
        github.setLabel(n(prURL), CIGateConvention.fullSuiteLabel, on: true)
    }
    func removeLabel(prURL: String, name: String) async throws {
        if name == CIGateConvention.fullSuiteLabel { github.note(.watcher, "unlabel", n(prURL)) }
        github.setLabel(n(prURL), name, on: false)
    }
    func reviewingStatus(prURL: String) async throws -> ReviewingStatus {
        guard let pr = github.prs[n(prURL)] else { throw SimulatedGitHub.Refused("no such pull request") }
        return ReviewingStatus(headSHA: pr.head, running: pr.running)
    }
    func setReviewingStatus(prURL: String, headSHA: String, machine: String, inProgress: Bool) async throws {
        github.setRunning(n(prURL), inProgress ? .init(reviewer: "crow", prURL: prURL, machine: machine) : nil)
    }
    func removeReviewingLabel(prURL: String) async throws { github.setLabel(n(prURL), ReviewingLabel.name, on: false) }
    func listOpenReviewingLabels() async throws -> ReviewingLabelListing {
        ReviewingLabelListing(
            viewerLogin: "crow",
            candidates: github.prs.values
                .filter { $0.state == "OPEN" && $0.labels.contains(ReviewingLabel.name) }
                .sorted { $0.number < $1.number }
                .map {
                    ReviewingLabel.Candidate(
                        url: $0.url, latestActor: "crow",
                        hasFullSuiteLabel: $0.labels.contains(CIGateConvention.fullSuiteLabel))
                })
    }
    func fetchCrowAuthoredCommits(prURL: String, repoSlug: String, prNumber: Int) async throws -> [CommitInfo] {
        guard let id = sessionIDs[prNumber], let head = github.prs[prNumber]?.head else { return [] }
        return [CommitInfo(sha: head, message: "Change a widget\n\nCrow-Session: \(id.uuidString)")]
    }

    // Not used by the merge pipeline.
    func linkedPR(repo: String, branch: String) async throws -> LinkedPR? { nil }
    func listMonitoredPRs() async throws -> MonitoredPRListing {
        MonitoredPRListing(viewerPRs: [], reviewRequests: [], viewerLogin: "crow")
    }
    func prStates(refs: [PRRef], viewerLogin: String?) async throws -> [PRRef: PRRecord] { [:] }
    func findRecentPRsForBranches(_ candidates: [BranchCandidate]) async throws -> [BranchPRMatch] { [] }
    func fetchPRMetadata(prURL: String) async throws -> PRMetadata {
        PRMetadata(title: "", number: 0, headRefName: "", headRefOid: "", baseRefName: "")
    }
}

/// git in a session's worktree, as auto-rebase uses it.
struct SimulatedGit: BranchUpdating {
    let github: SimulatedGitHub

    private func pr(_ branch: String) -> SimulatedGitHub.PR? { github.prs.values.first { $0.branch == branch } }

    func behindBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseBehindState {
        guard let pr = pr(branch) else { return .headUnavailable(branch) }
        let count = github.behind(pr)
        return count == 0 ? .upToDate : .behind(count)
    }
    func baseBehindSince(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseBehindSince {
        pr(branch).flatMap { github.behindSince($0) }.map { .since($0) } ?? .notBehind
    }
    /// Nothing conflicts in this repo.
    func mergeConflictsWithBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> BaseConflictState { .clean }
    func rebaseOntoBase(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> RebaseOutcome {
        guard let pr = pr(branch) else { return .failed("no branch \(branch)") }
        github.note(.watcher, "rebase", pr.number)
        return github.updateFromBase(pr.number) ? .rebasedAndPushed : .alreadyUpToDate
    }
    func mergeBaseIntoBranch(
        worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
    ) async -> RebaseOutcome {
        guard let pr = pr(branch) else { return .failed("no branch \(branch)") }
        return github.updateFromBase(pr.number) ? .mergedAndPushed : .alreadyUpToDate
    }
}

extension CIQueueController.IO {
    /// `gh`, as the CI queue controller uses it.
    static func simulated(_ github: SimulatedGitHub, as writer: SimulatedGitHub.Writer = .queue) -> Self {
        .init(
            readPR: { _, n in
                do { return .success(try github.queueRead(n)) } catch {
                    return .failure(CIQueueIOError(error.localizedDescription))
                }
            },
            labeledOpen: { _ in
                github.prs.values
                    .filter { $0.state == "OPEN" && $0.labels.contains(CIGateConvention.fullSuiteLabel) }
                    .map { CIQueueForeignPR(number: $0.number) }
            },
            behindBy: { _, _, sha in github.prs.values.first { $0.head == sha }.map(github.behind) },
            addLabel: { _, n, label in
                github.note(writer, "label", n)
                github.setLabel(n, label, on: true)
                return nil
            },
            removeLabel: { _, n, label in
                github.note(writer, "unlabel", n)
                github.setLabel(n, label, on: false)
                return nil
            },
            updateBranch: { _, n in
                github.note(writer, "update", n)
                return github.updateFromBase(n) ? nil : CIQueueIOError("already up to date")
            },
            now: { github.now })
    }
}

extension MergeTrain.IO {
    static func simulated(_ github: SimulatedGitHub) -> Self {
        let reads = CIQueueController.IO.simulated(github)
        return .init(
            readPR: reads.readPR, labeledOpen: reads.labeledOpen, behindBy: reads.behindBy,
            requiresUpToDate: { _, _ in github.settings.strict }, now: { github.now })
    }
}

extension MergeTrain.Actuator {
    static func simulated(_ github: SimulatedGitHub) -> Self {
        let writes = CIQueueController.IO.simulated(github, as: .train)
        return .init(
            addLabel: { await writes.addLabel($0, $1, CIGateConvention.fullSuiteLabel) },
            removeLabel: { await writes.removeLabel($0, $1, CIGateConvention.fullSuiteLabel) },
            updateBranch: writes.updateBranch,
            merge: { _, n, head in
                github.note(.train, "merge", n)
                do {
                    try github.mergeNow(n, matchHead: head)
                    return nil
                } catch { return CIQueueIOError(error.localizedDescription) }
            })
    }
}
