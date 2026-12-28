import CrowCore
import CrowIPC
import Foundation

/// What the `release-*` RPCs behind `crow release` do (crow#2015, ADR 0046).
///
/// It records and reads. What the operator does on a release's card, and that
/// alone, is in `ReleaseRPCApprovals.swift` (crow#2018). ``ReleaseWatcher``
/// follows what was planned (crow#2016).
public struct ReleaseRPC: Sendable {
    /// The longest reason, question or note.
    static let maxText = 2_000
    static let maxTexts = 200

    let store: ReleaseStore
    let planner: ReleasePlanner
    /// Follows what is planned here, on the same store. Nil: nothing does.
    public let watcher: ReleaseWatcher?
    /// Pushes the tag the operator approved (crow#2018). Nil: nothing can.
    public let tagger: ReleaseTagger?
    /// Runs the failed jobs again, or cancels the run, once the operator
    /// approved it (crow#2019). Nil: nothing can.
    public let runner: ReleaseRunner?
    /// Whether the trial `release.approvals` is on, read at each use.
    let approving: @Sendable () -> Bool
    let now: @Sendable () -> Date
    private let inbox = InboxRows()

    /// Whole seconds: the files store no fractions, so what a write answers
    /// with is what a later read gives.
    public static let wholeSeconds: @Sendable () -> Date = {
        Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    }

    public init(
        store: ReleaseStore, planner: ReleasePlanner, watcher: ReleaseWatcher? = nil, tagger: ReleaseTagger? = nil,
        runner: ReleaseRunner? = nil,
        approving: @escaping @Sendable () -> Bool = { false }, now: @escaping @Sendable () -> Date = ReleaseRPC.wholeSeconds
    ) {
        self.store = store
        self.planner = planner
        self.watcher = watcher
        self.tagger = tagger
        self.runner = runner
        self.approving = approving
        self.now = now
    }

    // MARK: Planning

    /// `release-plan`: record a release, or list the changes of one again.
    public func plan(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let id = try release(params)
            let commit = try text(params, "commit")
            let since = try text(params, "since")
            let move = try flag(params, "move")
            let session = try uuid(params, "session")
            let caller = try uuid(params, "from_session")
            let page = try text(params, "page").map(PageRegistry.validatedURL)
            let reads = try texts(params, "reads")
            let noTag = try noTagHours(params)
            let on = approving()

            let (before, stoppedStart) = try store.transaction { store in
                (try store.record(id), on ? ReleaseHandOn.start(of: id, in: store) : nil)
            }
            if let before { try Self.requireUntouched(before) }
            // Without --commit an existing plan keeps its pin: listing its
            // changes again must not quietly ship newer ones. A start someone
            // chose stays too, or the changes before a newer tag would go.
            let chosen = before == nil ? stoppedStart : before.flatMap {
                $0.sinceChosen ? ReleasePlanner.Start(name: $0.since, commit: $0.sinceCommit) : nil
            }
            let scope = try await planner.scope(
                repo: id.repo, version: id.version, commit: commit ?? before?.commit, since: since,
                pattern: id.tagPattern, keeping: chosen)
            let sinceChosen = since != nil || chosen != nil

            let result = try store.transaction { store in
                let current = try store.recipe(id.repo)?.current
                let recipe = current?.version
                /// Everything the plan needs to read: what an approval of its
                /// reads will cover.
                func addReads(_ record: inout ReleaseRecord) {
                    record.addReads(current?.recipe.reads ?? [], fromRecipe: true, planned: true, at: now())
                    record.addReads(reads, fromRecipe: false, planned: true, at: now(), session: caller)
                }
                guard var record = try store.record(id) else {
                    var record = ReleaseRecord(
                        id: id, commit: scope.commit, createdAt: now(), since: scope.since,
                        sinceCommit: scope.sinceCommit, sinceChosen: sinceChosen, changes: scope.changes,
                        recipeVersion: recipe,
                        session: session ?? caller, page: page)
                    addReads(&record)
                    if let noTag { record.noTag = noTag.windows.isEmpty ? nil : noTag }
                    try store.save(record)
                    if on { try ReleaseHandOn.run(id, in: store, now: now()) }
                    return try reply(try Self.existing(id, in: store), in: store, [
                        "created": .bool(true), "warnings": .array(scope.warnings.map(JSONValue.string)),
                    ])
                }
                // Read again: something may have happened while git and GitHub
                // were asked.
                try Self.requireUntouched(record)
                guard record.commit == scope.commit || move else {
                    throw ReleaseError(
                        "\(id) is pinned to \(record.commit.prefix(12)), not \(scope.commit.prefix(12)). "
                            + "Pass --move to pin it to the other commit")
                }
                var warnings = scope.warnings
                if !sinceChosen, record.sinceCommit != scope.sinceCommit {
                    warnings.append(
                        "the changes now start at \(scope.since), the last tag, and not at \(record.since): "
                            + "pass --since \(record.since) to start there again")
                }
                record.commit = scope.commit
                record.since = scope.since
                record.sinceCommit = scope.sinceCommit
                record.sinceChosen = sinceChosen
                record.changes = scope.changes
                record.plannedAt = now()
                record.recipeVersion = recipe
                if let session { record.session = session }
                if let page { record.page = page }
                addReads(&record)
                if let noTag { record.noTag = noTag.windows.isEmpty ? nil : noTag }
                endStaleTag(&record, in: store)
                try store.save(record)
                if on { try ReleaseHandOn.run(id, in: store, now: now()) }
                return try reply(try Self.existing(id, in: store), in: store, [
                    "created": .bool(false), "warnings": .array(warnings.map(JSONValue.string)),
                ])
            }
            await watcher?.planned(id)
            return result
        }
    }

    /// A plan can change until its commit was tagged or Crow did something for
    /// it. After that the record says what was done to exactly this commit.
    private static func requireUntouched(_ record: ReleaseRecord) throws {
        if let stopped = record.stopped {
            throw ReleaseError(
                "\(record.id) was stopped by \(stopped.by) on its card. Only the operator can take that back, there. "
                    + "Or plan the next version")
        }
        let notPushed = ReleaseAction.TagOutcome.notPushed.rawValue
        guard record.actions.allSatisfy({ $0.kind == ReleaseAction.tag && $0.outcome == notPushed }), record.run == nil, record.live == nil, record.watch?.tag?.commit != record.commit
        else {
            throw ReleaseError("\(record.id) is past planning, so its commit and changes stay as they are: plan the next version")
        }
    }

    /// The hours in which it mustn't be tagged; nil when the plan doesn't say,
    /// and none for `none`, which ends them.
    private func noTagHours(_ params: [String: JSONValue]) throws -> ReleaseNoTagHours? {
        let windows = try texts(params, "no_tag")
        guard !windows.isEmpty else { return nil }
        if windows == ["none"] { return ReleaseNoTagHours(windows: [], timeZone: TimeZone.current.identifier) }
        for window in windows { _ = try ReleaseNoTagHours.Window(window) }
        return ReleaseNoTagHours(windows: windows, timeZone: TimeZone.current.identifier)
    }

    /// `release-changes`: what a release would ship, recording nothing.
    public func changes(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let scope = try await planner.scope(
                repo: try repo(params), commit: try text(params, "commit"), since: try text(params, "since"))
            return [
                "repo": .string(scope.repo), "commit": .string(scope.commit), "since": .string(scope.since),
                "since_commit": .string(scope.sinceCommit), "changes": try Self.json(scope.changes),
                "warnings": .array(scope.warnings.map(JSONValue.string)),
            ]
        }
    }

    // MARK: Watching

    /// `release-watch`: look at a release now, and go on following it.
    public func watch(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let id = try release(params)
            _ = try store.transaction { try Self.existing(id, in: $0) }
            guard let watcher else { throw ReleaseError("this crowd doesn't follow releases") }
            let problem = try await watcher.watch(id)
            return try store.transaction { store in
                try reply(try Self.existing(id, in: store), in: store, [
                    "warnings": .array([problem].compactMap { $0 }.map(JSONValue.string)),
                ])
            }
        }
    }

    /// `release-read-add`: note a read-only check a planned release turned out
    /// to need. Nothing runs it.
    public func addRead(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        let check = try refusing { try requiredText(params, "check") }
        return try edit(params) { record, _ in
            record.addReads([check], fromRecipe: false, planned: false, at: now(), session: try uuid(params, "from_session"))
        }
    }

    /// `release-urls`: the version URLs in the recipes, and which of them the
    /// operator allowed.
    public func urls(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try refusing {
            let repo = try text(params, "repo").map(ReleaseID.validatedRepo)
            return try store.transaction { Self.urlsJSON(repo, in: $0) }
        }
    }

    /// `release-version-url-allow`: the operator lets Crow read a version URL
    /// of a repo's recipe, or stops that. The daemon takes it from the web UI
    /// only.
    public func allowURL(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let repo = try repo(params)
            let url = try requiredText(params, "url")
            guard case .bool(let allowed)? = params["allowed"] else { throw ReleaseError("allowed must be true or false") }
            let result = try store.transaction { store in
                var list = try store.allowedURLs(repo)
                let had = list.urls.contains { $0.url == url }
                if allowed, !had {
                    guard try store.recipe(repo)?.current?.recipe.versionURLs.contains(url) == true else {
                        throw ReleaseError("the recipe of \(repo) has no version URL \(url)")
                    }
                    list.urls.append(.init(url: url, at: now()))
                    try store.save(list)
                } else if !allowed, had {
                    list.urls.removeAll { $0.url == url }
                    try store.save(list)
                }
                return Self.urlsJSON(nil, in: store)
            }
            if allowed { await watcher?.recipeChanged(repo) }
            return result
        }
    }

    private static func urlsJSON(_ only: String?, in store: ReleaseStore.Transaction) -> [String: JSONValue] {
        let recipes = store.recipes().recipes
        var unreadable: [JSONValue] = []
        var rows: [JSONValue] = []
        for repo in Set(recipes.map(\.repo) + store.reposWithAllowedURLs()).sorted() where only == nil || only == repo {
            var allowed: [ReleaseAllowedURLs.Entry] = []
            do {
                allowed = try store.allowedURLs(repo).urls
            } catch {
                unreadable.append(.object(["name": .string(repo), "reason": .string(error.localizedDescription)]))
            }
            let current = recipes.first { $0.repo == repo }?.current?.recipe.versionURLs ?? []
            for url in current + allowed.map(\.url).filter({ !current.contains($0) }) {
                let at = allowed.first { $0.url == url }?.at
                rows.append(.object([
                    "repo": .string(repo), "url": .string(url), "in_recipe": .bool(current.contains(url)),
                    "allowed": .bool(at != nil), "allowed_at": at.map(date) ?? .null,
                ]))
            }
        }
        return ["urls": .array(rows), "unreadable": .array(unreadable)]
    }

    // MARK: Holds, questions, order

    /// `release-hold`: say this release must not be tagged.
    public func hold(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        let reason = try refusing { try requiredText(params, "reason") }
        return try edit(params) { record, _ in
            record.holds.append(ReleaseHold(
                id: "h\(record.holds.count + 1)", change: try Self.change(params, of: record), reason: reason,
                at: now(), session: try uuid(params, "from_session")))
        }
    }

    /// `release-ask`: a question that blocks the release until it is answered.
    public func ask(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        let question = try refusing { try requiredText(params, "question") }
        return try edit(params) { record, _ in
            record.questions.append(ReleaseQuestion(
                id: "q\(record.questions.count + 1)", change: try Self.change(params, of: record), question: question,
                at: now(), session: try uuid(params, "from_session")))
        }
    }

    /// `release-clear`: end a hold, or answer a question. Both stay in the
    /// record.
    public func clear(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try edit(params) { record, _ in
            let id = try requiredText(params, "id")
            let note = try text(params, "note")
            let cleared = ReleaseCleared(at: now(), session: try uuid(params, "from_session"), note: note)
            if let index = record.holds.firstIndex(where: { $0.id == id }) {
                guard record.holds[index].cleared == nil else { throw ReleaseError("\(id) was already cleared") }
                record.holds[index].cleared = cleared
            } else if let index = record.questions.firstIndex(where: { $0.id == id }) {
                guard record.questions[index].cleared == nil else { throw ReleaseError("\(id) was already answered") }
                guard note != nil else { throw ReleaseError("\(id) is a question: pass its answer with --note") }
                record.questions[index].cleared = cleared
            } else {
                throw ReleaseError("\(record.id) has no hold or question \(id)")
            }
        }
    }

    /// `release-order`: this release waits until another one is live.
    public func order(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try edit(params) { record, store in
            let other = try ReleaseID(try requiredText(params, "after"))
            if try flag(params, "remove") {
                guard record.after.contains(other.description) else {
                    throw ReleaseError("\(record.id) doesn't wait for \(other)")
                }
                record.after.removeAll { $0 == other.description }
                return
            }
            guard try store.record(other) != nil else {
                throw ReleaseError("there is no release \(other): plan it first")
            }
            guard try !Self.waits(other.description, for: record.id, in: store) else {
                throw ReleaseError("\(other) already waits for \(record.id), so neither could ever be tagged")
            }
            if !record.after.contains(other.description) { record.after.append(other.description) }
        }
    }

    /// Whether `id` waits for `target`, directly or through others. A release
    /// waits for itself.
    private static func waits(_ id: String, for target: String, in store: ReleaseStore.Transaction) throws -> Bool {
        var seen: Set<String> = []
        var next = [id]
        while let id = next.popLast() {
            if id == target { return true }
            guard seen.insert(id).inserted else { continue }
            next += try store.record(try ReleaseID(id))?.after ?? []
        }
        return false
    }

    // MARK: Notes

    /// `release-note`: what the session found out, for the release's card
    /// (crow#2017): a risky change, a check, a baseline or a test. The same
    /// kind and name again replaces it. Nothing runs it.
    public func note(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try edit(params) { record, _ in
            let kind = try requiredText(params, "kind")
            let name = try requiredText(params, "name")
            let result = try text(params, "result")
            let words = try text(params, "note")
            let remove = try flag(params, "remove")
            func requireRoom(_ count: Int) throws {
                guard count < Self.maxTexts else { throw ReleaseError("\(record.id) has \(Self.maxTexts) of them already") }
            }
            func requireResult(_ allowed: [String]) throws -> String {
                guard let result, allowed.contains(result) else {
                    throw ReleaseError("the result of a \(kind) is \(allowed.joined(separator: " or "))")
                }
                return result
            }

            if kind == "test" {
                let index = record.tests.firstIndex { $0.title == name }
                if remove {
                    guard let index else { throw ReleaseError("\(record.id) has no test '\(name)'") }
                    record.tests.remove(at: index)
                    // What came with it from another release goes with it.
                    record.later?.removeAll { $0.test == name && $0.from != nil && $0.isOpen }
                    return
                }
                let result = try requireResult(["open", "passed", "failed", "skipped"])
                if let index, let moved = record.tests[index].movedTo {
                    throw ReleaseError("the test '\(name)' moved to \(moved): note it there")
                }
                if index == nil { try requireRoom(record.tests.count) }
                let number = record.tests.compactMap { Int($0.id.dropFirst()) }.max() ?? 0
                var test = index.map { record.tests[$0] } ?? ReleaseTest(id: "t\(number + 1)", title: name)
                let ran = ["passed", "failed"]
                let ranBefore = test.result.map(ran.contains) ?? false
                test.result = result == "open" ? nil : result
                test.at = result == "open" ? nil : now()
                test.note = words
                if let effects = try effects(params) { test.effects = effects }
                if let does = try text(params, "does") { test.does = does }
                // What it ran under, once it ran. The words it was approved by
                // are the ones it has now. A result put right is the same run:
                // to run it again, it is opened first.
                if result == "open" {
                    test.approval = nil
                    test.unapproved = nil
                } else if !ranBefore {
                    let approval = record.approval(test.onlyReads ? .reads : .tests, covering: test.words)
                    test.approval = approval?.id
                    if ran.contains(result) {
                        test.unapproved = approval == nil && approving() ? true : nil
                        record.use(approval, for: test.words)
                    }
                }
                if let index { record.tests[index] = test } else { record.tests.append(test) }
                if ["open", "failed"].contains(result) { record.reopenIfCrowClosedIt() }
                return
            }

            if kind == "later" {
                try noteLater(name, result, words, remove: remove, params, &record)
                return
            }

            if kind == "object" {
                try noteObject(name, result: remove ? nil : try requireResult(["left", "cleaned"]), words, params, &record)
                return
            }

            if kind == "finding" {
                var findings = record.findings ?? []
                let index = findings.firstIndex { $0.title == name }
                if remove {
                    guard let index else { throw ReleaseError("\(record.id) has no finding '\(name)'") }
                    findings.remove(at: index)
                    record.findings = findings
                    return
                }
                let filed = try requireResult(["open", "filed"]) == "filed"
                if index == nil { try requireRoom(findings.count) }
                let number = findings.compactMap { Int($0.id.dropFirst()) }.max() ?? 0
                let session = try uuid(params, "from_session")
                var finding = index.map { findings[$0] }
                    ?? ReleaseFinding(id: "f\(number + 1)", title: name, note: words, at: now(), session: session)
                // Its words are what the operator approved, so noting that it
                // was filed leaves them.
                if !filed { finding.note = words }
                if !filed {
                    finding.filedAt = nil
                    finding.approval = nil
                    finding.unapproved = nil
                } else if finding.filedAt == nil {
                    let approval = record.approval(.filing, covering: finding.words)
                    finding.filedAt = now()
                    finding.approval = approval?.id
                    finding.unapproved = approval == nil && approving() ? true : nil
                    record.use(approval, for: finding.words)
                }
                if let index { findings[index] = finding } else { findings.append(finding) }
                record.findings = findings
                return
            }

            guard let kind = ReleaseNote.Kind(rawValue: kind) else {
                throw ReleaseError(
                    "'\(kind)' isn't a kind of note: use "
                        + "\(ReleaseNote.Kind.allCases.map(\.rawValue).joined(separator: ", ")), test, later, finding or object")
            }
            var notes = record.notes ?? []
            // A risk on a change the plan no longer has can still be removed.
            let known = notes.contains { $0.kind == kind && $0.name == name }
            let key = kind == .risk && !(remove && known) ? try Self.change(["change": .string(name)], of: record) ?? name : name
            let index = notes.firstIndex { $0.kind == kind && $0.name == key }
            if remove {
                guard let index else { throw ReleaseError("\(record.id) has no \(kind.rawValue) '\(name)'") }
                notes.remove(at: index)
            } else {
                if kind == .risk {
                    guard words != nil else { throw ReleaseError("say why it is risky with --note") }
                    guard result == nil else { throw ReleaseError("a risk has no result") }
                }
                let note = ReleaseNote(
                    kind: kind, name: key, result: kind == .risk ? nil : try requireResult(kind.results), note: words,
                    at: now(), session: try uuid(params, "from_session"), commit: record.commit)
                if let index {
                    notes[index] = note
                } else {
                    try requireRoom(notes.count)
                    notes.append(note)
                }
            }
            record.notes = notes
        }
    }

    /// What a test does, `[]` when it only reads; nil when it isn't said.
    private func effects(_ params: [String: JSONValue]) throws -> [ReleaseTest.Effect]? {
        let names = try texts(params, "effects")
        guard !names.isEmpty else { return nil }
        if names == ["none"] { return [] }
        return try names.map { name in
            guard let effect = ReleaseTest.Effect(rawValue: name) else {
                throw ReleaseError(
                    "'\(name)' isn't an effect: use \(ReleaseTest.Effect.allCases.map(\.rawValue).joined(separator: ", ")), "
                        + "or none alone for a test that only reads")
            }
            return effect
        }
    }

    func edit(
        _ params: [String: JSONValue], handsOn: Bool = false,
        _ change: (inout ReleaseRecord, ReleaseStore.Transaction) throws -> Void
    ) throws -> [String: JSONValue] {
        try refusing {
            let id = try release(params)
            return try store.transaction { store in
                var record = try Self.existing(id, in: store)
                try change(&record, store)
                endStaleTag(&record, in: store)
                try store.save(record)
                guard handsOn else { return try reply(record, in: store) }
                try ReleaseHandOn.run(id, in: store, now: now())
                return try reply(try Self.existing(id, in: store), in: store)
            }
        }
    }

    // MARK: Reading

    /// `release-get`: one release, whole.
    public func get(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try refusing {
            let id = try release(params)
            return try store.transaction { try reply(try Self.existing(id, in: $0), in: $0) }
        }
    }

    /// `release-list`: a line per release, newest first, and the files that
    /// can't be read.
    public func list(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try refusing {
            let repo = try text(params, "repo").map(ReleaseID.validatedRepo)
            let on = approving()
            return try store.transaction { store in
                let (records, badRecords) = store.records()
                let recipes = store.recipes().recipes
                let lane = on ? ReleaseLane(store, read: (records, badRecords), now: now()) : nil
                let unreadable = (badRecords + store.recipes().unreadable).filter {
                    repo == nil || $0.name.split(separator: "@").first.map(String.init) == repo
                }
                return [
                    "releases": .array(try records.filter { repo == nil || $0.repo == repo }.map { record in
                        let card = card(
                            record, in: store, among: records, recipe: recipes.first { $0.repo == record.repo }, lane: lane,
                            approving: on)
                        return .object([
                            "id": .string(record.id), "repo": .string(record.repo), "version": .string(record.version),
                            "commit": .string(record.commit), "since": .string(record.since),
                            "created_at": Self.date(record.createdAt), "planned_at": Self.date(record.plannedAt),
                            "change_count": .int(record.changes.count),
                            "blockers": .array(try Self.blockers(record, in: store)),
                            "recipe_version": record.recipeVersion.map(JSONValue.int) ?? .null,
                            "live_at": record.live.map { Self.date($0.at) } ?? .null,
                            "state": Self.string(record.watch?.state.rawValue),
                            "state_since": record.watch.map { Self.date($0.since) } ?? .null,
                            "watching": .bool(watching(record)),
                            "headline": .string(card.headline), "waits_on_you": card.waitsJSON,
                            "session": Self.string(record.session), "page": Self.string(record.page),
                        ])
                    }),
                    "unreadable": .array(unreadable.map {
                        .object(["what": .string($0.what.rawValue), "name": .string($0.name), "reason": .string($0.reason)])
                    }),
                ]
            }
        }
    }

    /// The rows of ``sessionsJSON()``, kept while nothing was written: a page
    /// asks for them every few seconds, and each record is a file.
    private final class InboxRows: @unchecked Sendable {
        static let lifetime: TimeInterval = 30
        private let lock = NSLock()
        private var kept: (rows: JSONValue, writes: Int, approving: Bool, at: Date)?

        func rows(writes: Int, approving: Bool, now: Date, _ make: () -> JSONValue) -> JSONValue {
            lock.withLock {
                if let kept, kept.writes == writes, kept.approving == approving,
                   abs(now.timeIntervalSince(kept.at)) < Self.lifetime { return kept.rows }
                let rows = make()
                kept = (rows, writes, approving, now)
                return rows
            }
        }
    }

    /// `list-sessions`' `releases` (crow#2017): a line for each release a
    /// session works on, for that session's card and the Inbox, and one for
    /// each record that can't be read. A release that others wait for is there
    /// without a session too: only its card can free them (crow#2019). So is
    /// one with a later check that needs the operator (crow#2021): days after
    /// the deploy, the session is often gone.
    public func sessionsJSON() -> JSONValue {
        let on = approving()
        return inbox.rows(writes: store.writeCount, approving: on, now: now()) {
            store.transaction { store in
                let (records, unreadable) = store.records()
                let recipes = store.recipes().recipes
                let lane = on ? ReleaseLane(store, read: (records, unreadable), now: now()) : nil
                let rows = records.compactMap { record -> JSONValue? in
                    let card = card(
                        record, in: store, among: records, recipe: recipes.first { $0.repo == record.repo }, lane: lane,
                        approving: on)
                    guard record.session != nil || card.laterWaits || lane?.isHeld(by: record.id) == true else { return nil }
                    return .object([
                        "id": .string(record.id), "repo": .string(record.repo), "version": .string(record.version),
                        "session_id": Self.string(record.session), "headline": .string(card.headline),
                        "waits_on_you": card.waitsJSON,
                        "finished": .bool(card.finished), "created_at": Self.date(record.createdAt),
                        "holds_lane": .bool(lane?.isHeld(by: record.id) == true),
                        "later_waits": .bool(card.laterWaits),
                    ])
                }
                return .array(rows + unreadable.map {
                    .object(["id": .string($0.name), "unreadable": .string($0.reason)])
                })
            }
        }
    }

    /// The releases that wait on the operator, from the rows of
    /// ``sessionsJSON()``, newest first. `SessionNeeds` says whose need each is.
    public static func waits(in rows: JSONValue) -> [ReleaseWait] {
        (rows.arrayValue ?? []).compactMap(\.objectValue).compactMap { row in
            guard let wait = row["waits_on_you"]?.objectValue, let text = wait["text"]?.stringValue else { return nil }
            let name = [row["repo"], row["version"]].compactMap { $0?.stringValue }.joined(separator: " ")
            let since = wait["since"]?.stringValue
            return ReleaseWait(
                session: row["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                need: SessionNeed(
                    .release, message: "\(name): \(text)",
                    since: since.flatMap { SharedISO8601.plain.date(from: $0) },
                    ids: ["\(name) \(since ?? ""): \(text)"]),
                holdsLane: row["holds_lane"]?.boolValue == true || row["later_waits"]?.boolValue == true)
        }
    }

    // MARK: Recipes

    /// `release-recipe-set`: save a recipe as a draft.
    public func setRecipe(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try refusing {
            let repo = try repo(params)
            guard let json = params["recipe"] else { throw ReleaseError("recipe is required") }
            let recipe = try ReleaseRecipe(json: json)
            let session = try uuid(params, "from_session")
            let result = try store.transaction { store in
                var history = try store.recipe(repo) ?? ReleaseRecipeHistory(repo: repo)
                let saved = history.save(recipe, at: now(), session: session)
                if saved { try store.save(history) }
                guard let current = history.current else { throw ReleaseError("\(repo) has no recipe") }
                var result = Self.recipeJSON(current, of: history, in: store)
                result["saved"] = .bool(saved)
                return result
            }
            if result["saved"] == .bool(true), let watcher { Task { await watcher.recipeChanged(repo) } }
            return result
        }
    }

    /// `release-recipe-get`: a repo's recipe, or an earlier version of it.
    public func recipe(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try refusing {
            let repo = try repo(params)
            let wanted = params["recipe_version"].flatMap { $0 == .null ? nil : $0 }
            if let wanted, wanted.intValue == nil { throw ReleaseError("recipe_version must be a number") }
            return try store.transaction { store in
                guard let history = try store.recipe(repo), let current = history.current else {
                    throw ReleaseError("\(repo) has no recipe: write one with `crow release recipe set`")
                }
                guard let number = wanted?.intValue else { return Self.recipeJSON(current, of: history, in: store) }
                guard let version = history.version(number) else {
                    throw ReleaseError("the recipe of \(repo) has no version \(number): the newest is \(current.version)")
                }
                return Self.recipeJSON(version, of: history, in: store)
            }
        }
    }

    private static func recipeJSON(
        _ version: ReleaseRecipeHistory.Version, of history: ReleaseRecipeHistory, in store: ReleaseStore.Transaction
    ) -> [String: JSONValue] {
        var warnings: [JSONValue] = []
        if version.recipe.deploy != nil, version.recipe.live.isEmpty {
            warnings.append(.string(
                "live is empty, so Crow can't tell by itself what is live: the session's agent has to look"))
        }
        let allowed = Set((try? store.allowedURLs(history.repo))?.urls.map(\.url) ?? [])
        warnings += version.recipe.versionURLs.filter { !allowed.contains($0) }.map {
            .string("Crow doesn't read \($0) until the operator allows it in the web UI: Settings → Integrations → Releases")
        }
        var shared: [String] = []
        if let lane = version.recipe.lane {
            let (recipes, unreadable) = store.recipes()
            shared = recipes.filter { $0.repo != history.repo && $0.current?.recipe.lane == lane }.map(\.repo)
            warnings += unreadable.map {
                .string("the recipe of \($0.name) can't be read, so whether it shares this lane isn't known: \($0.reason)")
            }
        }
        return [
            "repo": .string(history.repo),
            "version": .int(version.version),
            "current_version": .int(history.current?.version ?? version.version),
            "status": .string(status(version)),
            "approved": version.approved.map { .object(["by": .string($0.by), "at": date($0.at)]) } ?? .null,
            "saved_at": date(version.savedAt),
            "session": Self.string(version.session),
            "recipe": version.recipe.json,
            "lane_shared_with": .array(shared.map(JSONValue.string)),
            "warnings": .array(warnings),
        ]
    }

    private static func status(_ version: ReleaseRecipeHistory.Version) -> String {
        version.isDraft ? "draft" : "approved"
    }

    // MARK: JSON

    /// `{release: …}`: the record as it is kept, every field present, with
    /// what is worked out from it: `id`, `blockers` and `recipe`.
    func reply(
        _ record: ReleaseRecord, in store: ReleaseStore.Transaction, _ more: [String: JSONValue] = [:]
    ) throws -> [String: JSONValue] {
        guard case .object(var release) = try Self.json(record) else { throw ReleaseError("\(record.id) can't be shown") }
        for key in ["recipe_version", "run", "live", "watch", "session", "page"] where release[key] == nil { release[key] = .null }
        for key in ["schema", "messages"] { release[key] = nil }
        for key in ["stopped", "rollback", "closed", "replaced", "no_tag"] where release[key] == nil { release[key] = .null }
        for key in ["reads", "notes", "later", "findings", "choices", "objects"] where release[key] == nil { release[key] = .array([]) }
        release["watching"] = .bool(watching(record))
        release["id"] = .string(record.id)
        release["blockers"] = .array(try Self.blockers(record, in: store))
        release["recipe"] = .null
        if let number = record.recipeVersion, let history = try? store.recipe(record.repo),
           let used = history.version(number) {
            release["recipe"] = .object([
                "version": .int(number), "status": .string(Self.status(used)),
                "current_version": .int(history.current?.version ?? number),
            ])
        }
        let on = approving()
        if on { Self.nameApprovals(of: record, in: &release) }
        release["card"] = card(
            record, in: store, among: store.records().records, recipe: try? store.recipe(record.repo), approving: on
        ).json(look: look(record))
        return more.merging(["release": .object(release)]) { first, _ in first }
    }

    /// Whether Crow will look at it again by itself.
    private func watching(_ record: ReleaseRecord) -> Bool {
        watcher != nil && ReleaseWatcher.Timing().next(record, after: now()) != nil
    }

    /// How old what Crow knows of GitHub is. `late`: Crow follows the release,
    /// and hasn't read it for three times as long as it should take. `failing`:
    /// the last reads failed, and `problem` says why.
    private func look(_ record: ReleaseRecord) -> JSONValue {
        let last = watcher?.looks.last(record.id)
        var late = false
        if watching(record), let last, let next = ReleaseWatcher.Timing().next(record, after: last) {
            late = now().timeIntervalSince(last) > 3 * next.timeIntervalSince(last)
        }
        return .object([
            "at": last.map(Self.date) ?? .null, "late": .bool(late),
            "failing": .bool(watcher?.looks.isFailing(record.id) ?? false), "problem": Self.string(record.watch?.problem),
        ])
    }

    private func card(
        _ record: ReleaseRecord, in store: ReleaseStore.Transaction, among records: [ReleaseRecord],
        recipe: ReleaseRecipeHistory?, lane: ReleaseLane? = nil, approving: Bool
    ) -> ReleaseCard {
        ReleaseCard(
            record, recipe: recipe?.current?.recipe, waitsFor: Self.waitsFor(record, in: store).map(\.id),
            freedAt: record.after.compactMap { id in try? store.record(ReleaseID(id))?.live?.at }.max(),
            others: records.filter { $0.repo == record.repo && $0.id != record.id },
            approvals: approving ? Self.approvals(record, in: store, among: records, recipe: recipe, lane: lane, now: now()) : nil,
            now: now())
    }

    /// The releases it waits for that aren't live, and why each still counts.
    static func waitsFor(
        _ record: ReleaseRecord, in store: ReleaseStore.Transaction
    ) -> [(id: String, why: String)] {
        record.after.compactMap { id in
            do {
                guard let other = try store.record(try ReleaseID(id)) else { return (id, "there is no release \(id) any more") }
                if other.lastRollback == .done { return (id, "\(id) was rolled back") }
                if other.isHalfRolledBack { return (id, "the roll-back of \(id) \(other.lastRollback == .failed ? "failed" : "wasn't reported"), so whether it is live isn't known") }
                return other.live == nil ? (id, "\(id) isn't live yet") : nil
            } catch {
                // Not known to be live, so it still blocks.
                return (id, error.localizedDescription)
            }
        }
    }

    /// What stands between the plan and its tag: a stop, open holds, open
    /// questions, and releases it waits for that aren't live.
    private static func blockers(_ record: ReleaseRecord, in store: ReleaseStore.Transaction) throws -> [JSONValue] {
        func row(_ kind: String, _ id: String, _ change: String?, _ text: String) -> JSONValue {
            .object(["kind": .string(kind), "id": .string(id), "change": string(change), "text": .string(text)])
        }
        return (record.stopped.map { [row("stopped", record.id, nil, "Stopped by \($0.by) on its card")] } ?? [])
            + record.openHolds.map { row("hold", $0.id, $0.change, $0.reason) }
            + record.openQuestions.map { row("question", $0.id, $0.change, $0.question) }
            + waitsFor(record, in: store).map { row("after", $0.id, nil, $0.why) }
    }

    private static func json(_ value: some Encodable) throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value))
    }

    private static func date(_ date: Date) -> JSONValue { .string(SharedISO8601.plain.string(from: date)) }
    private static func string(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }

    // MARK: Params

    static func existing(_ id: ReleaseID, in store: ReleaseStore.Transaction) throws -> ReleaseRecord {
        guard let record = try store.record(id) else {
            throw ReleaseError("there is no release \(id): `crow release list` shows them")
        }
        return record
    }

    /// The change a hold or question names, as the record spells it.
    private static func change(_ params: [String: JSONValue], of record: ReleaseRecord) throws -> String? {
        guard let raw = params["change"], raw != .null else { return nil }
        let name = raw.stringValue ?? raw.intValue.map(String.init) ?? ""
        guard let change = record.change(named: name) else {
            throw ReleaseError("\(record.id) has no change '\(name)': name a pull request (#123) or a commit in its list")
        }
        return change.id
    }

    func release(_ params: [String: JSONValue]) throws -> ReleaseID {
        try ReleaseID(try requiredText(params, "release"))
    }

    private func repo(_ params: [String: JSONValue]) throws -> String {
        try ReleaseID.validatedRepo(try requiredText(params, "repo"))
    }

    func requiredText(_ params: [String: JSONValue], _ key: String) throws -> String {
        guard let value = try text(params, key) else { throw ReleaseError("\(key) is required") }
        return value
    }

    /// Trimmed text; nil when it is missing or null. Blank is refused.
    func text(_ params: [String: JSONValue], _ key: String) throws -> String? {
        guard let raw = params[key], raw != .null else { return nil }
        guard let value = raw.stringValue else { throw ReleaseError("\(key) must be text") }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ReleaseError("\(key) is empty") }
        guard text.count <= Self.maxText else { throw ReleaseError("\(key) is longer than \(Self.maxText) characters") }
        return text
    }

    func texts(_ params: [String: JSONValue], _ key: String) throws -> [String] {
        guard let raw = params[key], raw != .null else { return [] }
        guard let items = raw.arrayValue, items.count <= Self.maxTexts else {
            throw ReleaseError("\(key) must be a list of at most \(Self.maxTexts) texts")
        }
        return try items.map { try requiredText([key: $0], key) }
    }

    func flag(_ params: [String: JSONValue], _ key: String) throws -> Bool {
        switch params[key] {
        case nil, .null?: return false
        case .bool(let value)?: return value
        default: throw ReleaseError("\(key) must be true or false")
        }
    }

    func uuid(_ params: [String: JSONValue], _ key: String) throws -> String? {
        try text(params, key).map { value in
            guard let id = UUID(uuidString: value) else { throw ReleaseError("\(key) must be a session id") }
            return id.uuidString
        }
    }

    // MARK: Errors

    /// A refusal as the RPC's `invalidParams`, so the CLI prints its words.
    func refusing<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw Self.rpcError(error) }
    }

    func refusing<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw Self.rpcError(error) }
    }

    private static func rpcError(_ error: Error) -> RPCError {
        switch error {
        case let error as RPCError: error
        case let error as ReleaseError: .invalidParams(error.description)
        case let error as PageRegistryError: .invalidParams(error.localizedDescription)
        default: .applicationError(error.localizedDescription)
        }
    }
}
