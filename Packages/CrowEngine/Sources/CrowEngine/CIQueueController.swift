import CrowCore
import CrowIPC
import Foundation

/// The CI queue controller (crow#1787, experimental): what the
/// retired `crow-ci-queue` skill did, in `crowd`, with no agent in the loop. It
/// leaves the repos where the merge train acts alone (crow#1983).
///
/// Per repo that follows the CI Gate convention, at most one queued session
/// PR carries `ci:full`. Every event the skill's watcher reported maps to a
/// fixed action here (the skill's Phase 5 table):
///
/// | Event | Action |
/// |---|---|
/// | holder merged / closed; a queued PR became ready or got `ci:full` | rebuild → strip → advance |
/// | another queued PR got `ci:full` (usually an approval) | strip it, keep the holder |
/// | holder's labeled suite failed | keep the label, wait for a new head |
/// | `ci:full` on but the suite skipped (a push raced the label) | relabel |
/// | green but not merged and `BEHIND` | update the branch |
///
/// The events only a person can decide become ``CIQueueDecision``s: a
/// notification with buttons, each of them a `crow ci-queue` verb too.
///
/// Policy lives in ``CIQueuePolicy``; this type only reads, writes and
/// remembers. Off by default (`AppConfig.ciQueue.enabled`). With it off a
/// tick does nothing at all, so turning it off leaves every PR as it is.
@MainActor
public final class CIQueueController {
    // MARK: IO

    /// GitHub, injected so tests run against fixtures. Errors are strings:
    /// they are only reported.
    public struct IO: Sendable {
        public var readPR: @Sendable (_ repo: String, _ number: Int) async -> Result<CIQueuePR, CIQueueIOError>
        /// The open PRs carrying `ci:full`, for reporting; nil when unreadable.
        public var labeledOpen: @Sendable (_ repo: String) async -> [CIQueueForeignPR]?
        /// Commits `sha` is behind `base`; nil when the compare failed.
        public var behindBy: @Sendable (_ repo: String, _ base: String, _ sha: String) async -> Int?
        public var addLabel: @Sendable (_ repo: String, _ number: Int, _ label: String) async -> CIQueueIOError?
        public var removeLabel: @Sendable (_ repo: String, _ number: Int, _ label: String) async -> CIQueueIOError?
        public var updateBranch: @Sendable (_ repo: String, _ number: Int) async -> CIQueueIOError?
        public var now: @Sendable () -> Date

        public init(
            readPR: @escaping @Sendable (String, Int) async -> Result<CIQueuePR, CIQueueIOError>,
            labeledOpen: @escaping @Sendable (String) async -> [CIQueueForeignPR]?,
            behindBy: @escaping @Sendable (String, String, String) async -> Int?,
            addLabel: @escaping @Sendable (String, Int, String) async -> CIQueueIOError?,
            removeLabel: @escaping @Sendable (String, Int, String) async -> CIQueueIOError?,
            updateBranch: @escaping @Sendable (String, Int) async -> CIQueueIOError?,
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.readPR = readPR
            self.labeledOpen = labeledOpen
            self.behindBy = behindBy
            self.addLabel = addLabel
            self.removeLabel = removeLabel
            self.updateBranch = updateBranch
            self.now = now
        }

        /// `gh`, as the rest of `crowd` runs it: direct argv, `$TMPDIR` cwd.
        public static func live(shell: ShellRunner = ProcessShellRunner()) -> IO {
            /// Every call names its repo, and a repo that isn't a plain
            /// `owner/name` slug never reaches argv: `-F owner=@…` reads a file.
            @Sendable func gh(_ repo: String, _ args: [String]) async -> Result<String, CIQueueIOError> {
                guard CIQueueControlsStore.isRepoSlug(repo) else {
                    return .failure(CIQueueIOError("not an owner/name repo: \(repo.prefix(100))"))
                }
                do {
                    return .success(try await shell.run(args: ["gh"] + args, env: [:], cwd: NSTemporaryDirectory()))
                } catch let ShellRunnerError.nonZeroExit(_, output) {
                    return .failure(CIQueueIOError(String(output.prefix(300))))
                } catch {
                    return .failure(CIQueueIOError(String(describing: error).prefix(300).description))
                }
            }
            @Sendable func split(_ repo: String) -> (String, String) {
                let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
                return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
            }
            return IO(
                readPR: { repo, number in
                    let (owner, name) = split(repo)
                    switch await gh(repo, ["api", "graphql", "-f", "query=\(CIQueueGitHubParse.prQuery)",
                                     "-F", "owner=\(owner)", "-F", "name=\(name)", "-F", "number=\(number)"]) {
                    case .failure(let e): return .failure(e)
                    case .success(let text):
                        do { return .success(try CIQueueGitHubParse.parsePR(text)) } catch {
                            return .failure(CIQueueIOError(String(describing: error)))
                        }
                    }
                },
                labeledOpen: { repo in
                    guard case .success(let text) = await gh(repo, [
                        "pr", "list", "-R", repo, "--state", "open", "--label", CIGateConvention.fullSuiteLabel,
                        "--limit", "100", "--json", "number,title,url,author",
                    ]) else { return nil }
                    return CIQueueGitHubParse.parseLabeledList(text)
                },
                behindBy: { repo, base, sha in
                    guard GitHubSafe.ref(base), GitHubSafe.ref(sha),
                          case .success(let text) = await gh(repo, ["api", "repos/\(repo)/compare/\(base)...\(sha)"])
                    else { return nil }
                    return CIQueueGitHubParse.parseBehindBy(text)
                },
                addLabel: { repo, number, label in
                    if case .failure(let e) = await gh(repo, ["pr", "edit", "\(number)", "-R", repo, "--add-label", label]) {
                        return e
                    }
                    return nil
                },
                removeLabel: { repo, number, label in
                    if case .failure(let e) = await gh(repo, ["pr", "edit", "\(number)", "-R", repo, "--remove-label", label]) {
                        return e
                    }
                    return nil
                },
                updateBranch: { repo, number in
                    if case .failure(let e) = await gh(repo, ["pr", "update-branch", "\(number)", "-R", repo]) {
                        return e
                    }
                    return nil
                })
        }
    }

    // MARK: Timing

    public struct Timing: Sendable, Equatable {
        /// Between ticks while nothing is moving.
        public var interval: TimeInterval = 60
        /// Between ticks while a repo is mid-advance.
        public var fastInterval: TimeInterval = 15
        /// How long an update-branch may take to show 0 behind.
        public var updateTimeout: TimeInterval = 90
        /// How long advance waits for the new head's own run before labeling.
        public var runStartTimeout: TimeInterval = 90
        /// A label change Crow made itself is not read as someone else's for
        /// this long: GitHub's reads can lag a write.
        public var selfWriteGrace: TimeInterval = 120
        /// A repo a read found following the convention stays queued this
        /// long, so a just-pushed head with no checks yet doesn't drop it.
        public var conventionTTL: TimeInterval = 86_400
        public var events = CIQueuePolicy.Timing()

        public init() {}
    }

    // MARK: State

    private let appState: AppState
    let store: CIQueueControlsStore
    private let io: IO
    public var timing: Timing
    /// `AppConfig.ciQueue.enabled`, read fresh on every tick.
    public var enabledProvider: @MainActor () -> Bool
    /// `AppConfig.autoMergeWatcherEnabled`: without it no holder merges.
    public var autoMergeWatcherEnabledProvider: @MainActor () -> Bool = { false }
    /// The session's merge setting (crow#1977): a PR on Hold is never queued and
    /// never asked about.
    public var mergeSettingProvider: @MainActor (_ session: Session) -> SessionAutonomy? = { _ in nil }

    /// Whether the merge train acts in a repo (crow#1983). The queue leaves such
    /// a repo alone: it takes it off its status, and writes nothing there.
    public var trainActsProvider: @MainActor (_ repo: String) -> Bool = { _ in false }
    /// Puts a session's PR on Hold: what `leave` does.
    public var holdMerge: (@MainActor (_ sessionID: UUID) async throws -> Void)?
    /// The merge gate's review rule for a queued PR, by its session and repo
    /// (crow#1817). `reviewDecision == APPROVED` until crowd wires in the
    /// repo's merge-without-review and self-review lists (crow#1909).
    public var mergeGateRulesProvider: @MainActor (_ sessionID: UUID, _ repo: String) -> MergeGateRules = { _, _ in
        .approvedOnly
    }
    /// `autoRespond.respondToFailedChecks`: who fixes a failed holder.
    public var respondToFailedChecksProvider: @MainActor () -> Bool = { false }
    /// Asks a session's agent to fix its failed checks, when
    /// respond-to-failed-checks is off. Returns whether it was sent.
    public var dispatchFix: (@MainActor (UUID) -> Bool)?
    /// A notice for the operator. The daemon pushes it as a notification
    /// with the notice's buttons.
    public var onNotice: (@MainActor (CIQueueNotice) -> Void)?

    /// Per-repo memory. In memory only, except the holder (queue file).
    struct Runtime {
        var state: CIQueueRepoState?
        var foreign: [CIQueueForeignPR]?
        var error: String?
        var checkedAt: Date?
        var advancing: Advance?
        var decisions: [String: CIQueueDecision] = [:]
        /// Notices and per-head actions already done, keyed `kind:pr:sha`.
        var done: Set<String> = []
        /// "Keep waiting" answers: pr → (head, when).
        var keepWaiting: [Int: (sha: String, since: Date)] = [:]
        /// Label writes Crow made: pr → when.
        var selfWrites: [Int: Date] = [:]
        /// Manual-merge PRs already seen (asked, or there at first read).
        var seenManual: Set<Int> = []
        var seeded = false
        /// The operator stopped this repo's queue, as last read or set.
        var stopped = false
        /// The PR labeled since ``state`` was read, which still lists it as
        /// waiting. For ``CIQueueController/place(repo:number:)`` only.
        var labeled: Int?
        var events: [(at: Date, text: String)] = []
    }

    struct Advance: Equatable {
        enum Phase: String { case updating, waitingForRun = "waiting_for_run" }
        var pr: Int
        var phase: Phase
        var since: Date
        /// The gated workflow, learned before an update moves the head.
        var gated: [String]
        var startSHA: String
    }

    var runtimes: [String: Runtime] = [:]
    private var conventionSeen: [String: Date] = [:]
    var ignored: [(url: String, reason: String)] = []
    private var wasEnabled = false
    private var ticking = false
    private var rerun = false
    private var loop: Task<Void, Never>?

    public init(
        appState: AppState,
        store: CIQueueControlsStore,
        io: IO = .live(),
        timing: Timing = Timing(),
        enabledProvider: @escaping @MainActor () -> Bool
    ) {
        self.appState = appState
        self.store = store
        self.io = io
        self.timing = timing
        self.enabledProvider = enabledProvider
    }

    // MARK: Writes

    /// Every write goes through one of these three, which ask again: the train
    /// can be turned on while a pass reads GitHub.
    private func addLabel(_ repo: String, _ number: Int, _ label: String) async -> CIQueueIOError? {
        if let left = leftToTrain(repo) { return left }
        return await io.addLabel(repo, number, label)
    }

    private func removeLabel(_ repo: String, _ number: Int, _ label: String) async -> CIQueueIOError? {
        if let left = leftToTrain(repo) { return left }
        return await io.removeLabel(repo, number, label)
    }

    private func updateBranch(_ repo: String, _ number: Int) async -> CIQueueIOError? {
        if let left = leftToTrain(repo) { return left }
        return await io.updateBranch(repo, number)
    }

    private func leftToTrain(_ repo: String) -> CIQueueIOError? {
        trainActsProvider(repo) ? CIQueueIOError("the merge train acts in \(repo)") : nil
    }

    // MARK: Loop

    /// Tick until ``stop()``. The loop holds the controller strongly, as the
    /// daemon's other polls do: `crowd` keeps no other reference to it.
    public func start() {
        loop?.cancel()
        loop = Task { [self] in
            while !Task.isCancelled {
                await tick()
                let delay = runtimes.values.contains { $0.advancing != nil }
                    ? timing.fastInterval : timing.interval
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Whether an operator action ticks at once. Off in tests, which tick
    /// by hand.
    var tickAfterActions = true

    /// Tick now (after an operator action), or right after the current one.
    func kick() {
        guard tickAfterActions else { return }
        Task { [self] in await tick() }
    }

    /// One pass over every queueable repo.
    public func tick() async {
        if ticking { rerun = true; return }
        ticking = true
        defer { ticking = false }
        repeat {
            rerun = false
            await pass()
        } while rerun
    }

    private func pass() async {
        guard enabledProvider() else {
            if wasEnabled {
                CrowLog.automation("ci-queue: turned off — no more queue writes; every PR is left as it is")
                runtimes.removeAll()
                ignored.removeAll()
            }
            wasEnabled = false
            return
        }
        if !wasEnabled { CrowLog.automation("ci-queue: on") }
        wasEnabled = true

        let (byRepo, skipped) = trackedPRs()
        var newIgnored = skipped
        for repo in byRepo.keys.sorted() {
            // The flag may go off mid-pass: stop writing at once.
            guard enabledProvider() else { return }
            if trainActsProvider(repo) {
                leaveToTrain(repo)
                newIgnored += (byRepo[repo] ?? []).map { ($0.url, "the merge train acts in \(repo)") }
                continue
            }
            if let reason = await tickRepo(repo, tracked: byRepo[repo] ?? []) {
                newIgnored.append(contentsOf: reason)
            }
        }
        for repo in runtimes.keys where byRepo[repo] == nil {
            runtimes[repo] = nil
        }
        ignored = newIgnored
    }

    /// Forget what the queue knew of a repo the train took over, the holder it
    /// saved included: given back, the queue would take the label the train
    /// moved for one the operator removed.
    private func leaveToTrain(_ repo: String) {
        if runtimes.removeValue(forKey: repo) != nil {
            CrowLog.automation("ci-queue: \(repo): left to the merge train")
        }
        if (try? store.load(repo: repo))?.holder != nil { saveHolder(repo, nil) }
    }

    /// The PR links of live work sessions, by repo; and the links skipped. A
    /// held session (`Session.isHeld`) is left out, as a paused one was: the
    /// queue would update its branch, run its suite and have its agent fix it.
    func trackedPRs() -> ([String: [CIQueueTracked]], [(url: String, reason: String)]) {
        Self.trackedPRs(in: appState, mergeSetting: mergeSettingProvider)
    }

    /// Shared with the merge train, which keeps only the Ship ones.
    static func trackedPRs(
        in appState: AppState, mergeSetting: @MainActor (Session) -> SessionAutonomy?
    ) -> ([String: [CIQueueTracked]], [(url: String, reason: String)]) {
        var byRepo: [String: [CIQueueTracked]] = [:]
        var skipped: [(url: String, reason: String)] = []
        var seen = Set<String>()
        for session in appState.sessions
        where session.kind == .work && !session.isHeld
            && (session.status == .active || session.status == .inReview) {
            for link in appState.links(for: session.id) where link.linkType == .pr {
                guard let (repo, number) = CIQueueTracked.parse(url: link.url) else {
                    skipped.append((link.url, "not a github.com pull request URL"))
                    continue
                }
                guard seen.insert("\(repo)#\(number)").inserted else { continue }
                // The worktree of that repo, else the primary: the branch the
                // PR must come from to be this session's own.
                let name = repo.split(separator: "/").last.map(String.init) ?? ""
                let worktrees = appState.worktrees(for: session.id)
                let branch = worktrees.first { $0.repoName.lowercased() == name }?.branch
                    ?? appState.primaryWorktree(for: session.id)?.branch
                let ref = CIQueueSessionRef(
                    id: session.id, name: session.name, status: session.status.rawValue, branch: branch,
                    mergeSetting: mergeSetting(session))
                byRepo[repo, default: []].append(
                    CIQueueTracked(repo: repo, number: number, url: link.url, session: ref))
            }
        }
        return (byRepo, skipped)
    }

    /// Whether the queue, while it is on, takes the PR at `prURL`: one of
    /// ``trackedPRs(in:mergeSetting:)``, from its session's own branch.
    static func tracks(prURL: String, headRef: String, in appState: AppState) -> Bool {
        guard let (repo, number) = CIQueueTracked.parse(url: prURL),
              let tracked = trackedPRs(in: appState, mergeSetting: { _ in nil }).0[repo]?
                .first(where: { $0.number == number }) else { return false }
        return tracked.session.branch.map { $0 == headRef } ?? true
    }

    // MARK: One repo

    /// Returns the links to report as ignored, or nil.
    private func tickRepo(_ repo: String, tracked: [CIQueueTracked]) async -> [(url: String, reason: String)]? {
        let now = io.now()
        var rt = runtimes[repo] ?? Runtime()
        defer { runtimes[repo] = rt }

        var entries: [CIQueueEntry] = []
        for t in tracked.sorted(by: { $0.number < $1.number }) {
            switch await io.readPR(repo, t.number) {
            case .success(var pr):
                // The review rule for this PR (crow#1817): approved, or what
                // its repo's lists accept instead.
                pr.gate = mergeGateRulesProvider(t.session.id, repo)
                entries.append(CIQueueEntry(tracked: t, facts: pr))
            case .failure(let e): entries.append(CIQueueEntry(tracked: t, facts: nil, error: e.message))
            }
        }
        rt.checkedAt = now
        let notOwn = entries.filter { !$0.own }.map { e in
            (url: e.tracked.url, reason: "linked from session \(e.tracked.session.name), but its head branch "
                + "\(e.facts?.headRef ?? "?") is not the session branch \(e.tracked.session.branch ?? "?")")
        }

        let controls: CIQueueControls?
        do { controls = try store.load(repo: repo) } catch {
            rt.error = "\(error)"
            rt.state = nil
            CrowLog.automation("ci-queue: \(repo): \(error) — no queue writes until it is fixed")
            return notOwn
        }

        if CIQueuePolicy.followsConvention(entries) {
            conventionSeen[repo] = now
        } else if controls?.holder == nil,
                  conventionSeen[repo].map({ now.timeIntervalSince($0) >= timing.conventionTTL }) ?? true {
            rt.state = nil
            rt.error = nil
            return notOwn + entries.filter(\.own).map { e in
                (url: e.tracked.url, reason: e.error
                    ?? "\(repo) does not follow the CI Gate convention: none of its PRs has a CI Gate check or ci:full")
            }
        }

        var state = CIQueuePolicy.build(repo: repo, entries: entries, controls: controls, keep: controls?.holder)
        rt.state = state
        rt.stopped = controls?.stopped ?? false
        rt.labeled = nil
        rt.error = nil
        let tracked = Set(entries.map(\.tracked.number))
        rt.foreign = await io.labeledOpen(repo).map { $0.filter { !tracked.contains($0.number) } }
        dropStaleDecisions(&rt, state: state, controls: controls)

        if controls?.stopped == true {
            rt.advancing = nil
            return notOwn
        }
        // Fail closed: a queued PR we couldn't read might be the one running
        // the suite.
        if !state.unreadable.isEmpty {
            CrowLog.automation(
                "ci-queue: \(repo): could not read "
                + state.unreadable.map { "#\($0.tracked.number)" }.joined(separator: ", ")
                + " — no queue writes this pass")
            return notOwn
        }

        seedManual(&rt, state: state)
        await previousHolder(repo, &rt, state: &state, controls: controls, now: now)
        if rt.decisions.values.contains(where: { $0.kind == .labelRemoved }) {
            // Waiting on the operator: don't re-add it, don't start another.
            return notOwn
        }
        await strip(repo, &rt, state: state, now: now)

        if let holder = state.holder {
            rt.advancing = nil
            if controls?.holder != holder.number {
                saveHolder(repo, holder.number)
                note(&rt, now, "#\(holder.number) holds ci:full (\(state.holderReason ?? ""))")
            }
            await handleHolder(repo, &rt, holder: holder, now: now)
        } else {
            if controls?.holder != nil { saveHolder(repo, nil) }
            await advance(repo, &rt, state: state, now: now)
        }
        askManual(repo, &rt, state: state)
        return notOwn
    }

    /// The PR the controller last labeled or kept, if it isn't the holder now.
    private func previousHolder(
        _ repo: String, _ rt: inout Runtime, state: inout CIQueueRepoState,
        controls: CIQueueControls?, now: Date
    ) async {
        guard let prev = controls?.holder, state.holder?.number != prev else { return }
        let all = state.queue + state.manualMerge + state.letRun
        if let gone = state.done.first(where: { $0.number == prev }) {
            var took = ""
            if let on = gone.labeledAt, let merged = gone.mergedAt {
                took = " in \(Self.minutes(merged.timeIntervalSince(on)))"
            }
            note(&rt, now, gone.state == "MERGED" ? "#\(prev) merged\(took)" : "#\(prev) closed without merging")
            saveHolder(repo, nil)
            return
        }
        guard let item = all.first(where: { $0.number == prev }) else {
            // No longer a live session's PR.
            saveHolder(repo, nil)
            return
        }
        let pr = item.pr
        let recentSelfWrite = rt.selfWrites[prev].map { now.timeIntervalSince($0) < timing.selfWriteGrace } ?? false
        let removed = !pr.labelConfirmed && pr.unlabeledAt != nil
        guard pr.mergeLabel, !item.held, state.queue.contains(where: { $0.number == prev }),
              removed, !recentSelfWrite else {
            if !recentSelfWrite { saveHolder(repo, nil) }
            return
        }
        let id = "label-removed:\(prev)"
        guard rt.decisions[id] == nil else { return }
        let by = pr.unlabeledBy.map { "@\($0)" } ?? "someone"
        let decision = CIQueueDecision(
            id: id, kind: .labelRemoved, repo: repo, pr: prev, url: pr.url,
            title: "CI queue: ci:full was removed from #\(prev)",
            body: "\(by) took ci:full off #\(prev) \(pr.title), the PR running the suite in \(repo). "
                + "The queue waits: re-add it, skip it (hold it and run the next PR), or stop the queue.",
            actions: [
                .control("Re-add", action: "relabel", repo: repo, pr: prev),
                .control("Skip", action: "hold", repo: repo, pr: prev),
                .control("Stop queue", action: "stop", repo: repo, pr: nil),
            ])
        raise(&rt, decision, now: now)
    }

    /// Strip `ci:full` from every queued PR but the holder.
    private func strip(_ repo: String, _ rt: inout Runtime, state: CIQueueRepoState, now: Date) async {
        if !state.unconfirmed.isEmpty {
            CrowLog.automation(
                "ci-queue: \(repo): " + state.unconfirmed.map { "#\($0)" }.joined(separator: ", ")
                + " still list ci:full, but the label events say it came off — a stale read, left alone")
        }
        for number in state.toStrip {
            guard let item = state.queue.first(where: { $0.number == number }),
                  let label = item.pr.fullLabelName else { continue }
            // Removing the label cancels the PR's in-flight suite (`test.yml`
            // runs with cancel-in-progress), which frees its runners at once.
            if let error = await removeLabel(repo, number, label) {
                CrowLog.automation("ci-queue: \(repo): could not strip ci:full from #\(number): \(error.message)")
                continue
            }
            rt.selfWrites[number] = now
            let by = item.pr.labeledBy.map { " (labeled by @\($0))" } ?? ""
            let holder = state.holder.map { "#\($0.number) holds" } ?? "nothing holds yet"
            note(&rt, now, "stripped ci:full from #\(number)\(by); \(holder)")
            if item.pr.run?.state == .failure {
                notice(&rt, key: "stripped-red:\(number):\(item.pr.head)", CIQueueNotice(
                    repo: repo, pr: number, url: item.pr.url,
                    title: "CI queue: #\(number)'s red suite was hidden",
                    body: "#\(number) \(item.pr.title) had a failed suite when the queue stripped its ci:full. "
                        + "It runs again when its turn comes; tell its coder if the fix shouldn't wait.",
                    actions: [.open(item.pr.url)]))
            }
            // Not ready and not held: no approval put that label there, so a
            // person probably did, for early signal. The rule for those is
            // "let it run", one click away.
            if !item.ready && !item.held {
                notice(&rt, key: "stripped:\(number):\(item.pr.labeledAt.map { "\($0.timeIntervalSince1970)" } ?? "")",
                       CIQueueNotice(
                    repo: repo, pr: number, url: item.pr.url,
                    title: "CI queue: stripped ci:full from #\(number)",
                    body: "#\(number) \(item.pr.title) isn't ready (\(item.reasons.joined(separator: ", "))), "
                        + "so the queue took ci:full off it\(by). If you labeled it to get early signal, "
                        + "let it run: it gets ci:full back and the queue leaves it alone.",
                    actions: [.control("Let it run", action: "let-run", repo: repo, pr: number)]))
            }
        }
    }

    // MARK: Holder

    private func handleHolder(_ repo: String, _ rt: inout Runtime, holder: CIQueueItem, now: Date) async {
        let pr = holder.pr
        let wait = rt.keepWaiting[pr.number].flatMap { $0.sha == pr.head ? $0.since : nil }
        guard let event = CIQueuePolicy.holderEvent(pr, now: now, timing: timing.events, keepWaitingSince: wait)
        else { return }
        switch event {
        case .ciFailed(let sha, let failed):
            guard rt.done.insert("failed:\(pr.number):\(sha)").inserted else { return }
            let names = failed.isEmpty ? "" : " (\(failed.joined(separator: ", ")))"
            var who = "Crow's respond-to-failed-checks asks its coder to fix it."
            if !respondToFailedChecksProvider() {
                who = dispatchFix?(holder.session.id) == true
                    ? "Crow asked its coder to fix it."
                    : "Respond-to-failed-checks is off and the fix couldn't be sent: tell its coder."
            }
            note(&rt, now, "#\(pr.number)'s suite failed\(names); ci:full stays and the queue holds. \(who)")
        case .noFix(let sha, let failedFor):
            let id = "no-fix:\(pr.number):\(sha)"
            guard rt.decisions[id] == nil, !rt.done.contains(id) else { return }
            raise(&rt, CIQueueDecision(
                id: id, kind: .noFix, repo: repo, pr: pr.number, url: pr.url,
                title: "CI queue: no fix for #\(pr.number) yet",
                body: "#\(pr.number) \(pr.title)'s suite failed \(Self.minutes(failedFor)) ago and no new commit "
                    + "has landed, so \(repo)'s queue is stuck behind it. Keep waiting, or skip it "
                    + "(hold it and run the next PR).",
                actions: [
                    .control("Keep waiting", action: "ack", repo: repo, pr: pr.number),
                    .control("Skip (hold it)", action: "hold", repo: repo, pr: pr.number),
                ]), now: now)
        case .greenBehind(let sha):
            guard rt.done.insert("update:\(pr.number):\(sha)").inserted else { return }
            if let error = await updateBranch(repo, pr.number), !Self.isAlreadyUpToDate(error) {
                // The once-per-head key blocks a retry, and holderEvent keeps
                // saying greenBehind while GitHub says BEHIND, so stuckAfterGreen
                // never fires either: hold it and ask, as a failed advance does.
                // The next tick strips the held holder and runs the next PR.
                holdAfterFailedUpdate(repo, &rt, pr: pr, why: "gh pr update-branch: \(error.message)", now: now)
            } else {
                note(&rt, now, "#\(pr.number) is green but behind its base; updated the branch (ci:full stays)")
            }
        case .stuckAfterGreen(let sha, let mss, let armed, let greenFor):
            let id = "stuck:\(pr.number):\(sha)"
            guard rt.decisions[id] == nil, !rt.done.contains(id) else { return }
            let why: String
            if !armed {
                why = autoMergeWatcherEnabledProvider()
                    ? "Crow's merge gate doesn't pass it: crow merge-gate --pr \(pr.url) says why."
                    : "Crow's auto-merge watcher is off, so nothing will merge it "
                        + "(crow automation set --auto-merge-watcher-enabled true)."
            } else {
                why = "Auto-merge is armed, but GitHub says \(mss ?? "?") — usually a missing review "
                    + "or a required check outside the suite."
            }
            raise(&rt, CIQueueDecision(
                id: id, kind: .stuckAfterGreen, repo: repo, pr: pr.number, url: pr.url,
                title: "CI queue: #\(pr.number) is green but not merging",
                body: "#\(pr.number) \(pr.title) passed \(Self.minutes(greenFor)) ago and hasn't merged. \(why)",
                actions: [.open(pr.url)]), now: now)
        case .suiteNotRun(let sha):
            guard rt.done.insert("relabel:\(pr.number):\(sha)").inserted,
                  let label = pr.fullLabelName else { return }
            // A push raced the label: take it off and put it back to run the
            // suite on this head.
            if let error = await removeLabel(repo, pr.number, label) {
                note(&rt, now, "#\(pr.number)'s suite didn't run; could not relabel: \(error.message)")
                return
            }
            rt.selfWrites[pr.number] = now
            if let error = await addLabel(repo, pr.number, CIGateConvention.fullSuiteLabel) {
                note(&rt, now, "#\(pr.number)'s suite didn't run; removed ci:full but could not re-add it: "
                    + error.message)
                return
            }
            note(&rt, now, "#\(pr.number)'s suite didn't run on \(sha.prefix(9)); relabeled to run it")
        }
    }

    // MARK: Advance

    /// No holder: update the next ready PR from its base if it's behind, wait
    /// for a fresh compare to say 0 behind, re-check the approval, wait for
    /// the new head's own run, then add `ci:full`. One step per tick, so a
    /// slow update never blocks another repo.
    private func advance(_ repo: String, _ rt: inout Runtime, state: CIQueueRepoState, now: Date) async {
        let ready = state.queue.filter(\.ready)
        if var adv = rt.advancing {
            guard let item = ready.first(where: { $0.number == adv.pr }) else {
                let why = state.queue.first { $0.number == adv.pr }?.reasons.joined(separator: ", ") ?? "gone"
                note(&rt, now, "stopped advancing #\(adv.pr): \(why)")
                rt.advancing = nil
                return
            }
            let pr = item.pr
            switch adv.phase {
            case .updating:
                if await io.behindBy(repo, pr.base, pr.head) == 0 {
                    // Approvals may be dismissed by a push on some repos.
                    adv.phase = .waitingForRun
                    adv.since = now
                    rt.advancing = adv
                    await waitForRunThenLabel(repo, &rt, pr: pr, now: now)
                } else if now.timeIntervalSince(adv.since) >= timing.updateTimeout {
                    holdAfterFailedUpdate(repo, &rt, pr: pr, why: "still behind \(pr.base) after "
                        + "\(Int(timing.updateTimeout))s", now: now)
                }
            case .waitingForRun:
                await waitForRunThenLabel(repo, &rt, pr: pr, now: now)
            }
            return
        }

        for item in ready {
            let pr = item.pr
            guard let behind = await io.behindBy(repo, pr.base, pr.head) else {
                note(&rt, now, "skipped #\(pr.number): could not compare \(pr.head.prefix(9)) with \(pr.base)")
                continue
            }
            if behind > 0 {
                // Update first: labeling a branch that's behind runs the suite
                // once, then auto-merge updates it and the suite runs again.
                if let error = await updateBranch(repo, pr.number), !Self.isAlreadyUpToDate(error) {
                    holdAfterFailedUpdate(repo, &rt, pr: pr, why: "gh pr update-branch: \(error.message)", now: now)
                    continue
                }
                rt.advancing = Advance(
                    pr: pr.number, phase: .updating, since: now, gated: pr.gatedWorkflows, startSHA: pr.head)
                note(&rt, now, "#\(pr.number) is next; it was \(behind) behind \(pr.base), updating it first")
                return
            }
            rt.advancing = Advance(
                pr: pr.number, phase: .waitingForRun, since: now, gated: pr.gatedWorkflows, startSHA: pr.head)
            await waitForRunThenLabel(repo, &rt, pr: pr, now: now)
            return
        }
    }

    private func waitForRunThenLabel(_ repo: String, _ rt: inout Runtime, pr: CIQueuePR, now: Date) async {
        guard let adv = rt.advancing else { return }
        guard pr.reviewReasons.isEmpty, pr.mergeable != "CONFLICTING" else {
            note(&rt, now, "stopped advancing #\(pr.number): \(pr.reasons.joined(separator: ", ")) after the update")
            rt.advancing = nil
            return
        }
        let started = CIQueuePolicy.headRunStarted(pr, gated: adv.gated)
        guard started || now.timeIntervalSince(adv.since) >= timing.runStartTimeout else { return }
        if let error = await addLabel(repo, pr.number, CIGateConvention.fullSuiteLabel) {
            note(&rt, now, "could not add ci:full to #\(pr.number): \(error.message)")
            rt.advancing = nil
            return
        }
        rt.selfWrites[pr.number] = now
        rt.labeled = pr.number
        rt.advancing = nil
        saveHolder(repo, pr.number)
        let updated = pr.head != adv.startSHA ? " (updated from \(pr.base) first)" : ""
        note(&rt, now, "now running #\(pr.number) \(pr.title)\(updated)")
    }

    /// `gh pr update-branch` on a branch that is already current exits non-zero
    /// with "already up to date"; that isn't a failure.
    static func isAlreadyUpToDate(_ error: CIQueueIOError) -> Bool {
        error.message.localizedCaseInsensitiveContains("up to date")
            || error.message.localizedCaseInsensitiveContains("up-to-date")
    }

    /// An update that failed would fire again at once on the next tick, so
    /// the PR goes on hold and the operator hears why.
    private func holdAfterFailedUpdate(
        _ repo: String, _ rt: inout Runtime, pr: CIQueuePR, why: String, now: Date
    ) {
        rt.advancing = nil
        // Turned over to the train meanwhile: nothing failed.
        guard !trainActsProvider(repo) else { return }
        do {
            try store.update(repo: repo) { c in
                if !c.hold.contains(pr.number) { c.hold.append(pr.number) }
            }
        } catch {
            note(&rt, now, "could not hold #\(pr.number): \(error)")
        }
        note(&rt, now, "held #\(pr.number): \(why)")
        notice(&rt, key: "update-failed:\(pr.number):\(pr.head)", CIQueueNotice(
            repo: repo, pr: pr.number, url: pr.url,
            title: "CI queue: couldn't update #\(pr.number)",
            body: "#\(pr.number) \(pr.title) couldn't be brought up to date with \(pr.base) (\(why)), "
                + "so the queue put it on hold and moved on. Release it once its branch is fixed.",
            actions: [.control("Release", action: "release", repo: repo, pr: pr.number), .open(pr.url)]))
    }

    // MARK: Manual-merge PRs

    /// The manual-merge PRs there at the first read count as seen: they are
    /// listed in the queue view, and a burst of questions on turning the
    /// controller on helps no one (the skill's first report did the same).
    private func seedManual(_ rt: inout Runtime, state: CIQueueRepoState) {
        guard !rt.seeded else { return }
        rt.seeded = true
        rt.seenManual.formUnion(state.manualMerge.map(\.number))
    }

    private func askManual(_ repo: String, _ rt: inout Runtime, state: CIQueueRepoState) {
        let manualList = Set((try? store.load(repo: repo))?.manual ?? [])
        for item in state.manualMerge
        where item.session.mergeSetting != .hold
            && !manualList.contains(item.number) && rt.seenManual.insert(item.number).inserted {
            let pr = item.pr
            let sid = item.session.id.uuidString
            var body = "#\(pr.number) \(pr.title) (session \(item.session.name)) isn't set to Ship, "
                + "so it's outside \(repo)'s queue and Crow won't merge it. Ship queues it. Hold leaves it alone."
            if pr.fullLabel, let holder = state.holder {
                body += " Shipping it strips its ci:full until its turn: #\(holder.number) holds the repo."
            }
            raise(&rt, CIQueueDecision(
                id: "manual:\(pr.number)", kind: .newManualPR, repo: repo, pr: pr.number, url: pr.url,
                title: "CI queue: new session PR #\(pr.number) isn't set to Ship",
                body: body,
                actions: [
                    CIQueueAction(
                        label: "Ship", method: "set-autonomy",
                        params: ["session_id": .string(sid), "autonomy": .string("ship")],
                        cli: "crow set-autonomy --session \(sid) ship"),
                    CIQueueAction(
                        label: "Hold", method: "set-autonomy",
                        params: ["session_id": .string(sid), "autonomy": .string("hold")],
                        cli: "crow set-autonomy --session \(sid) hold"),
                ]), now: io.now())
        }
    }

    // MARK: Decisions

    private func raise(_ rt: inout Runtime, _ decision: CIQueueDecision, now: Date) {
        rt.decisions[decision.id] = decision
        note(&rt, now, decision.title.replacingOccurrences(of: "CI queue: ", with: "") + " — waiting on you")
        onNotice?(CIQueueNotice(
            repo: decision.repo, pr: decision.pr, url: decision.url,
            title: decision.title, body: decision.body, actions: decision.actions))
    }

    private func notice(_ rt: inout Runtime, key: String, _ notice: CIQueueNotice) {
        guard rt.done.insert(key).inserted else { return }
        onNotice?(notice)
    }

    /// Drop the decisions whose question went away on its own.
    private func dropStaleDecisions(_ rt: inout Runtime, state: CIQueueRepoState, controls: CIQueueControls?) {
        let open = state.queue + state.manualMerge + state.letRun + (state.holder.map { [$0] } ?? [])
        for (id, d) in rt.decisions {
            let item = open.first { $0.number == d.pr }
            let keep: Bool
            switch d.kind {
            case .labelRemoved:
                keep = item.map { !$0.pr.labelConfirmed && !$0.held && $0.pr.mergeLabel } ?? false
                    && controls?.holder == d.pr
            case .noFix, .stuckAfterGreen:
                let sha = id.split(separator: ":").last.map(String.init)
                keep = state.holder?.number == d.pr && state.holder?.pr.head == sha
            case .newManualPR:
                keep = state.manualMerge.contains { $0.number == d.pr && $0.session.mergeSetting != .hold }
                    && !(controls?.manual.contains(d.pr) ?? false)
            }
            if !keep { rt.decisions[id] = nil }
        }
    }

    private func note(_ rt: inout Runtime, _ at: Date, _ text: String) {
        rt.events.append((at, text))
        if rt.events.count > 20 { rt.events.removeFirst(rt.events.count - 20) }
        CrowLog.automation("ci-queue: \(text)")
    }

    private func saveHolder(_ repo: String, _ number: Int?) {
        do {
            try store.update(repo: repo) { $0.holder = number }
        } catch {
            CrowLog.automation("ci-queue: \(repo): could not record the holder: \(error)")
        }
    }

    /// The links the last pass skipped; `filter` narrows them to one repo.
    func currentIgnored(filter: String?) -> [(url: String, reason: String)] {
        guard let filter else { return ignored }
        return ignored.filter { $0.url.lowercased().contains("github.com/\(filter)/pull/") }
    }

    static func minutes(_ seconds: TimeInterval) -> String { "\(max(0, Int(seconds / 60)))m" }
}

// MARK: - Operator actions

extension CIQueueController {
    /// The `ci-queue-control` actions: the queue view's and the notifications'
    /// buttons, and the `crow ci-queue` verbs.
    public enum Action: String, CaseIterable, Sendable {
        /// `order` puts the PR at the front ("Move first").
        case hold, release, order, stop, start, ack, relabel, leave
        case letRun = "let-run"

        public var needsPR: Bool { self != .stop && self != .start }
    }

    public struct ActionError: LocalizedError, CustomStringConvertible, Equatable {
        public let description: String
        init(_ d: String) { description = d }
        public var errorDescription: String? { description }
    }

    /// Apply one operator action, then tick so it takes effect now. Returns a
    /// one-line summary.
    @discardableResult
    public func perform(_ action: Action, repo rawRepo: String, pr: Int?) async throws -> String {
        let repo = rawRepo.lowercased()
        guard CIQueueControlsStore.isRepoSlug(repo) else { throw ActionError("repo must be owner/name (got \(rawRepo))") }
        if action.needsPR, pr == nil { throw ActionError("\(action.rawValue) needs a PR number") }
        guard !trainActsProvider(repo) else {
            throw ActionError("the merge train acts in \(repo), so the CI queue leaves it alone. Set a PR to Ship or "
                + "Hold instead, or press Merge PR to put it at the front (crow merge-train status --repo \(repo))")
        }
        let n = pr ?? 0
        var rt = runtimes[repo] ?? Runtime()
        defer { runtimes[repo] = rt; kick() }
        let now = io.now()
        let summary: String
        switch action {
        case .hold:
            try store.update(repo: repo) { c in
                if !c.hold.contains(n) { c.hold.append(n) }
                c.run.removeAll { $0 == n }
            }
            rt.decisions = rt.decisions.filter { $0.value.pr != n }
            if rt.advancing?.pr == n { rt.advancing = nil }
            summary = "held #\(n): never labeled, stripped if it carries ci:full"
        case .release:
            try store.update(repo: repo) { c in
                c.hold.removeAll { $0 == n }
                c.run.removeAll { $0 == n }
                c.manual.removeAll { $0 == n }
            }
            summary = "released #\(n): back in the queue"
        case .order:
            try store.update(repo: repo) { c in
                c.order.removeAll { $0 == n }
                c.order.insert(n, at: 0)
            }
            summary = "moved #\(n) to the front"
        case .stop:
            try store.update(repo: repo) { $0.stopped = true }
            rt.stopped = true
            rt.advancing = nil
            rt.decisions.removeAll()
            summary = "stopped \(repo)'s queue: no more queue writes there"
        case .start:
            try store.update(repo: repo) { $0.stopped = false }
            rt.stopped = false
            summary = "started \(repo)'s queue"
        case .ack:
            guard let holder = rt.state?.holder, holder.number == n else {
                throw ActionError("#\(n) isn't \(repo)'s holder, so there's no failure to keep waiting on")
            }
            rt.keepWaiting[n] = (holder.pr.head, now)
            rt.decisions = rt.decisions.filter { !($0.value.pr == n && $0.value.kind == .noFix) }
            summary = "keep waiting on #\(n): asked again in \(Self.minutes(timing.events.noFixAfter))"
        case .relabel:
            // Only a queued session PR, and only when nothing else holds:
            // the next pass keeps the relabeled PR and would strip a running
            // holder.
            let state = try queueState(repo)
            if let holder = state.holder, holder.number != n {
                throw ActionError("#\(holder.number) holds \(repo); hold it first if #\(n) should run instead")
            }
            guard state.holder?.number == n || state.queue.contains(where: { $0.number == n }) else {
                throw ActionError("#\(n) isn't a queued session PR in \(repo) (open, on its session's branch, with crow:merge)")
            }
            if let error = await addLabel(repo, n, CIGateConvention.fullSuiteLabel) {
                throw ActionError("could not add ci:full to #\(n): \(error.message)")
            }
            rt.selfWrites[n] = now
            rt.labeled = n
            try store.update(repo: repo) { c in
                c.holder = n
                c.hold.removeAll { $0 == n }
            }
            rt.decisions = rt.decisions.filter { !($0.value.pr == n && $0.value.kind == .labelRemoved) }
            summary = "re-added ci:full to #\(n)"
        case .leave:
            // "Merge this one by hand" is the PR's own setting, Hold, since
            // crow#1977. The queue file's `manual` list is only read.
            let items = rt.state.map { $0.queue + $0.manualMerge + $0.letRun + [$0.holder].compactMap { $0 } } ?? []
            guard let item = items.first(where: { $0.number == n }) else {
                throw ActionError("#\(n) isn't a session PR the queue has read in \(repo). Put its session on Hold: "
                    + "crow set-autonomy --session <uuid> hold")
            }
            guard let holdMerge else { throw ActionError("this queue can't change a PR's merge setting") }
            try await holdMerge(item.session.id)
            rt.decisions = rt.decisions.filter { $0.value.pr != n }
            if rt.advancing?.pr == n { rt.advancing = nil }
            summary = "#\(n) is on Hold: never queued, never merged by Crow"
        case .letRun:
            let state = try queueState(repo)
            let candidates = state.queue + state.letRun + [state.holder].compactMap { $0 }
            guard candidates.contains(where: { $0.number == n }) else {
                throw ActionError("#\(n) isn't a session PR in \(repo)'s queue")
            }
            try store.update(repo: repo) { c in
                if !c.run.contains(n) { c.run.append(n) }
                c.hold.removeAll { $0 == n }
            }
            // A fresh read: the last pass's snapshot predates its own strip.
            if case .success(let pr) = await io.readPR(repo, n), pr.isOpen, !pr.fullLabel {
                if let error = await addLabel(repo, n, CIGateConvention.fullSuiteLabel) {
                    throw ActionError("let #\(n) run, but could not put ci:full back: \(error.message)")
                }
                rt.selfWrites[n] = now
            }
            summary = "letting #\(n) run outside the queue: never stripped, never labeled"
        }
        note(&rt, now, summary)
        return summary
    }

    /// The repo's queue as the last pass read it, for the actions that add
    /// `ci:full` and so must only touch a queued session PR.
    private func queueState(_ repo: String) throws -> CIQueueRepoState {
        guard enabledProvider() else { throw ActionError("the CI queue is off (crow ci-queue set --enabled true)") }
        guard let state = runtimes[repo]?.state else {
            throw ActionError("the queue hasn't read \(repo) yet, or it isn't queueable — see crow ci-queue status")
        }
        return state
    }
}

// MARK: - Values

public struct CIQueueIOError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// A button: an RPC to call (each also a `crow` verb), or a URL to open.
public struct CIQueueAction: Equatable, Sendable {
    public var label: String
    public var method: String?
    public var params: [String: JSONValue]
    public var cli: String?
    public var url: String?

    public init(
        label: String, method: String? = nil, params: [String: JSONValue] = [:], cli: String? = nil,
        url: String? = nil
    ) {
        self.label = label
        self.method = method
        self.params = params
        self.cli = cli
        self.url = url
    }

    static func control(_ label: String, action: String, repo: String, pr: Int?) -> CIQueueAction {
        var params: [String: JSONValue] = ["repo": .string(repo), "action": .string(action)]
        if let pr { params["pr"] = .int(pr) }
        return CIQueueAction(
            label: label, method: "ci-queue-control", params: params,
            cli: "crow ci-queue \(action) --repo \(repo)" + (pr.map { " --pr \($0)" } ?? ""))
    }

    static func open(_ url: String) -> CIQueueAction { CIQueueAction(label: "Open PR", url: url) }

    public var json: JSONValue {
        var o: [String: JSONValue] = ["label": .string(label)]
        if let method {
            o["method"] = .string(method)
            o["params"] = .object(params)
        }
        if let cli { o["cli"] = .string(cli) }
        if let url { o["url"] = .string(url) }
        return .object(o)
    }
}

/// Something the operator should hear about, with its buttons.
public struct CIQueueNotice: Equatable, Sendable {
    public var repo: String
    public var pr: Int
    public var url: String
    public var title: String
    public var body: String
    public var actions: [CIQueueAction]
}

/// A question only the operator can answer. The queue keeps it until it's
/// answered or goes away on its own.
public struct CIQueueDecision: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case labelRemoved = "label_removed"
        case noFix = "no_fix"
        case newManualPR = "new_manual_pr"
        case stuckAfterGreen = "stuck_after_green"
    }

    public var id: String
    public var kind: Kind
    public var repo: String
    public var pr: Int
    public var url: String
    public var title: String
    public var body: String
    public var actions: [CIQueueAction]
}

/// Keeps argv values `gh` would read as flags out of a compare path.
enum GitHubSafe {
    static func ref(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("-") && !s.contains("..")
            && s.allSatisfy { $0.isLetter || $0.isNumber || "/_.-".contains($0) }
    }
}
