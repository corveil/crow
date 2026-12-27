import CrowCore
import CrowIPC
import Foundation

/// What the `release-*` RPCs behind `crow release` do (crow#2015, ADR 0046).
///
/// It records and reads. Nothing here tags, approves, deploys or runs a
/// check, and no parameter asks it to.
public struct ReleaseRPC: Sendable {
    /// The longest reason, question or note.
    static let maxText = 2_000

    let store: ReleaseStore
    let planner: ReleasePlanner
    let now: @Sendable () -> Date

    public init(
        store: ReleaseStore, planner: ReleasePlanner,
        // Whole seconds: the files store no fractions, so what a write answers
        // with is what a later read gives.
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }
    ) {
        self.store = store
        self.planner = planner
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

            let before = try store.transaction { try $0.record(id) }
            if let before { try Self.requireUntouched(before) }
            // Without --commit an existing plan keeps its pin: listing its
            // changes again must not quietly ship newer ones. A start someone
            // chose stays too, or the changes before a newer tag would go.
            let chosen = before.flatMap {
                $0.sinceChosen ? ReleasePlanner.Start(name: $0.since, commit: $0.sinceCommit) : nil
            }
            let scope = try await planner.scope(
                repo: id.repo, version: id.version, commit: commit ?? before?.commit, since: since,
                pattern: id.tagPattern, keeping: chosen)
            let sinceChosen = since != nil || chosen != nil

            return try store.transaction { store in
                let recipe = try store.recipe(id.repo)?.current?.version
                guard var record = try store.record(id) else {
                    let record = ReleaseRecord(
                        id: id, commit: scope.commit, createdAt: now(), since: scope.since,
                        sinceCommit: scope.sinceCommit, sinceChosen: sinceChosen, changes: scope.changes,
                        recipeVersion: recipe,
                        session: session ?? caller, page: page)
                    try store.save(record)
                    return try reply(record, in: store, [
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
                try store.save(record)
                return try reply(record, in: store, [
                    "created": .bool(false), "warnings": .array(warnings.map(JSONValue.string)),
                ])
            }
        }
    }

    /// A plan can change until Crow did something for it. After that the
    /// record says what was done to exactly this commit.
    private static func requireUntouched(_ record: ReleaseRecord) throws {
        guard record.actions.isEmpty, record.run == nil, record.live == nil else {
            throw ReleaseError("\(record.id) is past planning, so its commit and changes stay as they are: plan the next version")
        }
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

    private func edit(
        _ params: [String: JSONValue], _ change: (inout ReleaseRecord, ReleaseStore.Transaction) throws -> Void
    ) throws -> [String: JSONValue] {
        try refusing {
            let id = try release(params)
            return try store.transaction { store in
                var record = try Self.existing(id, in: store)
                try change(&record, store)
                try store.save(record)
                return try reply(record, in: store)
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
            return try store.transaction { store in
                let (records, badRecords) = store.records()
                let unreadable = (badRecords + store.recipes().unreadable).filter {
                    repo == nil || $0.name.split(separator: "@").first.map(String.init) == repo
                }
                return [
                    "releases": .array(try records.filter { repo == nil || $0.repo == repo }.map { record in
                        .object([
                            "id": .string(record.id), "repo": .string(record.repo), "version": .string(record.version),
                            "commit": .string(record.commit), "since": .string(record.since),
                            "created_at": Self.date(record.createdAt), "planned_at": Self.date(record.plannedAt),
                            "change_count": .int(record.changes.count),
                            "blockers": .array(try Self.blockers(record, in: store)),
                            "recipe_version": record.recipeVersion.map(JSONValue.int) ?? .null,
                            "live_at": record.live.map { Self.date($0.at) } ?? .null,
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

    // MARK: Recipes

    /// `release-recipe-set`: save a recipe as a draft.
    public func setRecipe(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try refusing {
            let repo = try repo(params)
            guard let json = params["recipe"] else { throw ReleaseError("recipe is required") }
            let recipe = try ReleaseRecipe(json: json)
            let session = try uuid(params, "from_session")
            return try store.transaction { store in
                var history = try store.recipe(repo) ?? ReleaseRecipeHistory(repo: repo)
                let saved = history.save(recipe, at: now(), session: session)
                if saved { try store.save(history) }
                guard let current = history.current else { throw ReleaseError("\(repo) has no recipe") }
                var result = Self.recipeJSON(current, of: history, in: store)
                result["saved"] = .bool(saved)
                return result
            }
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
    private func reply(
        _ record: ReleaseRecord, in store: ReleaseStore.Transaction, _ more: [String: JSONValue] = [:]
    ) throws -> [String: JSONValue] {
        guard case .object(var release) = try Self.json(record) else { throw ReleaseError("\(record.id) can't be shown") }
        for key in ["recipe_version", "run", "live", "session", "page"] where release[key] == nil { release[key] = .null }
        release["schema"] = nil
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
        return more.merging(["release": .object(release)]) { first, _ in first }
    }

    /// What stands between the plan and its tag: open holds, open questions,
    /// and releases it waits for that aren't live.
    private static func blockers(_ record: ReleaseRecord, in store: ReleaseStore.Transaction) throws -> [JSONValue] {
        func row(_ kind: String, _ id: String, _ change: String?, _ text: String) -> JSONValue {
            .object(["kind": .string(kind), "id": .string(id), "change": string(change), "text": .string(text)])
        }
        return record.openHolds.map { row("hold", $0.id, $0.change, $0.reason) }
            + record.openQuestions.map { row("question", $0.id, $0.change, $0.question) }
            + record.after.compactMap { id in
                do {
                    guard let other = try store.record(try ReleaseID(id)) else {
                        return row("after", id, nil, "there is no release \(id) any more")
                    }
                    return other.live == nil ? row("after", id, nil, "\(id) isn't live yet") : nil
                } catch {
                    // Not known to be live, so it still blocks.
                    return row("after", id, nil, error.localizedDescription)
                }
            }
    }

    private static func json(_ value: some Encodable) throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value))
    }

    private static func date(_ date: Date) -> JSONValue { .string(SharedISO8601.plain.string(from: date)) }
    private static func string(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }

    // MARK: Params

    private static func existing(_ id: ReleaseID, in store: ReleaseStore.Transaction) throws -> ReleaseRecord {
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

    private func release(_ params: [String: JSONValue]) throws -> ReleaseID {
        try ReleaseID(try requiredText(params, "release"))
    }

    private func repo(_ params: [String: JSONValue]) throws -> String {
        try ReleaseID.validatedRepo(try requiredText(params, "repo"))
    }

    private func requiredText(_ params: [String: JSONValue], _ key: String) throws -> String {
        guard let value = try text(params, key) else { throw ReleaseError("\(key) is required") }
        return value
    }

    /// Trimmed text; nil when it is missing or null. Blank is refused.
    private func text(_ params: [String: JSONValue], _ key: String) throws -> String? {
        guard let raw = params[key], raw != .null else { return nil }
        guard let value = raw.stringValue else { throw ReleaseError("\(key) must be text") }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ReleaseError("\(key) is empty") }
        guard text.count <= Self.maxText else { throw ReleaseError("\(key) is longer than \(Self.maxText) characters") }
        return text
    }

    private func flag(_ params: [String: JSONValue], _ key: String) throws -> Bool {
        switch params[key] {
        case nil, .null?: return false
        case .bool(let value)?: return value
        default: throw ReleaseError("\(key) must be true or false")
        }
    }

    private func uuid(_ params: [String: JSONValue], _ key: String) throws -> String? {
        try text(params, key).map { value in
            guard let id = UUID(uuidString: value) else { throw ReleaseError("\(key) must be a session id") }
            return id.uuidString
        }
    }

    // MARK: Errors

    /// A refusal as the RPC's `invalidParams`, so the CLI prints its words.
    private func refusing<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw Self.rpcError(error) }
    }

    private func refusing<T>(_ body: () async throws -> T) async throws -> T {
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
