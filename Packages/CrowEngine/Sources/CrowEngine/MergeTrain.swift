import CrowCore
import CrowProvider
import Foundation

/// The merge train (crow#1978, crow#1983, ADR 0047): per repo, the one part of
/// crowd that decides every `ci:full`, every update of a branch for being
/// behind, and every merge.
///
/// In a repo the operator turned it on for (``MergeTrainSettings``) it **acts**:
/// it takes those steps, and the rest of crowd leaves them to it
/// (``acts(in:)``). Everywhere else, while the `merge.trainShadow` trial is on,
/// it only plans: a step that is due is logged beside what happens to the PR
/// (``MergeTrainLog``), and `crow merge-train compare` sets the two side by
/// side. Every write goes through ``actuator(for:)``, which has none to give
/// for a repo where the train doesn't act.
///
/// The rules are ``MergeTrainPolicy``. This type reads GitHub, remembers whose
/// turn it is, and takes the steps. Nearly all of a car's state is read from
/// GitHub again on each pass. What GitHub can't say, which car has the turn and
/// since when, is in one file, so a restart goes on where it was.
@MainActor
public final class MergeTrain {
    // MARK: IO

    /// What the train reads. The writes are ``Actuator``.
    public struct IO: Sendable {
        public var readPR: @Sendable (_ repo: String, _ number: Int) async -> Result<CIQueuePR, CIQueueIOError>
        /// The open PRs carrying `ci:full`; nil when unreadable.
        public var labeledOpen: @Sendable (_ repo: String) async -> [CIQueueForeignPR]?
        /// Commits `sha` is behind `base`; nil when the compare failed.
        public var behindBy: @Sendable (_ repo: String, _ base: String, _ sha: String) async -> Int?
        /// Whether `base` takes only up-to-date branches; nil when unreadable.
        public var requiresUpToDate: @Sendable (_ prURL: String, _ base: String) async -> Bool?
        public var now: @Sendable () -> Date

        public init(
            readPR: @escaping @Sendable (String, Int) async -> Result<CIQueuePR, CIQueueIOError>,
            labeledOpen: @escaping @Sendable (String) async -> [CIQueueForeignPR]?,
            behindBy: @escaping @Sendable (String, String, String) async -> Int?,
            requiresUpToDate: @escaping @Sendable (String, String) async -> Bool?,
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.readPR = readPR
            self.labeledOpen = labeledOpen
            self.behindBy = behindBy
            self.requiresUpToDate = requiresUpToDate
            self.now = now
        }

        /// `gh`, through the CI queue's reads.
        public static func live(shell: ShellRunner = ProcessShellRunner()) -> IO {
            let reads = CIQueueController.IO.live(shell: shell)
            let backend = GitHubCodeBackend(shellRunner: shell)
            return IO(
                readPR: reads.readPR, labeledOpen: reads.labeledOpen, behindBy: reads.behindBy,
                requiresUpToDate: { url, base in
                    guard GitHubSafe.ref(base) else { return nil }
                    return try? await backend.baseRequiresUpToDateBranch(prURL: url, baseBranch: base)
                })
        }
    }

    /// The writes.
    struct Actuator: Sendable {
        var addLabel: @Sendable (_ repo: String, _ number: Int) async -> CIQueueIOError?
        var removeLabel: @Sendable (_ repo: String, _ number: Int) async -> CIQueueIOError?
        var updateBranch: @Sendable (_ repo: String, _ number: Int) async -> CIQueueIOError?
        /// Merges `head`, and refuses any other.
        var merge: @Sendable (_ repo: String, _ number: Int, _ head: String) async -> CIQueueIOError?
    }

    // MARK: Memory

    /// What a restart must not lose, per repo.
    struct RepoMemory: Codable, Equatable {
        struct Turn: Codable, Equatable {
            var pr: Int
            var since: Date
            var state: MergeTrainState = .ready
            var stuckSince: Date?
            /// Waiting for a suite outside the train since.
            var yieldingSince: Date?
            /// Commits it was behind at the last pass.
            var behind: Int?
            /// When the train last counted a suite in this turn.
            var testedAt: Date?
        }

        /// A PR as the last pass saw it, to tell what changed.
        struct Seen: Codable, Equatable {
            var head: String
            var headSince: Date
            var labeledAt: Date?
            var unlabeledAt: Date?
            var suiteAt: Date?
            var suiteEnded = false
            /// The car's state after the last pass.
            var state: MergeTrainState?
            var title: String
            var url: String
        }

        struct Step: Codable, Equatable {
            var plannedAt: Date
            var triedAt: Date?
            var tries = 0
            var error: String?
            /// The error is one that passes by itself, so it wasn't a try.
            var passing: Bool?
        }

        var turn: Turn?
        var seen: [Int: Seen] = [:]
        /// By `kind:pr:head`.
        var steps: [String: Step] = [:]
        /// `suite:pr:head` and `refused:pr:head`, already logged.
        var logged: Set<String> = []
        /// The workflows that hold the `CI Gate` job, as last seen.
        var gatedWorkflows: [String] = []
        var conventionAt: Date?
        struct Merge: Codable, Equatable {
            var at: Date
            var base: String
        }

        /// Cars that merged lately.
        var merges: [Int: Merge] = [:]
        /// The cars that have `ci:full` on the train's account: it counted on
        /// a suite, or updated a labeled branch. While the label stays on,
        /// each new head runs a suite the train would have paid for.
        var labelIsOurs: Set<Int> = []
        /// Shadow only: the cars that gave up the turn, by ``standing(_:)``
        /// then. One isn't offered it again until that changes, or two cars
        /// nobody acts on would hand it back and forth.
        var passedOver: [Int: String] = [:]

        /// The operator pressed Merge PR for it (crow#1983).
        struct Asked: Codable, Equatable {
            var pr: Int
            var session: UUID
            var at: Date
        }

        /// The cars at the front of the train, the last one asked for first,
        /// each until it leaves. Optional, as a file from before has none.
        var asked: [Asked]?
    }

    /// One PR on the train, as the last pass left it.
    public struct Car: Sendable, Equatable {
        public var pr: CIQueuePR
        public var session: CIQueueSessionRef
        public var need: MergeTrainNeed
        /// Its base takes only up-to-date branches, so it needs a turn.
        public var strict: Bool
        public var hasTurn: Bool
        /// From 1, in the order the train takes them.
        public var place: Int
    }

    struct Repo {
        var cars: [Car] = []
        var gated = false
        var checkedAt: Date
        var unreadable: [Int: String] = [:]
        var strict: Set<Int> = []
        /// The train took its steps in this pass, or would have.
        var acts = false
    }

    let appState: AppState
    let io: IO
    /// Private: ``actuator(for:)`` is the only way to it.
    private let writes: Actuator?
    private let directory: URL
    public let log: MergeTrainLog
    public var timing = MergeTrainPolicy.Timing()
    /// The trial flag `merge.trainShadow`: plan in the repos where the train
    /// doesn't act. Read fresh on every tick.
    public var enabledProvider: @MainActor () -> Bool
    /// Where the train acts, read fresh before every write. It acts there
    /// whether or not the trial is on.
    public var settingsProvider: @MainActor () -> MergeTrainSettings = { MergeTrainSettings() }
    public var mergeSettingProvider: @MainActor (_ session: Session) -> SessionAutonomy? = { _ in nil }
    /// The merge gate's review rule for a session's PR.
    public var mergeGateRulesProvider: @MainActor (_ sessionID: UUID, _ repo: String) -> MergeGateRules = { _, _ in
        MergeGateRules(approval: .unattended)
    }

    /// Whether a commit of the PR carries the trailer of a session here. Crow
    /// takes no step for a PR nobody's session wrote, unless the operator
    /// pressed Merge PR for it. Asked once per head.
    var crowAuthoredProvider: @MainActor (_ pr: CIQueuePR, _ sessionID: UUID) async -> Result<Bool, CIQueueIOError> = {
        _, _ in .success(true)
    }
    /// The train merged a PR. `asked`: the operator pressed Merge PR for it.
    var onMerged: (@MainActor (_ sessionID: UUID, _ pr: CIQueuePR, _ asked: Bool) -> Void)?

    /// The last pass, by repo.
    private(set) var repos: [String: Repo] = [:]
    private var memory: [String: RepoMemory]
    private var strictBases: [String: (value: Bool?, at: Date)] = [:]
    /// By `repo#pr:head`.
    private var authored: [String: Bool] = [:]
    /// The sessions of the cars in the pass that is running.
    private var riders: [Int: CIQueueSessionRef] = [:]
    private var ticking = false
    private var rerun = false
    /// Changes to ``memory`` asked for while a pass is running. It holds a copy
    /// of its repo's across its reads, and would write it over them.
    private var inbox: [(repo: String, change: (inout RepoMemory) -> Void)] = []
    private var lastMode = "off"
    private var loop: Task<Void, Never>?
    /// Whether ``kick()`` ticks at once. Off in tests, which tick by hand.
    var tickAfterActions = true

    static let stateFileName = "merge-train.json"
    /// Between passes.
    static let interval: TimeInterval = 60
    /// Between passes while a step was just taken, or is about to be. Not
    /// while one that failed waits for its next try.
    static let fastInterval: TimeInterval = 15
    /// In shadow nobody takes the step the train planned, so after this the
    /// turn goes to another car, or one PR would hide the plan for the rest.
    static let shadowPatience: TimeInterval = 1800
    /// How long a step that failed too often keeps a car from the turn.
    static let failedFor: TimeInterval = 3600
    static let conventionKept: TimeInterval = 86_400
    /// How long a repo stays in the status after its last log row: as far back
    /// as the page's comparison goes.
    static let shownFor: TimeInterval = 7 * 86_400
    /// GraphQL points left below which a shadow pass waits: the board poll and
    /// the merge watchers need them more.
    static let rateLimitFloor = 1_000

    public convenience init(
        appState: AppState, directory: URL, shell: ShellRunner = ProcessShellRunner(),
        enabledProvider: @escaping @MainActor () -> Bool
    ) {
        self.init(
            appState: appState, directory: directory, io: .live(shell: shell), actuator: .live(shell: shell),
            enabledProvider: enabledProvider)
    }

    init(
        appState: AppState, directory: URL, io: IO, actuator: Actuator?,
        enabledProvider: @escaping @MainActor () -> Bool
    ) {
        self.appState = appState
        self.directory = directory
        self.io = io
        writes = actuator
        self.enabledProvider = enabledProvider
        log = MergeTrainLog(directory: directory, now: io.now())
        memory = Self.load(directory.appendingPathComponent(Self.stateFileName))
    }

    /// Whether the train is in charge of `repo` (`owner/name`, any case): it
    /// alone adds or removes `ci:full`, updates a branch for being behind, and
    /// merges. Every other part of crowd that does one of these asks first.
    public func acts(in repo: String) -> Bool { writes != nil && settingsProvider().acts(in: repo) }

    /// The repos it acts in: none when it was built without a way to write.
    public var actingRepos: [String] { writes == nil ? [] : settingsProvider().actingRepos }

    /// The writes, only where the train acts. Asked for right before each one,
    /// so turning a repo back to planning stops them at once.
    func actuator(for repo: String) -> Actuator? { acts(in: repo) ? writes : nil }

    func memory(of repo: String) -> RepoMemory? { memory[repo] }

    private static func load(_ url: URL) -> [String: RepoMemory] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        do {
            return try JSONDecoder().decode([String: RepoMemory].self, from: data)
        } catch {
            CrowLog.automation("merge-train: \(url.lastPathComponent) can't be read, starting afresh: \(error)")
            return [:]
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(memory).write(
                to: directory.appendingPathComponent(Self.stateFileName), options: .atomic)
        } catch {
            CrowLog.automation("merge-train: \(Self.stateFileName) wasn't written: \(error)")
        }
    }

    // MARK: Loop

    /// Tick until ``stop()``. The loop holds the train, as the daemon's other
    /// polls do.
    public func start() {
        loop?.cancel()
        loop = Task { [self] in
            while !Task.isCancelled {
                await tick()
                try? await Task.sleep(nanoseconds: UInt64(nextInterval * 1_000_000_000))
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    var nextInterval: TimeInterval {
        // Planning has nothing to hurry for.
        repos.values.contains { $0.acts && $0.cars.contains { Self.isPressing($0.need) } }
            ? Self.fastInterval : Self.interval
    }

    /// Whether the car is about to need the train. One whose step failed keeps
    /// that step: given up on, or waiting for GitHub to work again, it is in no
    /// hurry (``withTrouble(_:_:_:_:now:)``).
    private static func isPressing(_ need: MergeTrainNeed) -> Bool {
        switch need.progress {
        case .moving: need.step != nil || need.state == .updating
        case .stuck: need.step == nil && need.state == .updating
        case .stopped: false
        }
    }

    /// Tick now, or right after the pass that is running.
    func kick() {
        guard tickAfterActions else { return }
        Task { [self] in await tick() }
    }

    /// One pass over every repo with a Ship PR.
    public func tick() async {
        guard !ticking else { return rerun = true }
        ticking = true
        defer { ticking = false }
        repeat {
            rerun = false
            await passes()
            let changes = inbox
            inbox = []
            for (repo, change) in changes { apply(change, to: repo) }
        } while rerun
    }

    /// Change what the train remembers of `repo`, now or once no pass is
    /// running.
    private func remember(_ repo: String, _ change: @escaping (inout RepoMemory) -> Void) {
        guard !ticking else { return inbox.append((repo, change)) }
        apply(change, to: repo)
    }

    private func apply(_ change: (inout RepoMemory) -> Void, to repo: String) {
        change(&memory[repo, default: RepoMemory()])
        save()
    }

    private func passes() async {
        let planning = enabledProvider()
        let acting = actingRepos
        let mode = (acting.isEmpty ? [] : ["acts in \(acting.joined(separator: ", "))"])
            + (planning ? ["only plans \(acting.isEmpty ? "" : "else")where"] : [])
        if lastMode != mode.joined(separator: ", ") {
            lastMode = mode.joined(separator: ", ")
            CrowLog.automation("merge-train: " + (mode.isEmpty ? "off" : lastMode))
        }
        let before = memory
        defer { if memory != before { save() } }
        // A Merge PR click counts only while the train acts, so turning it on
        // again doesn't merge what was asked for before.
        for repo in memory.keys where !acting.contains(repo) { memory[repo]?.asked = nil }
        guard planning || !acting.isEmpty else { return repos = [:] }

        var (tracked, _) = CIQueueController.trackedPRs(in: appState, mergeSetting: mergeSettingProvider)
        addShipped(in: Set(acting), to: &tracked)
        for repo in acting { addAsked(repo, to: &tracked) }
        var names = Set(acting)
        if planning {
            names.formUnion(tracked.keys)
            names.formUnion(memory.keys)
            names.formUnion(log.repos(since: io.now().addingTimeInterval(-Self.shownFor)))
        }
        repos = repos.filter { names.contains($0.key) }
        let low = appState.githubRateLimit.map { $0.remaining < Self.rateLimitFloor && $0.resetAt > io.now() } ?? false
        for repo in names.sorted() {
            // Either may change while another repo's pass runs.
            let acts = acts(in: repo)
            guard acts || enabledProvider() else {
                repos[repo] = nil
                continue
            }
            if low, !acts { continue }
            await pass(repo, tracked: tracked[repo] ?? [], acts: acts)
        }
    }

    /// The other Ship PRs the auto-merge watcher would merge, in the repos where
    /// it leaves them to the train: of a finished session, a job's, or one
    /// snoozed with no end time. Nothing else would merge them there. Only PRs
    /// the last board poll saw open: most finished sessions' PRs are merged,
    /// and reading each on every tick would spend the rate limit on nothing.
    /// Until the first poll after a restart says, those that were on the train
    /// still are, or one would lose its turn and its suite.
    private func addShipped(in acting: Set<String>, to tracked: inout [String: [CIQueueTracked]]) {
        guard !acting.isEmpty else { return }
        // The first session that links a PR stands for it on the train.
        for session in appState.sessionsManagersLast where AutoMergeController.sessionEligibleForAutoMerge(session) {
            guard let link = appState.links(for: session.id).first(where: { $0.linkType == .pr }),
                  let (repo, number) = CIQueueTracked.parse(url: link.url), acting.contains(repo),
                  tracked[repo]?.contains(where: { $0.number == number }) != true,
                  appState.prStatus[session.id].map({ $0.isOpen && !$0.isMerged })
                      ?? (memory[repo]?.seen[number] != nil),
                  mergeSettingProvider(session) == .ship else { continue }
            tracked[repo, default: []].append(CIQueueTracked(
                repo: repo, number: number, url: link.url,
                session: CIQueueSessionRef(
                    id: session.id, name: session.name, status: session.status.rawValue, branch: nil,
                    mergeSetting: .ship)))
        }
    }

    /// The cars the operator pressed Merge PR for, also ones whose session the
    /// train wouldn't look at: a finished one, or a review. One whose session
    /// is gone, or was set to Ask me or Hold since, is no longer asked for.
    private func addAsked(_ repo: String, to tracked: inout [String: [CIQueueTracked]]) {
        guard let asked = memory[repo]?.asked else { return }
        var kept: [RepoMemory.Asked] = []
        for ask in asked {
            guard let session = appState.sessions.first(where: { $0.id == ask.session }) else { continue }
            let setting = mergeSettingProvider(session)
            guard setting == nil || setting == .ship else { continue }
            kept.append(ask)
            if tracked[repo]?.contains(where: { $0.number == ask.pr && $0.session.id == ask.session }) == true { continue }
            // Another session's link to the PR, if it has one, gives way.
            tracked[repo]?.removeAll { $0.number == ask.pr }
            tracked[repo, default: []].append(CIQueueTracked(
                repo: repo, number: ask.pr, url: "https://github.com/\(repo)/pull/\(ask.pr)",
                session: CIQueueSessionRef(
                    id: session.id, name: session.name, status: session.status.rawValue, branch: nil,
                    mergeSetting: setting)))
        }
        memory[repo]?.asked = kept.isEmpty ? nil : kept
    }

    // MARK: One repo

    private func pass(_ repo: String, tracked: [CIQueueTracked], acts: Bool) async {
        let now = io.now()
        var m = memory[repo] ?? RepoMemory()
        var out = Repo(checkedAt: now)
        out.acts = acts
        // Passing over is for a plan nobody carries out.
        if acts { m.passedOver = [:] }
        let asked = m.asked?.map(\.pr) ?? []
        defer {
            riders = [:]
            // A repo with nothing on the train and nothing to remember goes,
            // once what merged there is no longer news.
            let empty = !acts && out.cars.isEmpty && out.unreadable.isEmpty && m.seen.isEmpty
                && !log.repos(since: now.addingTimeInterval(-Self.shownFor)).contains(repo)
            repos[repo] = empty ? nil : out
            memory[repo] = empty ? nil : m
        }

        var sessions: [Int: CIQueueSessionRef] = [:]
        var prs: [CIQueuePR] = []
        for t in tracked.filter({ $0.session.mergeSetting == .ship || asked.contains($0.number) })
            .sorted(by: { $0.number < $1.number }) {
            switch await io.readPR(repo, t.number) {
            case .failure(let error): out.unreadable[t.number] = error.message
            case .success(var pr):
                pr.mergeAsked = asked.contains(t.number)
                // Where the train acts, the Crow-Session trailer says whose PR
                // it is, whatever its branch: see ``crowAuthoredProvider``.
                guard acts || CIQueueEntry(tracked: t, facts: pr).own else { continue }
                pr.gate = await gateRules(repo, pr, session: t.session.id)
                guard pr.isOpen else {
                    leave(repo, &m, number: pr.number, pr: pr, now: now)
                    continue
                }
                observe(repo, &m, pr: pr, now: now)
                sessions[pr.number] = t.session
                prs.append(pr)
            }
        }
        // A merge completes its session, so a car that is gone is read once
        // more to learn how it went.
        for number in m.seen.keys.sorted() where sessions[number] == nil && out.unreadable[number] == nil {
            guard case .success(let pr) = await io.readPR(repo, number) else { continue }
            leave(repo, &m, number: number, pr: pr, now: now)
        }
        riders = sessions

        if prs.contains(where: \.showsConvention) { m.conventionAt = now }
        out.gated = m.conventionAt.map { now.timeIntervalSince($0) < Self.conventionKept } ?? false
        let gated = Set(prs.flatMap(\.gatedWorkflows))
        if !gated.isEmpty { m.gatedWorkflows = gated.sorted() }

        for pr in prs where await isStrict(repo, pr, now: now) { out.strict.insert(pr.number) }
        // Whatever the car waits for: an update makes an approval stale, and
        // its suite runs all the same.
        for pr in prs where out.gated && m.labelIsOurs.contains(pr.number) && pr.labelConfirmed
            && [.running, .success, .failure].contains(pr.run?.state) {
            countSuite(repo, &m, pr: pr, now: now)
        }
        var needs: [Int: MergeTrainNeed] = [:]
        // A held PR never merges, so its suite puts nothing behind. One on Ask
        // me may, and isn't on the train.
        let held = tracked.filter { $0.session.mergeSetting == .hold }.map(\.number)
        await runStrict(repo, &m, out: out, prs: prs.filter { out.strict.contains($0.number) },
                        notAwaited: Set(sessions.keys).union(held), needs: &needs, now: now)
        // Off a strict base no merge puts another PR behind, so each goes as
        // soon as it can.
        for pr in prs where !out.strict.contains(pr.number) {
            let turn = MergeTrainPolicy.Turn(
                headSince: m.seen[pr.number]?.headSince ?? now, gatedWorkflows: m.gatedWorkflows,
                last: m.seen[pr.number]?.state ?? .queued)
            let need = withTrouble(MergeTrainPolicy.need(
                pr, strict: false, gated: out.gated, turn: turn, now: now, timing: timing), repo, pr, m, now: now)
            needs[pr.number] = need
            await take(repo, &m, pr: pr, need: need, gated: out.gated, now: now)
        }

        for (number, need) in needs { m.seen[number]?.state = need.state }
        let front = m.turn?.pr
        func rank(_ pr: CIQueuePR) -> Int { pr.number == front ? -1 : asked.firstIndex(of: pr.number) ?? .max }
        out.cars = prs.sorted {
            rank($0) != rank($1) ? rank($0) < rank($1) : MergeTrainPolicy.inOrder($0, $1)
        }.enumerated().compactMap { index, pr in
            guard let session = sessions[pr.number], let need = needs[pr.number] else { return nil }
            return Car(
                pr: pr, session: session, need: need, strict: out.strict.contains(pr.number),
                hasTurn: pr.number == front, place: index + 1)
        }
    }

    private func isStrict(_ repo: String, _ pr: CIQueuePR, now: Date) async -> Bool {
        let key = "\(repo)\n\(pr.base)"
        if let known = strictBases[key], now.timeIntervalSince(known.at) < (known.value == nil ? 300 : 3600) {
            return known.value ?? true
        }
        let value = await io.requiresUpToDate(pr.url, pr.base)
        strictBases[key] = (value, now)
        // One that can't be read counts as strict: at worst a branch is
        // updated that didn't need it.
        return value ?? true
    }

    // MARK: The turn

    private func runStrict(
        _ repo: String, _ m: inout RepoMemory, out: Repo, prs: [CIQueuePR], notAwaited: Set<Int>,
        needs: inout [Int: MergeTrainNeed], now: Date
    ) async {
        // A person may have labeled one the train won't touch. Known now, it
        // neither gets the turn nor counts as one of the train's suites.
        for pr in prs where out.acts && pr.labelConfirmed && !pr.mergeAsked {
            _ = await isCrowAuthored(repo, pr, session: riders[pr.number]?.id)
        }
        for pr in prs {
            needs[pr.number] = MergeTrainPolicy.need(
                pr, strict: true, gated: out.gated, turn: nil, last: m.seen[pr.number]?.state, now: now,
                timing: timing)
            if let reason = notOurs(repo, pr) { needs[pr.number] = Self.notOursNeed(reason) }
        }
        // Nor does it take the label off one it leaves alone, so that suite is
        // awaited like any other person's.
        let notAwaited = notAwaited.subtracting(prs.filter { notOurs(repo, $0) != nil }.map(\.number))
        let asked = m.asked?.map(\.pr) ?? []
        if let turn = m.turn, !prs.contains(where: { $0.number == turn.pr }) {
            // The one that may be running a suite can't be read: no steps.
            if out.unreadable[turn.pr] != nil { return }
            m.turn = nil
        }

        // Judged on each pass, so that one that lost its approval and got it
        // back has changed too. The front's is written when it gives up.
        for pr in prs where pr.number != m.turn?.pr && !MergeTrainPolicy.isUnknown(pr)
            && m.passedOver[pr.number].map({ $0 != Self.standing(pr) }) ?? false {
            m.passedOver[pr.number] = nil
        }
        func next(after number: Int?) -> CIQueuePR? {
            MergeTrainPolicy.next(
                prs.filter {
                    $0.number != number && !hasFailed($0, m, now: now) && notOurs(repo, $0) == nil
                        && (number == nil || m.passedOver[$0.number] == nil)
                }, gated: out.gated, asked: asked, now: now, timing: timing)
        }
        if m.turn == nil, let first = next(after: nil) { giveTurn(repo, &m, to: first, now: now) }

        // At most one car steps aside a pass.
        for mayStepAside in [true, false] {
            guard var turn = m.turn, let pr = prs.first(where: { $0.number == turn.pr }) else { break }
            let behind = await io.behindBy(repo, pr.base, pr.head)
            // The base moved, so the others may be due an update too.
            if let behind, behind > turn.behind ?? behind { m.passedOver = [:] }
            turn.behind = behind ?? turn.behind
            var need = MergeTrainPolicy.need(
                pr, strict: true, gated: out.gated,
                turn: .init(
                    behind: behind, headSince: m.seen[pr.number]?.headSince ?? now, gatedWorkflows: m.gatedWorkflows, last: turn.state),
                now: now, timing: timing)
            need = await yielding(repo, &turn, pr: pr, need: need, gated: out.gated, notAwaited: notAwaited, now: now)
            need = withTrouble(need, repo, pr, m, now: now)
            turn.state = need.state
            turn.stuckSince = need.progress == .moving ? nil : turn.stuckSince ?? now
            m.turn = turn
            needs[pr.number] = need

            // A suite that still counts is lost with the turn.
            let paid = out.gated && pr.labelConfirmed && pr.run?.state == .success && behind == 0
            let patience = paid ? timing.paidPatience : timing.patience
            var givesUp = need.progress == .stopped
                || need.progress == .stuck && now.timeIntervalSince(turn.stuckSince ?? now) >= patience
            if !out.acts, let step = need.step, let planned = m.steps[key(step, pr)]?.plannedAt,
               now.timeIntervalSince(max(planned, turn.since)) >= Self.shadowPatience { givesUp = true }
            if givesUp, !out.acts { m.passedOver[pr.number] = Self.standing(pr) }
            // One the operator put in front of it goes first, unless its suite
            // would be wasted.
            if !MergeTrainPolicy.isPaidFor(pr, gated: out.gated),
               let first = next(after: pr.number).flatMap({ asked.firstIndex(of: $0.number) }),
               first < asked.firstIndex(of: pr.number) ?? .max { givesUp = true }
            if givesUp, mayStepAside, let other = next(after: pr.number) {
                record(repo, pr, .planned, .steppedAside, now, need.reasons.joined(separator: "; "))
                giveTurn(repo, &m, to: other, now: now)
                continue
            }
            await take(repo, &m, pr: pr, need: need, gated: out.gated, now: now)
            break
        }

        // Only the car with the turn is tested. A red one keeps its label, so
        // its agent can see what failed. So does one no session here wrote:
        // ``act(_:_:_:pr:why:now:)`` leaves it alone.
        guard out.gated, let front = m.turn?.pr else { return }
        for pr in prs where pr.number != front && pr.labelConfirmed
            && (pr.run?.state == .running || pr.run?.state == .pending) {
            await act(.removeLabel, repo, &m, pr: pr, why: "it doesn't have the turn", now: now)
        }
    }

    /// Everything about a car that ``MergeTrainPolicy/need(_:strict:gated:turn:last:now:timing:)``
    /// goes by.
    private static func standing(_ pr: CIQueuePR) -> String {
        [
            pr.head, pr.base, "\(pr.draft)", "\(pr.labelConfirmed)", pr.run?.state.rawValue ?? "",
            "\(pr.run?.createdAt?.timeIntervalSince1970 ?? 0)", pr.checksState, pr.mergeable ?? "", pr.mergeState ?? "",
            pr.reviewReasons.joined(separator: ","), "\(MergeTrainPolicy.isStaleApproval(pr))",
            "\(MergeTrainPolicy.gate(pr).pass)",
        ].joined(separator: "|")
    }

    private func giveTurn(_ repo: String, _ m: inout RepoMemory, to pr: CIQueuePR, now: Date) {
        m.turn = .init(pr: pr.number, since: now)
        record(repo, pr, .planned, .turn, now, nil)
    }

    /// Before it starts a suite, the train lets one end that isn't its own: on
    /// another person's Crow, on Ask me, or labeled by hand. The two would put each other
    /// behind, and one suite would be wasted.
    private func yielding(
        _ repo: String, _ turn: inout RepoMemory.Turn, pr: CIQueuePR, need: MergeTrainNeed, gated: Bool,
        notAwaited: Set<Int>, now: Date
    ) async -> MergeTrainNeed {
        guard gated, !pr.labelConfirmed, need.step == .update || need.step == .addLabel else {
            turn.yieldingSince = nil
            return need
        }
        if let since = turn.yieldingSince, now.timeIntervalSince(since) >= timing.yield { return need }
        for foreign in (await io.labeledOpen(repo) ?? []).filter({ !notAwaited.contains($0.number) }).prefix(3) {
            guard case .success(let other) = await io.readPR(repo, foreign.number), other.base == pr.base,
                  MergeTrainPolicy.isUnderWay(other, now: now, timing: timing) else { continue }
            turn.yieldingSince = turn.yieldingSince ?? now
            return MergeTrainNeed(
                .ready, reasons: ["#\(other.number), which isn't on this train, is running its full suite"])
        }
        turn.yieldingSince = nil
        return need
    }

    // MARK: Steps

    private func key(_ step: MergeTrainStep, _ pr: CIQueuePR) -> String {
        // The same head can be labeled more than once.
        let label = step == .removeLabel ? ":\(pr.labeledAt?.timeIntervalSince1970 ?? 0)" : ""
        return "\(step.rawValue):\(pr.number):\(pr.head)\(label)"
    }

    private func isStep(_ key: String, of pr: CIQueuePR) -> Bool { key.contains(":\(pr.number):\(pr.head)") }

    /// A step failed, or didn't help, too often on this head.
    private func hasFailed(_ pr: CIQueuePR, _ m: RepoMemory, now: Date) -> Bool {
        m.steps.contains { key, step in
            isStep(key, of: pr) && step.tries >= timing.attempts && step.error != nil
                && step.triedAt.map { now.timeIntervalSince($0) < Self.failedFor } ?? false
        }
    }

    /// `need`, with what went wrong for the car written into it.
    private func withTrouble(
        _ need: MergeTrainNeed, _ repo: String, _ pr: CIQueuePR, _ m: RepoMemory, now: Date
    ) -> MergeTrainNeed {
        if let reason = notOurs(repo, pr) { return Self.notOursNeed(reason) }
        var need = need
        if let error = failure(pr, m, now: now) {
            need.progress = .stopped
            need.reasons.append(error)
        } else if let step = need.step, let last = m.steps[key(step, pr)], last.passing == true, let error = last.error {
            need.progress = .stuck
            need.reasons.append("\(error). Crow tries again")
        }
        return need
    }

    /// What a step of the car failed with, once it has failed too often.
    private func failure(_ pr: CIQueuePR, _ m: RepoMemory, now: Date) -> String? {
        guard hasFailed(pr, m, now: now) else { return nil }
        return m.steps.filter { isStep($0.key, of: pr) && $0.value.tries >= timing.attempts }
            .sorted { $0.key < $1.key }.lazy.compactMap(\.value.error).first
    }

    /// Why the train takes no step for the car, when nobody's session wrote it.
    private func notOurs(_ repo: String, _ pr: CIQueuePR) -> String? {
        guard !pr.mergeAsked, authored[Self.authoredKey(repo, pr)] == false else { return nil }
        return "no commit on it carries the Crow-Session trailer of a session here, so Crow merges it only if you "
            + "press Merge PR"
    }

    private static func notOursNeed(_ reason: String) -> MergeTrainNeed {
        MergeTrainNeed(.queued, reasons: [reason], progress: .stopped)
    }

    /// The review rule a car must pass. Nobody watches the train merge, so an
    /// approval counts only on the car's head, whichever session it rides with:
    /// a Merge PR click on a review session too, since commits can land after it.
    ///
    /// That click also waives the Crow-Session trailer. In a repo that merges
    /// without a review nothing else would vouch for the commits then, so a
    /// clicked PR no session here wrote needs an approval even there. One whose
    /// commits can't be read waits.
    private func gateRules(_ repo: String, _ pr: CIQueuePR, session: UUID) async -> MergeGateRules {
        var rules = mergeGateRulesProvider(session, repo)
        rules.approval = .unattended
        guard pr.mergeAsked, pr.isOpen, rules.mergeWithoutReview,
              !MergeGate.reviewPasses(pr.gateFacts, rules: rules.requiringApproval) else { return rules }
        return await isCrowAuthored(repo, pr, session: session) == .success(true) ? rules : rules.requiringApproval
    }

    private static func authoredKey(_ repo: String, _ pr: CIQueuePR) -> String { "\(repo)#\(pr.number):\(pr.head)" }

    private func isCrowAuthored(
        _ repo: String, _ pr: CIQueuePR, session: UUID?
    ) async -> Result<Bool, CIQueueIOError> {
        let key = Self.authoredKey(repo, pr)
        if let known = authored[key] { return .success(known) }
        guard let session else { return .success(false) }
        let answer = await crowAuthoredProvider(pr, session)
        if case .success(let value) = answer {
            authored[key] = value
            if !value { CrowLog.automation("merge-train: \(repo)#\(pr.number): no Crow-Session trailer") }
        }
        return answer
    }

    /// Whether the operator still wants the train to take this step: they can
    /// change the PR's setting while a pass reads GitHub.
    private func isWanted(_ step: MergeTrainStep, _ pr: CIQueuePR) -> Bool {
        guard step != .removeLabel else { return true }
        guard let id = riders[pr.number]?.id, let session = appState.sessions.first(where: { $0.id == id }) else {
            return false
        }
        let setting = mergeSettingProvider(session)
        return setting == .ship || pr.mergeAsked && setting == nil
    }

    private func take(
        _ repo: String, _ m: inout RepoMemory, pr: CIQueuePR, need: MergeTrainNeed, gated: Bool, now: Date
    ) async {
        // One that had passed before the car got its turn counts too: in
        // charge, the train would have paid for it. A car that only keeps its
        // state while GitHub can't say isn't moving, and plans nothing.
        if gated, need.progress == .moving, need.state == .testing || need.step == .merge { countSuite(repo, &m, pr: pr, now: now) }
        guard let step = need.step, !hasFailed(pr, m, now: now) else { return }
        await act(step, repo, &m, pr: pr, why: need.reasons.joined(separator: "; "), now: now)
    }

    /// One suite the train counts on, once per head.
    private func countSuite(_ repo: String, _ m: inout RepoMemory, pr: CIQueuePR, now: Date) {
        m.labelIsOurs.insert(pr.number)
        guard m.logged.insert("suite:\(pr.number):\(pr.head)").inserted else { return }
        // A car that merged out of turn into the same base since the last
        // suite put this one behind. The train would not have merged it then.
        var ahead: [Int] = []
        if let turn = m.turn, turn.pr == pr.number, let tested = turn.testedAt {
            ahead = m.merges.filter { $0.value.at >= tested && $0.value.base == pr.base && $0.key != pr.number }.keys.sorted()
        }
        if m.turn?.pr == pr.number { m.turn?.testedAt = now }
        log.append(.init(
            at: now, repo: repo, pr: pr.number, side: .planned, kind: .suite, head: pr.head,
            detail: ahead.isEmpty ? nil : ahead.map { "#\($0)" }.joined(separator: ", ") + " merged out of turn",
            forced: ahead.isEmpty ? nil : true))
    }

    private func act(
        _ step: MergeTrainStep, _ repo: String, _ m: inout RepoMemory, pr: CIQueuePR, why: String, now: Date
    ) async {
        let key = key(step, pr)
        var memory = m.steps[key]
        if memory != nil {
            guard acts(in: repo) else { return }
            // GitHub's reads can lag the write, and what failed needs a while,
            // for whatever reason: the loop comes by every few seconds.
            if let memory, let tried = memory.triedAt {
                let spent = memory.error != nil && memory.tries >= timing.attempts
                let wait = memory.error == nil ? timing.settle : spent ? Self.failedFor : timing.retry
                if now.timeIntervalSince(tried) < wait { return }
            }
            // GitHub took it each time and it is still due, such as a suite
            // that skips again after each relabel.
            if var spent = memory, spent.error == nil, spent.tries >= timing.attempts {
                spent.error = "\(step.rawValue) didn't help, \(spent.tries) times"
                spent.triedAt = now
                m.steps[key] = spent
                return
            }
        }
        if step == .merge {
            // The gate again, on what GitHub says right now.
            guard case .success(var fresh) = await io.readPR(repo, pr.number) else { return }
            fresh.gate = pr.gate
            fresh.mergeAsked = pr.mergeAsked
            guard fresh.head == pr.head, MergeTrainPolicy.gate(fresh).pass else {
                if m.logged.insert("refused:\(pr.number):\(pr.head)").inserted {
                    record(repo, pr, .planned, .mergeRefused, now, fresh.head == pr.head
                        ? MergeTrainPolicy.gateReasons(fresh).joined(separator: "; ") : "its head moved")
                }
                return
            }
        }
        var error: CIQueueIOError?
        if acts(in: repo), !pr.mergeAsked {
            switch await isCrowAuthored(repo, pr, session: riders[pr.number]?.id) {
            case .success(true): break
            // The next pass says why, and passes the turn on.
            case .success(false): return
            case .failure(let failed): error = failed
            }
        }
        if memory == nil {
            record(repo, pr, .planned, .init(step), now, why.isEmpty ? nil : why)
            memory = .init(plannedAt: now)
            if step == .update, pr.labelConfirmed { m.labelIsOurs.insert(pr.number) }
            if step == .removeLabel { m.labelIsOurs.remove(pr.number) }
            // The car everything stopped at needs something new, such as an
            // update after a merge outside the train. So may the others.
            if m.turn?.pr == pr.number, m.passedOver[pr.number] != nil { m.passedOver = [:] }
        }
        defer { m.steps[key] = memory }
        // Both can have changed while this pass read GitHub.
        guard let actuator = actuator(for: repo), isWanted(step, pr) else { return }

        memory?.triedAt = now
        if error == nil { error = await write(step, repo, pr, with: actuator) }
        let passing = error.map { AutoMergeController.isPassingFailure($0.message) } ?? false
        if !passing { memory?.tries += 1 }
        memory?.passing = passing ? true : nil
        memory?.error = error.map { "\(step.rawValue) failed: \($0.message)" }
        if let error {
            CrowLog.automation("merge-train: \(repo)#\(pr.number): \(step.rawValue) failed: \(error.message)")
        } else if step == .merge, let session = riders[pr.number] {
            onMerged?(session.id, pr, pr.mergeAsked)
        }
    }

    private func write(
        _ step: MergeTrainStep, _ repo: String, _ pr: CIQueuePR, with actuator: Actuator
    ) async -> CIQueueIOError? {
        switch step {
        case .update:
            let error = await actuator.updateBranch(repo, pr.number)
            return error.flatMap { CIQueueController.isAlreadyUpToDate($0) ? nil : $0 }
        case .addLabel: return await actuator.addLabel(repo, pr.number)
        case .removeLabel: return await actuator.removeLabel(repo, pr.number)
        case .relabel:
            if let error = await actuator.removeLabel(repo, pr.number) { return error }
            return await actuator.addLabel(repo, pr.number)
        case .merge: return await actuator.merge(repo, pr.number, pr.head)
        }
    }

    // MARK: What happened

    private func observe(_ repo: String, _ m: inout RepoMemory, pr: CIQueuePR, now: Date) {
        guard var seen = m.seen[pr.number] else {
            // Back on the train. Its rows from before go on counting.
            if [.left, .closed].contains(log.rows.last(where: {
                $0.repo == repo && $0.pr == pr.number && $0.side == .happened
            })?.kind) { record(repo, pr, .happened, .returned, now, nil) }
            m.seen[pr.number] = .init(
                head: pr.head, headSince: now, labeledAt: pr.labeledAt, unlabeledAt: pr.unlabeledAt,
                title: pr.title, url: pr.url)
            observeSuite(repo, &m, pr: pr, now: now)
            return
        }
        if seen.head != pr.head {
            record(repo, pr, .happened, .newHead, now, nil)
            seen.head = pr.head
            seen.headSince = now
        }
        if let at = pr.labeledAt, at != seen.labeledAt {
            record(repo, pr, .happened, .labelAdded, at, pr.labeledBy.map { "by \($0)" })
            seen.labeledAt = at
        }
        if let at = pr.unlabeledAt, at != seen.unlabeledAt {
            record(repo, pr, .happened, .labelRemoved, at, pr.unlabeledBy.map { "by \($0)" })
            seen.unlabeledAt = at
            m.labelIsOurs.remove(pr.number)
        }
        seen.title = pr.title
        m.seen[pr.number] = seen
        observeSuite(repo, &m, pr: pr, now: now)
    }

    private func observeSuite(_ repo: String, _ m: inout RepoMemory, pr: CIQueuePR, now: Date) {
        guard var seen = m.seen[pr.number], let run = pr.run, let at = run.createdAt else { return }
        // It ran no suite. Its first jobs can look like one for a moment.
        if run.state == .skipped {
            guard at == seen.suiteAt else { return }
            record(repo, pr, .happened, .suiteSkipped, run.completedAt ?? now, nil)
            m.seen[pr.number]?.suiteAt = nil
            return
        }
        if at != seen.suiteAt {
            record(repo, pr, .happened, .suiteStarted, at, nil)
            seen.suiteAt = at
            seen.suiteEnded = false
        }
        if !seen.suiteEnded, run.state == .success || run.state == .failure {
            record(repo, pr, .happened, run.state == .success ? .suitePassed : .suiteFailed, run.completedAt ?? now,
                   run.failedChecks.isEmpty ? nil : run.failedChecks.joined(separator: ", "))
            seen.suiteEnded = true
        }
        m.seen[pr.number] = seen
    }

    /// A car is off the train: merged, closed, or no longer a Ship PR here.
    private func leave(_ repo: String, _ m: inout RepoMemory, number: Int, pr: CIQueuePR, now: Date) {
        // One this train never had, or has already seen off.
        guard m.seen[number] != nil else { return }
        observe(repo, &m, pr: pr, now: now)
        switch pr.state {
        case "MERGED":
            let at = pr.mergedAt ?? now
            record(repo, pr, .happened, .merged, at, nil)
            m.merges[number] = .init(at: at, base: pr.base)
        case "CLOSED": record(repo, pr, .happened, .closed, now, nil)
        default: record(repo, pr, .happened, .left, now, "no longer a Ship PR of a session here")
        }
        m.merges = m.merges.filter { now.timeIntervalSince($0.value.at) < 86_400 }
        m.seen[number] = nil
        m.passedOver = [:]
        m.labelIsOurs.remove(number)
        if m.turn?.pr == number { m.turn = nil }
        m.asked?.removeAll { $0.pr == number }
        authored = authored.filter { !$0.key.hasPrefix("\(repo)#\(number):") }
        let mark = ":\(number):"
        m.steps = m.steps.filter { !$0.key.contains(mark) }
        m.logged = m.logged.filter { !$0.contains(mark) }
    }

    private func record(
        _ repo: String, _ pr: CIQueuePR, _ side: MergeTrainLog.Row.Side, _ kind: MergeTrainLog.Row.Kind, _ at: Date,
        _ detail: String?
    ) {
        log.append(.init(at: at, repo: repo, pr: pr.number, side: side, kind: kind, head: pr.head, detail: detail))
        CrowLog.automation(
            "merge-train: \(repo)#\(pr.number) \(side == .planned ? (acts(in: repo) ? "will" : "would") : "happened"): "
            + kind.rawValue + (detail.map { " (\($0))" } ?? ""))
    }
}

extension MergeTrainLog.Row.Kind {
    init(_ step: MergeTrainStep) {
        switch step {
        case .update: self = .update
        case .addLabel: self = .addLabel
        case .relabel: self = .relabel
        case .removeLabel: self = .removeLabel
        case .merge: self = .merge
        }
    }
}

// MARK: - What the rest of crowd asks of it (crow#1983)

extension MergeTrain {
    /// Put a PR at the front of its repo's train: what **Merge PR** does where
    /// the train acts. It stays there until it merges, closes, or its setting
    /// leaves Ship, and the click stands in for `crow:merge` and the
    /// Crow-Session trailer, and never for the review (``gateRules(_:_:session:)``).
    /// It goes next, after a PR whose suite would be
    /// wasted if it waited. Returns that PR's number, if there is one.
    @discardableResult
    func putFirst(repo: String, number: Int, sessionID: UUID) -> Int? {
        let repo = repo.lowercased()
        let at = io.now()
        remember(repo) { m in
            m.asked = [.init(pr: number, session: sessionID, at: at)] + (m.asked ?? []).filter { $0.pr != number }
            m.steps = m.steps.filter { $0.value.error == nil || !$0.key.contains(":\(number):") }
        }
        CrowLog.automation("merge-train: \(repo)#\(number): Merge PR put it at the front")
        kick()
        guard let state = repos[repo], let front = state.cars.first(where: \.hasTurn), front.pr.number != number,
              MergeTrainPolicy.isPaidFor(front.pr, gated: state.gated) else { return nil }
        return front.pr.number
    }

    /// Forget the steps that failed for a PR, so the next pass tries them
    /// again. Returns whether there were any.
    func retry(repo: String, number: Int) -> Bool {
        let repo = repo.lowercased()
        let mark = ":\(number):"
        let failed = memory[repo]?.steps.contains { $0.value.error != nil && $0.key.contains(mark) } ?? false
        authored = authored.filter { !$0.key.hasPrefix("\(repo)#\(number):") }
        remember(repo) { m in m.steps = m.steps.filter { $0.value.error == nil || !$0.key.contains(mark) } }
        return failed
    }

    /// Take `ci:full` off a PR that isn't on the train because it is on Hold.
    func takeLabelOff(repo: String, number: Int) async -> CIQueueIOError? {
        guard let actuator = actuator(for: repo) else {
            return CIQueueIOError("the merge train doesn't act in \(repo)")
        }
        CrowLog.automation("merge-train: \(repo.lowercased())#\(number) will: remove_ci_full (it is on Hold)")
        return await actuator.removeLabel(repo.lowercased(), number)
    }

    /// Why the train has given up on a PR for now, if it has.
    enum Block: Equatable {
        /// Nobody's session here wrote it.
        case notOurs
        /// A step failed ``MergeTrainPolicy/Timing/attempts`` times.
        case failed(String)
    }

    func block(repo: String, number: Int) -> Block? {
        let repo = repo.lowercased()
        guard let car = repos[repo]?.cars.first(where: { $0.pr.number == number }), let m = memory[repo],
              // A retry that waits for the pass to end has cleared it.
              !inbox.contains(where: { $0.repo == repo }) else { return nil }
        if notOurs(repo, car.pr) != nil { return .notOurs }
        return failure(car.pr, m, now: io.now()).map { .failed($0) }
    }
}

extension MergeTrain.Actuator {
    /// `gh`, as the auto-merge watcher and Merge PR run it.
    static func live(shell: ShellRunner) -> Self {
        let backend = GitHubCodeBackend(shellRunner: shell)
        @Sendable func run(
            _ repo: String, _ number: Int, _ write: @Sendable (_ prURL: String) async throws -> Void
        ) async -> CIQueueIOError? {
            guard CIQueueControlsStore.isRepoSlug(repo) else {
                return CIQueueIOError("not an owner/name repo: \(repo.prefix(100))")
            }
            do {
                try await write("https://github.com/\(repo)/pull/\(number)")
                return nil
            } catch {
                return CIQueueIOError(String(AutoMergeController.failureText(error).prefix(300)))
            }
        }
        return .init(
            addLabel: { repo, number in await run(repo, number) { try await backend.addFullSuiteLabel(prURL: $0) } },
            removeLabel: { repo, number in
                await run(repo, number) {
                    try await backend.removeLabel(prURL: $0, name: CIGateConvention.fullSuiteLabel)
                }
            },
            updateBranch: { repo, number in await run(repo, number) { try await backend.updateBranch(prURL: $0) } },
            merge: { repo, number, head in
                await run(repo, number) { url in
                    // Squash, unless the repo allows only something else.
                    let allowed = (try? await backend.fetchMergeSnapshot(prURL: url))?.allowedMergeMethods ?? []
                    try await backend.merge(
                        prURL: url, method: PRMergeMethod.preferred(from: allowed) ?? .squash, matchHeadCommit: head)
                }
            })
    }
}
