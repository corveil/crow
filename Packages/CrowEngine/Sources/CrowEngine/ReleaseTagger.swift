import CrowCore
import Foundation

/// Pushes the tag the operator approved on a release's card (crow#2018, ADR
/// 0046): after ten seconds in which they can cancel, one tag at one commit,
/// with a push that fails if the tag exists. It never moves, forces or deletes
/// a tag, and nothing else in `crowd` pushes one.
///
/// What it does is in the record before it starts, and how it ended after, so
/// a push is never repeated on a guess. When it isn't known whether the tag got
/// there, `origin` is asked until it answers. An approval that `crowd` didn't
/// get to use before it stopped is ended, and the operator is asked again.
public actor ReleaseTagger {
    /// What `git push --porcelain` answered.
    public struct Push: Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String

        public init(status: Int32, stdout: String, stderr: String) {
            self.status = status
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    public struct IO: Sendable {
        /// Whether the address `origin` pushes to is this repo on GitHub.
        public var isRepo: @Sendable (_ url: String, _ repo: String) -> Bool
        /// `git push` in a clone. Throws when git gave no answer in time: it
        /// may have pushed.
        public var push: @Sendable (_ clone: String, _ args: [String]) async throws -> Push
        public var sleep: @Sendable (_ seconds: TimeInterval) async -> Void

        public init(
            isRepo: @escaping @Sendable (String, String) -> Bool,
            push: @escaping @Sendable (String, [String]) async throws -> Push,
            sleep: @escaping @Sendable (TimeInterval) async -> Void
        ) {
            self.isRepo = isRepo
            self.push = push
            self.sleep = sleep
        }

        public static func live() -> IO {
            IO(
                isRepo: { url, repo in ReleasePlanner.IO.isGitHubRepo(StartWorkRemote.parse(url), repo) },
                push: { clone, args in
                    let started = ContinuousClock.now
                    let run = try await GitResult.run(["git", "-C", clone] + args, stdin: nil, timeout: pushLimit)
                    if !run.ok, ContinuousClock.now - started >= .seconds(pushLimit) {
                        throw ReleaseError("git push didn't answer within \(Int(pushLimit))s")
                    }
                    return Push(status: run.status, stdout: run.stdout, stderr: run.stderr)
                },
                sleep: { try? await Task.sleep(for: .seconds($0)) })
        }
    }

    /// How long `git push` may take.
    static let pushLimit: TimeInterval = 60
    /// A push that answered nothing may still arrive this long after it started.
    static let lostFor: TimeInterval = 90
    /// Later than this after the approval, this Mac slept: what the operator
    /// saw is too old to push on.
    static let tooLate: TimeInterval = ReleaseApprovals.countdown + 20
    /// How long the look at GitHub before the push may take. A fetch of a
    /// slow clone, or one that waits for another, needs more than ``tooLate``.
    static let lookFor: TimeInterval = 300
    static let retry: TimeInterval = 30

    private let store: ReleaseStore
    private let planner: ReleasePlanner
    private let watcher: ReleaseWatcher?
    private let io: IO
    private let isOn: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var stopped = false

    /// - Parameter isOn: whether the trial flag is on, read when it is needed.
    public init(
        store: ReleaseStore, planner: ReleasePlanner, watcher: ReleaseWatcher?, io: IO,
        isOn: @escaping @Sendable () -> Bool, now: @escaping @Sendable () -> Date = ReleaseRPC.wholeSeconds,
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.store = store
        self.planner = planner
        self.watcher = watcher
        self.io = io
        self.isOn = isOn
        self.now = now
        self.log = log
    }

    // MARK: - Running

    /// Goes on after a restart, also when the trial is off by now: whether an
    /// earlier push arrived still has to be known. It pushes nothing.
    public func start() {
        let records = store.transaction { $0.records().records }
        for record in records {
            guard let id = try? ReleaseID(repo: record.repo, version: record.version) else { continue }
            if let approval = record.countingTag {
                end(id, approval.id, "Crow stopped before it pushed the tag. Approve it again")
            }
            if let action = record.tagAction, action.outcome == nil {
                run { await $0.settle(id, action.id, mayArrive: true) }
            }
        }
    }

    /// Nothing is pushed after this. An approval that counts down stays, and
    /// ends at the next ``start()``.
    public func stop() {
        stopped = true
        for task in tasks.values { task.cancel() }
    }

    /// The countdown of an approval that was just written, and then the push.
    func begin(_ id: ReleaseID, _ approval: String) {
        run {
            await $0.io.sleep(ReleaseApprovals.countdown)
            await $0.push(id, approval)
        }
    }

    private func run(_ body: @escaping @Sendable (ReleaseTagger) async -> Void) {
        guard !stopped else { return }
        let key = UUID()
        tasks[key] = Task {
            await body(self)
            tasks[key] = nil
        }
    }

    /// For tests: until nothing counts down or waits for an answer.
    func idle() async {
        while let task = tasks.values.first { await task.value }
    }

    // MARK: - Pushing

    private func push(_ id: ReleaseID, _ approvalID: String) async {
        guard !stopped, let record = try? store.transaction({ try $0.record(id) }),
              let approval = record.countingTag, approval.id == approvalID
        else { return } // Cancelled, or ended by a change.
        guard isOn() else { return end(id, approvalID, "The trial was turned off") }
        let looked = now()
        guard (-5...Self.tooLate).contains(looked.timeIntervalSince(approval.at)) else {
            return end(id, approvalID, "The approval was too old by the time Crow could push, as after sleep. Approve it again")
        }

        let found: ReleasePlanner.Tagging
        do {
            found = try await planner.tagging(id, commit: record.commit)
            if found.tag == nil { try await checkAddress(found.clone, id.repo) }
        } catch {
            return end(id, approvalID, "GitHub couldn't be read before the push: \(error.localizedDescription)")
        }
        if let tag = found.tag {
            foundTagged(id, approvalID, at: tag)
            await watcher?.planned(id)
            return
        }
        guard found.onABranch else {
            return end(id, approvalID, "\(record.commit.prefix(12)) isn't on any branch of GitHub any more")
        }
        guard !stopped, let action = write(id, approvalID, looked: looked) else { return }

        // `--force-with-lease=<ref>:` with nothing after the colon says the ref
        // must not exist. Without a leading `+` git doesn't move a tag anyway.
        let ref = "refs/tags/\(id.version)"
        var refused: String?, said: String?
        do {
            let push = try await io.push(found.clone, [
                "push", "--porcelain", "--no-verify", "--no-follow-tags", "--recurse-submodules=no",
                "--force-with-lease=\(ref):", "origin", "\(record.commit):\(ref)",
            ])
            switch Self.flag(push.stdout, ref) {
            case "*" where push.status == 0:
                if finish(id, action, .pushed, "Pushed at \(record.commit.prefix(12))") {
                    await watcher?.planned(id)
                    return
                }
            case "=": refused = "The tag was there already"
            case "!" where Self.isRejection(push.stdout, ref): refused = Self.words(push)
            default:
                // Failing without a word about the tag is no refusal: when the
                // connection drops, GitHub may have taken it. So may it have
                // when git printed `*` and then failed.
                if push.status != 0 { said = Self.words(push) }
            }
        } catch {
            said = error.localizedDescription
        }
        if refused == nil { log("[release] the push of \(id) gave no clear answer: \(said ?? "git said nothing about the tag")") }
        await settle(id, action, mayArrive: refused == nil, refused: refused, said: said)
    }

    /// The last look at what was approved, and the entry, in one step: a
    /// cancel, a hold or a stop comes before it or finds the push under way.
    private func write(_ id: ReleaseID, _ approvalID: String, looked: Date) -> String? {
        do {
            return try store.transaction { store -> String? in
                guard var record = try store.record(id), let approval = record.countingTag, approval.id == approvalID
                else { return nil }
                let time = now()
                var why = ReleaseRPC.changed(approval, record, in: store, now: time)
                if why == nil, !isOn() { why = "The trial was turned off" }
                if why == nil, !(-5...Self.lookFor).contains(time.timeIntervalSince(looked)) {
                    why = "Looking at GitHub before the push took too long. Approve it again"
                }
                if let why {
                    record.endApprovals(why, by: nil, at: time) { $0.id == approvalID }
                    try store.save(record)
                    log("[release] \(id): not tagged. \(why)")
                    return nil
                }
                let action = ReleaseAction(
                    id: "a\(record.actions.count + 1)", kind: ReleaseAction.tag, approval: approvalID, startedAt: time)
                record.actions.append(action)
                try store.save(record)
                log("[release] \(id): pushing the tag at \(record.commit.prefix(12)), approved by \(approval.by) (\(approvalID))")
                return action.id
            }
        } catch {
            // Not written, so not pushed.
            log("[release] \(id) isn't tagged: its record can't be written: \(error.localizedDescription)")
            return nil
        }
    }

    private func checkAddress(_ clone: String, _ repo: String) async throws {
        let urls = try await planner.io.git(clone, ["remote", "get-url", "--push", "--all", "origin"])
            .split(separator: "\n").map(String.init)
        guard urls.count == 1, io.isRepo(urls[0], repo) else {
            throw ReleaseError("origin of \(clone) doesn't push to \(repo) alone")
        }
    }

    /// The line git printed for `ref`: its flag, the refs, and what it says.
    private static func line(_ porcelain: String, _ ref: String) -> [Substring]? {
        porcelain.split(separator: "\n").map { $0.split(separator: "\t") }
            .first { $0.count >= 2 && $0[1].hasSuffix(":\(ref)") }
    }

    /// Its first character: `*` new, `=` there already, `!` not pushed. Nil
    /// when it printed none.
    static func flag(_ porcelain: String, _ ref: String) -> Character? { line(porcelain, ref)?.first?.first }

    /// Whether git, or GitHub, said no to `ref`. `!` alone doesn't: with
    /// `[remote failure]` GitHub never said what it did.
    static func isRejection(_ porcelain: String, _ ref: String) -> Bool {
        guard let line = line(porcelain, ref), line[0] == "!", line.count >= 3 else { return false }
        return ["[rejected]", "[remote rejected]", "[no match]"].contains { line[2].hasPrefix($0) }
    }

    private static func words(_ push: Push) -> String {
        let line = push.stdout.split(separator: "\n").first { $0.hasPrefix("!") }
        let status = line?.split(separator: "\t").last.map { $0.trimmingCharacters(in: .whitespaces) }
        let said = StartWorkRepoCloner.safeError(push.stderr)
        return "git push said: " + [status, said.isEmpty ? nil : said].compactMap { $0 }.joined(separator: ". ")
    }

    // MARK: - How it ended

    /// Asks `origin` where the tag is, until it answers, and writes that down.
    /// - Parameters:
    ///   - mayArrive: the push gave no answer, so it may still get there.
    ///   - refused: why git or GitHub refused it. A tag that is there all the
    ///     same is someone else's.
    ///   - said: what git said when it gave no clear answer.
    private func settle(
        _ id: ReleaseID, _ actionID: String, mayArrive: Bool, refused: String? = nil, said: String? = nil
    ) async {
        while !stopped {
            guard let record = try? store.transaction({ try $0.record(id) }),
                  let action = record.actions.first(where: { $0.id == actionID }), action.outcome == nil
            else { return }
            let ended: Bool
            do {
                let tag = try await planner.tagOnOrigin(id)
                if tag == nil, mayArrive, (0..<Self.lostFor).contains(now().timeIntervalSince(action.startedAt)) {
                    await io.sleep(5)
                    continue
                }
                switch tag {
                case record.commit?:
                    ended = finish(
                        id, actionID, refused == nil ? .pushed : .outside,
                        refused ?? "The push gave no clear answer, and the tag is on GitHub at \(record.commit.prefix(12))")
                case let tag?:
                    ended = finish(id, actionID, .elsewhere, Self.elsewhere(record, tag))
                case nil:
                    ended = finish(id, actionID, .notPushed, refused ?? "The push didn't get to GitHub" + (said.map { ". \($0)" } ?? ""))
                }
            } catch {
                log("[release] whether \(id) was tagged isn't known yet: \(error.localizedDescription)")
                ended = false
            }
            if ended {
                await watcher?.planned(id)
                return
            }
            await io.sleep(Self.retry)
        }
    }

    /// False when it couldn't be written.
    private func finish(_ id: ReleaseID, _ actionID: String, _ outcome: ReleaseAction.TagOutcome, _ detail: String) -> Bool {
        do {
            try store.transaction { store in
                guard var record = try store.record(id), let index = record.actions.firstIndex(where: { $0.id == actionID })
                else { return }
                Self.finish(&record, index, outcome, detail, now: now())
                try store.save(record)
            }
            log("[release] \(id): the tag: \(outcome.rawValue). \(detail)")
            return true
        } catch {
            log("[release] how the tag of \(id) ended can't be written yet: \(error.localizedDescription)")
            return false
        }
    }

    private static func finish(
        _ record: inout ReleaseRecord, _ index: Int, _ outcome: ReleaseAction.TagOutcome, _ detail: String, now: Date
    ) {
        record.actions[index].finishedAt = now
        record.actions[index].outcome = outcome.rawValue
        record.actions[index].detail = detail
        let by = record.approvals.first { $0.id == record.actions[index].approval }?.by ?? "the operator"
        let commit = record.commit.prefix(12)
        let words = switch outcome {
        case .pushed: "\(record.id) is tagged at \(commit). Crow pushed the tag on \(by)'s approval. Go on with the release."
        case .outside: "\(record.id) is tagged at \(commit). It was tagged outside its card. Go on with the release."
        case .elsewhere: "\(record.id): \(detail). Stop, and look into it."
        case .notPushed: "\(record.id) isn't tagged. \(detail). The card asks the operator again. Don't push the tag yourself."
        }
        record.tell(words, at: now)
    }

    /// `origin` has the tag before Crow pushed anything. The approval is used
    /// up without a push.
    private func foundTagged(_ id: ReleaseID, _ approvalID: String, at tag: String) {
        do {
            try store.transaction { store in
                guard var record = try store.record(id), record.countingTag?.id == approvalID else { return }
                record.actions.append(ReleaseAction(
                    id: "a\(record.actions.count + 1)", kind: ReleaseAction.tag, approval: approvalID, startedAt: now()))
                let here = tag == record.commit
                Self.finish(
                    &record, record.actions.count - 1, here ? .outside : .elsewhere,
                    here ? "The tag was there before Crow pushed it" : Self.elsewhere(record, tag), now: now())
                try store.save(record)
                log("[release] \(id): not pushed: the tag is on GitHub at \(tag.prefix(12))")
            }
        } catch {
            log("[release] that \(id) is tagged already can't be written: \(error.localizedDescription)")
        }
    }

    private static func elsewhere(_ record: ReleaseRecord, _ tag: String) -> String {
        "The tag \(record.version) is on GitHub at \(tag.prefix(12)), and not at the approved commit \(record.commit.prefix(12))"
    }

    /// Ends an approval that wasn't used: nothing was pushed.
    private func end(_ id: ReleaseID, _ approvalID: String, _ why: String) {
        do {
            try store.transaction { store in
                guard var record = try store.record(id), record.countingTag?.id == approvalID else { return }
                record.endApprovals(why, by: nil, at: now()) { $0.id == approvalID }
                try store.save(record)
                log("[release] \(id): not tagged. \(why)")
            }
        } catch {
            log("[release] the approval \(approvalID) of \(id) can't be ended: \(error.localizedDescription)")
        }
    }
}
