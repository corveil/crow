import CrowCore
import Foundation

/// Follows each planned release from its tag to what is live (crow#2016): the
/// tag, whoever pushed it, the run it started, the recipe's deploy job, and
/// the recipe's checks for what is live. It writes what it saw to the release's
/// record, so a restarted `crowd` goes on from there.
///
/// It only looks. Its two ways out are ``ReleaseWatchReader``, which can only
/// send GitHub a `GET`, and ``ReleaseVersionURL``, for an address the operator
/// allowed.
///
/// It asks nothing while no release is under way: each has a time for its next
/// look (``Timing``), and one that ended has none.
public actor ReleaseWatcher {
    public struct IO: Sendable {
        /// `gh`: stdout, or a ``ReleaseError``.
        public var gh: @Sendable (_ args: [String]) async throws -> String
        /// The text at an allowed version URL.
        public var readURL: @Sendable (_ url: String) async -> Result<String, ReleaseError>

        public init(
            gh: @escaping @Sendable ([String]) async throws -> String,
            readURL: @escaping @Sendable (String) async -> Result<String, ReleaseError>
        ) {
            self.gh = gh
            self.readURL = readURL
        }

        public static func live() -> IO {
            IO(gh: ReleasePlanner.IO.live(workspaceFolders: { [] }).gh, readURL: { await ReleaseVersionURL.read($0) })
        }
    }

    /// How long until the next look, by how likely something is to change.
    public struct Timing: Equatable, Sendable {
        var minute: TimeInterval = 60
        /// A release being tagged or deployed.
        var busy: TimeInterval = 30
        var slow: TimeInterval = 5 * 60
        var idle: TimeInterval = 10 * 60
        var day: TimeInterval = 24 * 3600
        /// Looks in a row that must fail before Crow says it can't tell: one
        /// lost request says nothing.
        var misses = 3

        public init() {}

        /// When to look again; nil when there is nothing left to wait for.
        public func next(_ record: ReleaseRecord, after looked: Date) -> Date? {
            guard let watch = record.watch else { return looked.addingTimeInterval(minute) }
            guard !watch.ended else { return nil }
            let start = max(watch.since, watch.resumedAt ?? .distantPast)
            func every(_ interval: TimeInterval, upTo limit: TimeInterval, from: Date) -> Date? {
                looked.timeIntervalSince(from) < limit ? looked.addingTimeInterval(interval) : nil
            }
            switch watch.state {
            case .planned, .taggedElsewhere:
                let start = max(start, record.plannedAt)
                return every(minute, upTo: day, from: start) ?? every(idle, upTo: 30 * day, from: start)
            case .tagged, .running:
                return every(busy, upTo: 3 * 3600, from: start) ?? every(slow, upTo: 7 * day, from: start)
            case .cantTell:
                return every(minute, upTo: 2 * 3600, from: start) ?? every(idle, upTo: 7 * day, from: start)
            case .live, .published:
                // Live, with jobs after the deploy still going.
                return every(minute, upTo: day, from: start)
            case .failedBeforeDeploy, .deployFailed, .publishFailed, .liveWithFailedCheck, .publishedWithFailedCheck:
                // Someone may run it again.
                return every(slow, upTo: day, from: start)
            case .nothingToDeploy:
                return nil
            }
        }
    }

    private let store: ReleaseStore
    private let io: IO
    private let now: @Sendable () -> Date
    private let timing: Timing
    private let log: @Sendable (String) -> Void

    /// The next look at each release that is under way.
    private var due: [ReleaseID: Date] = [:]
    private var misses: [ReleaseID: Int] = [:]
    private var looking: [ReleaseID: Task<String?, Never>] = [:]
    private var running = false
    private var ticking = false
    private var timer: Task<Void, Never>?

    public init(
        store: ReleaseStore, io: IO, timing: Timing = Timing(),
        now: @escaping @Sendable () -> Date = ReleaseRPC.wholeSeconds,
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.store = store
        self.io = io
        self.timing = timing
        self.now = now
        self.log = log
    }

    // MARK: - Running

    /// Picks up every release that is under way, and keeps following them.
    public func start() {
        guard !running else { return }
        running = true
        load()
        schedule()
    }

    public func stop() {
        running = false
        timer?.cancel()
        timer = nil
    }

    /// Each release under way is due now: Crow wasn't looking until now.
    func load() {
        for record in store.transaction({ $0.records().records }) {
            guard let id = try? ReleaseID(repo: record.repo, version: record.version) else { continue }
            due[id] = timing.next(record, after: now()).map { _ in now() }
        }
    }

    var nextLook: Date? { due.values.min() }

    private func schedule() {
        timer?.cancel()
        timer = nil
        guard running, !ticking, let next = nextLook else { return }
        // A second at least, so nothing can make it spin.
        let wait = max(1, next.timeIntervalSince(now()))
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self?.fire()
        }
    }

    private func fire() {
        guard running, !ticking else { return }
        ticking = true
        // A task of its own: the timer's may be cancelled, a look under way isn't.
        Task {
            await tick()
            ticking = false
            schedule()
        }
    }

    /// Looks at every release that is due.
    func tick() async {
        let time = now()
        let ids = due.filter { $0.value <= time }.keys.sorted { $0.description < $1.description }
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { _ = await self.look(id) } }
        }
    }

    // MARK: - Being told

    /// A release was planned, or planned again.
    func planned(_ id: ReleaseID) {
        due[id] = now()
        schedule()
    }

    /// The repo's recipe changed, or an address in it was allowed: what
    /// couldn't be told before may be plain now.
    func recipeChanged(_ repo: String) {
        let records = store.transaction { $0.records().records.filter { $0.repo == repo } }
        for record in records {
            guard let id = try? ReleaseID(repo: record.repo, version: record.version) else { continue }
            if record.watch?.state == .cantTell { try? resume(id) }
            if due[id] != nil || record.watch?.state == .cantTell { due[id] = now() }
        }
        schedule()
    }

    /// `crow release watch`: look now, and go on following it, also when it had
    /// ended. Returns why the look failed, or nil.
    func watch(_ id: ReleaseID) async throws -> String? {
        try resume(id)
        let problem = await look(id)
        schedule()
        return problem
    }

    private func resume(_ id: ReleaseID) throws {
        try store.transaction { store in
            guard var record = try store.record(id), record.watch != nil else { return }
            record.watch?.ended = false
            record.watch?.resumedAt = now()
            try store.save(record)
        }
    }

    // MARK: - Looking

    /// One look, after any that is under way: the later answer must be the one
    /// that is kept. Returns why it failed, or nil.
    @discardableResult
    func look(_ id: ReleaseID) async -> String? {
        let before = looking[id]
        let task = Task { () -> String? in
            _ = await before?.value
            return await self.lookOnce(id)
        }
        looking[id] = task
        let problem = await task.value
        if looking[id] == task { looking[id] = nil }
        return problem
    }

    /// What a look starts from.
    private struct Start: Sendable {
        var record: ReleaseRecord
        var recipe: ReleaseRecipeHistory.Version?
        var plannedRecipe: ReleaseRecipe?
        var allowed: Set<String>
    }

    private func lookOnce(_ id: ReleaseID) async -> String? {
        let start: Start
        do {
            let found = try store.transaction { store -> Start? in
                guard let record = try store.record(id) else { return nil }
                let recipes = try store.recipe(id.repo)
                // A list that can't be read allows nothing.
                let allowed = try? store.allowedURLs(id.repo)
                return Start(
                    record: record, recipe: recipes?.current,
                    plannedRecipe: record.recipeVersion.flatMap { recipes?.version($0)?.recipe },
                    allowed: Set(allowed?.urls.map(\.url) ?? []))
            }
            guard let found else {
                due[id] = nil
                return "there is no release \(id)"
            }
            start = found
        } catch {
            // The store has said where the file is. Look again when someone
            // asks to, or after a restart.
            due[id] = nil
            log("[release] \(id) isn't followed: \(error.localizedDescription)")
            return error.localizedDescription
        }

        let facts: ReleaseFacts, note: String?
        do {
            (facts, note) = try await read(start, id: id)
        } catch {
            let problem = "GitHub couldn't be read: \(error.localizedDescription)"
            misses[id, default: 0] += 1
            if misses[id, default: 0] >= timing.misses {
                try? save(id, start) { Self.applyUnreachable(problem, to: &$0, now: now()) }
            } else {
                due[id] = timing.next(start.record, after: now())
            }
            return problem
        }
        misses[id] = nil
        do {
            try save(id, start) { record in
                Self.apply(facts, note: note, to: &record, start: start, now: now())
            }
            return nil
        } catch {
            due[id] = timing.next(start.record, after: now())
            log("[release] what was seen of \(id) couldn't be saved: \(error.localizedDescription)")
            return "what was seen couldn't be saved: \(error.localizedDescription)"
        }
    }

    /// Changes the record as it is now, if it still is the release that was
    /// looked at, and says when to look again.
    private func save(_ id: ReleaseID, _ start: Start, _ change: (inout ReleaseRecord) -> Void) throws {
        let record = try store.transaction { store -> ReleaseRecord? in
            guard var record = try store.record(id) else { return nil }
            // Planned at another commit meanwhile: what was read is about the
            // other one.
            guard record.commit == start.record.commit else { return record }
            let before = record
            change(&record)
            if record != before { try store.save(record) }
            if let state = record.watch?.state, state != before.watch?.state {
                log("[release] \(id): \(state.rawValue)")
            }
            return record
        }
        due[id] = record.flatMap { timing.next($0, after: now()) }
    }

    // MARK: - Reading

    /// What GitHub says, and what to add when the tag isn't where it was.
    private func read(_ start: Start, id: ReleaseID) async throws -> (ReleaseFacts, String?) {
        let record = start.record
        let reader = ReleaseWatchReader(gh: io.gh)
        var facts = ReleaseFacts()
        facts.tag = try await reader.tag(id.version, repo: id.repo)
        var note: String?
        if facts.tag != record.commit, record.run != nil, record.watch?.tag?.commit == record.commit {
            // The run goes on, whatever happened to its tag since.
            note = facts.tag.map { "the tag \(id.version) was moved to \($0.prefix(12)) after its run started" }
                ?? "the tag \(id.version) was deleted from GitHub after its run started"
            facts.tag = record.commit
        }
        guard facts.tag == record.commit, let recipe = start.recipe?.recipe else { return (facts, note) }

        for starts in recipe.tagStarts {
            facts.runs[starts.workflow] = try await reader.run(
                of: starts.workflow, tag: id.version, commit: record.commit, repo: id.repo)
        }
        if let main = ReleaseWatchJudge.mainWorkflow(recipe), let run = facts.runs[main] {
            if record.run?.id == run.id, let known = record.run?.longestRecent {
                facts.longestRecent = known
            } else if !run.isDone {
                facts.longestRecent = try? await reader.longestRecent(of: main, except: run.id, repo: id.repo)
            }
        }
        if recipe.publish != nil || recipe.live.contains(where: { $0.kind == .releaseFiles }) {
            facts.published = try await reader.published(id.version, repo: id.repo)
        }
        // Not before the version may have changed, and not once it was seen live.
        if record.live == nil, ReleaseWatchJudge.deployEnded(recipe, facts) || (recipe.publish != nil && facts.published != nil) {
            for case .versionURL(let url, _, _) in recipe.live {
                guard start.allowed.contains(url) else {
                    facts.readings[url] = .notAllowed
                    continue
                }
                facts.readings[url] = switch await io.readURL(url) {
                case .success(let text): .answered(text)
                case .failure(let error): .failed(error.description)
                }
            }
        }
        return (facts, note)
    }

    // MARK: - Recording

    private static func apply(
        _ facts: ReleaseFacts, note: String?, to record: inout ReleaseRecord, start: Start, now: Date
    ) {
        noteReads(&record, start: start, now: now)
        var tag = record.watch?.tag
        if facts.tag != tag?.commit { tag = facts.tag.map { ReleaseWatch.Tag(commit: $0, seenAt: now) } }
        let judge = ReleaseWatchJudge(
            record: record, recipe: start.recipe?.recipe, facts: facts, tagSeen: tag?.seenAt ?? now, now: now)
        let verdict = judge.verdict()
        move(&record, to: verdict.state, reason: verdict.reason, detail: verdict.detail, now: now)
        record.watch?.tag = tag
        record.watch?.redJobs = judge.redJobs
        record.watch?.recipeVersion = tag == nil ? nil : start.recipe?.version
        record.watch?.problem = note
        record.watch?.ended = verdict.ended
        if let run = judge.run { record.run = run }
        if record.live == nil, let evidence = verdict.evidence {
            record.live = ReleaseLive(at: now, evidence: evidence)
        }
    }

    /// GitHub didn't answer. What was already known stays known; only a release
    /// that is being tagged or deployed becomes "can't tell yet".
    private static func applyUnreachable(_ problem: String, to record: inout ReleaseRecord, now: Date) {
        switch record.watch?.state {
        case .tagged?, .running?:
            move(
                &record, to: .cantTell, reason: .githubUnreachable,
                detail: "GitHub can't be reached, so Crow can't tell how it goes on", now: now)
        case nil:
            move(&record, to: .planned, reason: nil, detail: "Waiting for the tag \(record.version) on GitHub", now: now)
        default:
            break
        }
        record.watch?.problem = problem
    }

    private static func move(
        _ record: inout ReleaseRecord, to state: ReleaseWatch.State, reason: ReleaseWatch.Reason?, detail: String, now: Date
    ) {
        if record.watch == nil {
            record.watch = ReleaseWatch(at: now, state: state, reason: reason, detail: detail)
        } else {
            record.watch?.move(to: state, reason: reason, detail: detail, at: now)
        }
    }

    /// A check the recipe gained since the plan is one the plan's approval of
    /// reads wouldn't have covered.
    private static func noteReads(_ record: inout ReleaseRecord, start: Start, now: Date) {
        if record.reads == nil {
            // Planned by a Crow that didn't keep the list.
            record.addReads(start.plannedRecipe?.reads ?? [], fromRecipe: true, planned: true, at: record.plannedAt)
        }
        let known = Set(record.reads?.map(\.check) ?? [])
        let new = (start.recipe?.recipe.reads ?? []).filter { !known.contains($0) }
        if !new.isEmpty { record.addReads(new, fromRecipe: true, planned: false, at: now) }
    }
}

extension ReleaseRecipe {
    /// Its checks of what is live or published, in words.
    var reads: [String] {
        (live + [publish].compactMap { $0 }).map { check in
            switch check {
            case .githubJob(let workflow, let job): "Read the job '\(job)' of \(workflow) on GitHub"
            case .versionURL(let url, _, _): "Read \(url)"
            case .releaseFiles(let files): "Read the GitHub release's files: \(files.joined(separator: ", "))"
            }
        }
    }
}
