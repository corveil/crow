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
            // The operator asked GitHub for something, and the answer is in the
            // run (crow#2019).
            if record.isRerunning(at: looked) || record.openCancel.map({ looked.timeIntervalSince($0.startedAt) < 3 * 3600 }) == true {
                return looked.addingTimeInterval(busy)
            }
            // It may be deploying, so this doesn't end by itself.
            if record.closed == nil, record.stage(at: looked) == .unread { return looked.addingTimeInterval(slow) }
            if ![.tagged, .running].contains(watch.state), record.isWatchedAfterRollback(at: looked) {
                return looked.addingTimeInterval(slow)
            }
            let start = max(watch.since, watch.resumedAt ?? .distantPast)
            func every(_ interval: TimeInterval, upTo limit: TimeInterval, from: Date) -> Date? {
                looked.timeIntervalSince(from) < limit ? looked.addingTimeInterval(interval) : nil
            }
            /// It may deploy, so it holds its lane, and this doesn't end by itself.
            var onHold: Date? {
                !record.isClosed && record.stage(at: looked) == .deploying ? looked.addingTimeInterval(idle) : nil
            }
            switch watch.state {
            case .planned, .taggedElsewhere:
                let start = max(start, record.plannedAt)
                return every(minute, upTo: day, from: start) ?? every(idle, upTo: 30 * day, from: start)
            case .tagged, .running:
                return every(busy, upTo: 3 * 3600, from: start) ?? every(slow, upTo: 7 * day, from: start) ?? onHold
            case .cantTell:
                return every(minute, upTo: 2 * 3600, from: start) ?? every(idle, upTo: 7 * day, from: start) ?? onHold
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

    /// When each release was last read from GitHub, for its card (crow#2017).
    /// In memory only: most looks change nothing, and nothing is written then.
    public nonisolated let looks = ReleaseLooks()

    private let store: ReleaseStore
    private let io: IO
    /// Whether what a release leaves open is handed to the next one (crow#2019).
    private let handsOn: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let timing: Timing
    private let log: @Sendable (String) -> Void

    /// The next look at each release that is under way.
    private var due: [ReleaseID: Date] = [:]
    private var misses: [ReleaseID: Int] = [:]
    /// Goes up when what a look starts from changes (the recipe, the allowed
    /// addresses, the release that replaced this one), so a look that began
    /// before that knows it read the old state.
    private var changes: [ReleaseID: Int] = [:]
    /// How long the workflow of a run under way usually takes, by run.
    private var longest: [Int: Int] = [:]
    private var looking: [ReleaseID: Task<String?, Never>] = [:]
    private var running = false
    private var ticking = false
    private var timer: Task<Void, Never>?

    public init(
        store: ReleaseStore, io: IO, timing: Timing = Timing(), handsOn: @escaping @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> Date = ReleaseRPC.wholeSeconds,
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.store = store
        self.io = io
        self.timing = timing
        self.handsOn = handsOn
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

    /// Each release that hadn't ended is due now. One whose time ran out while
    /// Crow wasn't looking gets its time again: it was never looked at.
    func load() {
        for record in store.transaction({ $0.records().records }) where record.watch?.ended != true {
            guard let id = try? ReleaseID(repo: record.repo, version: record.version) else { continue }
            renewIfLapsed(record, id)
            due[id] = now()
        }
    }

    private func renewIfLapsed(_ record: ReleaseRecord, _ id: ReleaseID) {
        if record.watch?.ended == false, timing.next(record, after: now()) == nil { try? resume(id) }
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
        // Long past due: this Mac was asleep, which is no different from off.
        for id in ids where time.timeIntervalSince(due[id] ?? time) > timing.idle {
            if let record = try? store.transaction({ try $0.record(id) }) { renewIfLapsed(record, id) }
        }
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { _ = await self.look(id) } }
        }
    }

    // MARK: - Being told

    /// A release was planned, or planned again.
    func planned(_ id: ReleaseID) {
        try? resume(id)
        due[id] = now()
        schedule()
    }

    /// The repo's recipe changed, or an address in it was allowed: what
    /// couldn't be told before may be plain now, and what a wrong recipe
    /// called live may not be, for a day. A release that a later one replaced
    /// is left alone: an address answers with what runs now.
    func recipeChanged(_ repo: String) {
        for id in lookAgain(repo) {
            changes[id, default: 0] += 1
            if due[id] != nil { due[id] = now() }
        }
        schedule()
    }

    /// Makes the repo's releases due that can't be told, or whose `live` is in
    /// doubt, unless a later one replaced them. Returns the others.
    private func lookAgain(_ repo: String) -> [ReleaseID] {
        var others: [ReleaseID] = []
        let (records, recipes) = store.transaction { store in
            (store.records().records.filter { $0.repo == repo }, try? store.recipe(repo))
        }
        for record in records {
            guard let id = try? ReleaseID(repo: record.repo, version: record.version) else { continue }
            let doubtful = record.live.map {
                now().timeIntervalSince($0.at) < timing.day && !Self.stands($0, recipes)
            } ?? false
            if record.watch?.state == .cantTell || doubtful, !Self.isReplaced(record, among: records) {
                changes[id, default: 0] += 1
                try? resume(id)
                due[id] = now()
            } else {
                others.append(id)
            }
        }
        return others
    }

    /// Whether what showed the version live still counts: the repo's recipe
    /// tells it in the same way as the one it was seen with.
    private static func stands(_ live: ReleaseLive, _ recipes: ReleaseRecipeHistory?) -> Bool {
        guard let version = live.recipeVersion else { return true }
        guard let then = recipes?.version(version)?.recipe, let now = recipes?.current?.recipe else { return false }
        return now.tellsLive(as: then)
    }

    /// Whether a release of the repo that was tagged later may have changed
    /// what runs. By its tag and not by its `live`, which can be in doubt at
    /// the same time.
    private static func isReplaced(_ record: ReleaseRecord, among records: [ReleaseRecord]) -> Bool {
        guard let tagged = record.watch?.tag?.seenAt else { return false }
        return records.contains { other in
            guard other.repo == record.repo, other.id != record.id, mayRun(other), let tag = other.watch?.tag else { return false }
            return (tag.seenAt, other.createdAt) > (tagged, record.createdAt)
        }
    }

    /// Whether a release may have changed what runs in production, or may be
    /// about to.
    private static func mayRun(_ record: ReleaseRecord) -> Bool {
        guard let watch = record.watch, watch.tag?.commit == record.commit else { return false }
        switch watch.state {
        case .planned, .taggedElsewhere, .tagged, .failedBeforeDeploy: return false
        default: return true
        }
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
        /// Without a `live` that no longer counts.
        var record: ReleaseRecord
        var liveStands: Bool
        var recipe: ReleaseRecipeHistory.Version?
        var plannedRecipe: ReleaseRecipe?
        var allowed: Set<String>
        /// When the look began.
        var at: Date
    }

    private func lookOnce(_ id: ReleaseID) async -> String? {
        let change = changes[id]
        let problem = await lookNow(id)
        if changes[id] != change {
            // It started from the old recipe, addresses or later release.
            try? resume(id)
            due[id] = now()
        }
        return problem
    }

    private func lookNow(_ id: ReleaseID) async -> String? {
        let start: Start
        do {
            let found = try store.transaction { store -> Start? in
                guard var record = try store.record(id) else { return nil }
                let recipes = try store.recipe(id.repo)
                // What was live before a later release replaced it was live:
                // nothing can be asked about it any more.
                let liveStands = record.live.map {
                    Self.stands($0, recipes) || Self.isReplaced(record, among: store.records().records)
                } ?? true
                if !liveStands { record.live = nil }
                // A list that can't be read allows nothing.
                let allowed = try? store.allowedURLs(id.repo)
                return Start(
                    record: record, liveStands: liveStands, recipe: recipes?.current,
                    plannedRecipe: record.recipeVersion.flatMap { recipes?.version($0)?.recipe },
                    allowed: Set(allowed?.urls.map(\.url) ?? []), at: now())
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
            // First, so a record that can't be written doesn't stay due.
            due[id] = timing.next(start.record, after: now())
            if misses[id, default: 0] >= timing.misses {
                looks.fail(id.description)
                try? save(id, start) { Self.applyUnreachable(problem, to: &$0, now: now()) }
            }
            return problem
        }
        misses[id] = nil
        looks.note(id.description, at: now())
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
        var cameToNothing = false
        let record = try store.transaction { store -> ReleaseRecord? in
            guard var record = try store.record(id) else { return nil }
            // Planned at another commit meanwhile: what was read is about the
            // other one.
            guard record.commit == start.record.commit else { return record }
            let before = record
            change(&record)
            if timing.next(record, after: now()) == nil { record.watch?.ended = true }
            if record != before { try store.save(record) }
            cameToNothing = Self.mayRun(before) && !Self.mayRun(record)
            if handsOn(), record.isTagged, record != before {
                do {
                    try ReleaseHandOn.run(id, in: store, now: now())
                } catch {
                    log("[release] what is open for the release after \(id) isn't handed on: \(error.localizedDescription)")
                }
            }
            if let state = record.watch?.state, state != before.watch?.state {
                log("[release] \(id): \(state.rawValue)")
            }
            return record
        }
        due[id] = record.flatMap { timing.next($0, after: now()) }
        // It never reached production, so the release before it still runs, and
        // what couldn't be asked about that one can be asked again.
        if cameToNothing { _ = lookAgain(id.repo) }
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
        for (workflow, run) in facts.runs {
            if let known = longest[run.id] ?? (record.run?.id == run.id ? record.run?.longestRecent : nil) {
                facts.longestRecent[workflow] = known
            } else if !run.isDone {
                facts.longestRecent[workflow] = try? await reader.longestRecent(of: workflow, except: run.id, repo: id.repo)
            }
            longest[run.id] = run.isDone ? nil : facts.longestRecent[workflow]
        }
        if recipe.publish != nil || recipe.live.contains(where: { $0.kind == .releaseFiles }) {
            facts.published = try await reader.published(id.version, repo: id.repo)
        }
        // Not before the version may have changed, and not once it was seen live.
        if record.live == nil || Self.deploysAnew(record, recipe, facts), ReleaseWatchJudge.mayHaveChanged(recipe, facts) {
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

    /// The run was started again after a roll-back, or went on during it: that
    /// it was live before says nothing about now.
    private static func deploysAnew(_ record: ReleaseRecord, _ recipe: ReleaseRecipe?, _ facts: ReleaseFacts) -> Bool {
        guard let live = record.live, let workflow = recipe.flatMap(ReleaseWatchJudge.mainWorkflow), let run = facts.runs[workflow],
              let back = record.actions.last(where: { $0.kind == ReleaseAction.rollback }) else { return false }
        return live.at <= back.finishedAt ?? back.startedAt
            && (back.duringDeploy == true || back.isBefore(run: run.id, attempt: run.attempt, startedAt: run.startedAt))
    }

    // MARK: - Recording

    private static func apply(
        _ facts: ReleaseFacts, note: String?, to record: inout ReleaseRecord, start: Start, now: Date
    ) {
        noteReads(&record, start: start, now: now)
        if !start.liveStands || Self.deploysAnew(record, start.recipe?.recipe, facts) { record.live = nil }
        var tag = record.watch?.tag
        if facts.tag != tag?.commit { tag = facts.tag.map { ReleaseWatch.Tag(commit: $0, seenAt: now) } }
        let judge = ReleaseWatchJudge(
            record: record, recipe: start.recipe?.recipe, facts: facts, tagSeen: tag?.seenAt ?? now, now: now)
        let verdict = judge.verdict()
        move(&record, to: verdict.state, reason: verdict.reason, detail: verdict.detail, now: now)
        record.watch?.tag = tag
        record.watch?.redJobs = judge.redJobs
        record.watch?.serving = verdict.evidence == nil ? judge.serving : nil
        record.watch?.recipeVersion = tag == nil ? nil : start.recipe?.version
        record.watch?.problem = note
        if var run = judge.run {
            // The same as before but for the time: nothing to write.
            if let before = record.run {
                let read = run.readAt
                run.readAt = before.readAt
                if run != before { run.readAt = read }
            }
            record.run = run
        }
        if record.live == nil, let evidence = verdict.evidence {
            record.live = ReleaseLive(at: now, evidence: evidence, recipeVersion: start.recipe?.version)
        }
        record.noteUnseen(readRun: judge.run != nil, began: start.at, at: now)
        // After the run: a new attempt ends what followed the roll-back.
        record.noteRollbackDuringDeploy(at: now)
        let goesOn = record.isWatchedAfterRollback(at: now)
        record.watch?.ended = verdict.ended && !goesOn
        record.settleCancel(publishes: start.recipe?.recipe.deploy == nil, at: now)
    }

    /// GitHub didn't answer. What was already known stays known; only a release
    /// that is being tagged or deployed becomes "can't tell yet", also one whose
    /// run was overdue: from here a day without GitHub counts.
    private static func applyUnreachable(_ problem: String, to record: inout ReleaseRecord, now: Date) {
        if let watch = record.watch {
            if [.tagged, .running].contains(watch.state) || watch.reason == .runOverdue {
                move(
                    &record, to: .cantTell, reason: .githubUnreachable,
                    detail: "GitHub can't be reached, so Crow can't tell how it goes on", now: now)
            }
        } else {
            move(&record, to: .planned, reason: nil, detail: "Waiting for the tag \(record.version) on GitHub", now: now)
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

/// When each release was last read from GitHub, by id, and whether the reads
/// fail now.
public final class ReleaseLooks: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [String: Date] = [:]
    private var failing: Set<String> = []

    func note(_ id: String, at time: Date) {
        lock.withLock {
            times[id] = time
            failing.remove(id)
        }
    }
    func fail(_ id: String) { lock.withLock { _ = failing.insert(id) } }
    func last(_ id: String) -> Date? { lock.withLock { times[id] } }
    func isFailing(_ id: String) -> Bool { lock.withLock { failing.contains(id) } }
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
