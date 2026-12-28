import CrowCore
import CrowPersistence
import CrowProvider
import Foundation
@testable import CrowEngine

/// One Crow at work in the simulated repo: the real `IssueTracker` (so the
/// real auto-merge, auto-rebase and re-request watchers), the real CI queue
/// controller and the real merge train, each on its own clock and wired as
/// `crowd` wires them. Nothing is switched off for the train: the others leave
/// it the repo by themselves.
@MainActor
final class SimulatedCrow {
    let appState = AppState()
    let backend: SimulatedCodeBackend
    /// A PR's checks failed, and this Crow asked its coder to fix them.
    var onChecksFailing: (_ pr: Int) -> Void = { _ in }

    private let github: SimulatedGitHub
    private let tracker: IssueTracker
    private let queue: CIQueueController
    let train: MergeTrain
    /// Whether the train acts in the repo (`crow merge-train set`).
    var trainActs: Bool
    private let sessions: [Int: UUID]
    private let config: AppConfig
    private let attempts = Attempts()
    private var nextPoll: Date
    private var nextTick: Date

    /// The attempts the watchers started, run in the order they started.
    private final class Attempts {
        var waiting: [@MainActor () async -> Void] = []
    }

    /// Fails every command: nothing here may reach a real `gh`.
    private struct NoShell: ShellRunner {
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            throw SimulatedGitHub.Refused("the simulator runs no commands")
        }
    }

    /// `offset`: when its polls start, so two Crows don't act in step.
    init(
        github: SimulatedGitHub, prs: [SimulatedPR], queueEnabled: Bool, trainActs: Bool, offset: TimeInterval,
        directory: URL
    ) throws {
        self.github = github
        self.trainActs = trainActs
        nextPoll = SimulatedGitHub.start + offset
        nextTick = SimulatedGitHub.start + offset + 30

        let config = AppConfig(workspaces: [])
        self.config = config

        var sessions: [Int: UUID] = [:]
        for pr in prs {
            let session = Session(
                name: "widget-\(pr.number)", status: .active, kind: .work,
                ticketURL: "https://github.com/\(SimulatedGitHub.repo)/issues/\(pr.number + 1000)",
                provider: .github, mergeSetting: pr.setting.map { .chosen($0) })
            sessions[pr.number] = session.id
            appState.sessions.append(session)
            appState.links[session.id] = [SessionLink(
                sessionID: session.id, label: "PR #\(pr.number)", url: SimulatedGitHub.url(pr.number), linkType: .pr)]
            appState.worktrees[session.id] = [SessionWorktree(
                sessionID: session.id, repoName: "widgets", repoPath: "/simulated/widgets",
                worktreePath: "/simulated/widgets-\(pr.number)", branch: "branch-\(pr.number)", isPrimary: true)]
        }
        self.sessions = sessions
        let backend = SimulatedCodeBackend(github: github, sessionIDs: sessions)
        self.backend = backend

        tracker = IssueTracker(
            appState: appState, providerManager: ProviderManager(shellRunner: NoShell()),
            store: JSONStore(directory: directory))
        let attempts = attempts
        tracker.mergeIO = MergeControllerIO(
            codeBackend: { _ in backend }, git: SimulatedGit(github: github), now: { github.now },
            spawn: { attempts.waiting.append($0) })
        tracker.autoMergeWatcherEnabledProvider = { true }
        tracker.ciQueueEnabledProvider = { queueEnabled }
        tracker.autoRebaseAndResolveConflictsProvider = { true }
        tracker.autoReRequestReviewProvider = { true }
        tracker.mergeWithoutReviewConfigProvider = { config }
        tracker.autoMerge.targetedPRFetch = { url in
            .init(prs: github.record(SimulatedGitHub.number(url)).map { [$0] } ?? [], complete: true, events: [])
        }

        let store = CIQueueControlsStore(directory: directory.appendingPathComponent("ci-queues"))
        queue = CIQueueController(
            appState: appState, store: store, io: .simulated(github), enabledProvider: { queueEnabled })
        queue.tickAfterActions = false
        queue.autoMergeWatcherEnabledProvider = { true }
        queue.respondToFailedChecksProvider = { true }
        queue.mergeSettingProvider = { [tracker] in tracker.autonomy(for: $0)?.mode }
        let appState = appState
        queue.mergeGateRulesProvider = { id, repo in
            .forSession(id, repoSlug: repo, approval: .decision, appState: appState, config: config)
        }
        train = MergeTrain(
            appState: appState, directory: directory.appendingPathComponent("train"), io: .simulated(github),
            actuator: .simulated(github), enabledProvider: { false })
        train.settingsProvider = { [weak self] in
            MergeTrainSettings(actingRepos: self?.trainActs == true ? [SimulatedGitHub.repo] : [])
        }
        train.tickAfterActions = false
        tracker.attach(train, autoRespond: nil)
        queue.trainActsProvider = { [weak train] in train?.acts(in: $0) ?? false }
        train.mergeGateRulesProvider = queue.mergeGateRulesProvider
        tracker.onPRStatusTransitions = { [weak self] transitions in
            for t in transitions where t.kind == .checksFailing {
                if let number = t.prNumber { self?.onChecksFailing(number) }
            }
        }
    }

    func owns(_ pr: Int) -> Bool { sessions[pr] != nil }

    /// The operator chooses a merge setting for one of its PRs.
    func choose(_ setting: SessionAutonomy, for pr: Int) async {
        guard let id = sessions[pr] else { return }
        _ = try? await tracker.setMergeSetting(sessionID: id, to: setting)
        await runAttempts()
    }

    private func runAttempts() async {
        while !attempts.waiting.isEmpty { await attempts.waiting.removeFirst()() }
    }

    /// What the merge gate says about one of its PRs.
    func gate(_ pr: Int, _ facts: MergeGateFacts) -> MergeGateVerdict {
        let session = appState.sessions.first { $0.id == sessions[pr] }
        return MergeGate.evaluate(
            facts,
            rules: .forSession(
                session?.id, repoSlug: SimulatedGitHub.repo, approval: .decision, appState: appState, config: config),
            setting: session.flatMap { tracker.autonomy(for: $0) }?.mode)
    }

    /// Run what is due at `now`: the board poll each minute, and the queue's
    /// tick, faster while it is mid-advance.
    func run(at now: Date) async {
        if now >= nextPoll {
            nextPoll = now + 60
            tracker.applyPRStatuses(viewerPRs: sessions.keys.sorted().compactMap(github.record))
            await runAttempts()
        }
        if now >= nextTick {
            await queue.tick()
            await train.tick()
            let advancing = queue.runtimes.values.contains { $0.advancing != nil }
            nextTick = now + min(
                advancing ? queue.timing.fastInterval : queue.timing.interval, train.nextInterval)
        }
    }
}
