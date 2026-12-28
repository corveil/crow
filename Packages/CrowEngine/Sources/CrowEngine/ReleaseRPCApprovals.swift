import CrowCore
import CrowIPC
import Foundation

/// What the operator does on a release's card (crow#2018, ADR 0046): approve,
/// cancel a tag that counts down, stop. The daemon takes these from the web UI
/// only, and they need the trial `release.approvals`.
///
/// Each approval has an id and works once. The card sends back what it showed,
/// and an approval of something that changed since is refused with the
/// difference.
extension ReleaseRPC {
    /// `release-approve {release, id, shown}` →
    /// `{approved, already, refused, difference, approval, release}`.
    /// `approved` is false for a second click, whose `approval` is the first
    /// one's, and for a refusal, which `refused` and `difference` explain.
    public func approve(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let id = try release(params)
            let offerID = try requiredText(params, "id")
            try requireOn()
            let shown = try ReleaseShown(json: params["shown"])
            let by = await operatorName(id.repo)

            var tag: String?, asked: String?
            let result = try store.transaction { store -> [String: JSONValue] in
                var record = try Self.existing(id, in: store)
                let records = store.records().records
                func answer(
                    approved: Bool = false, already: Bool = false, _ refused: String? = nil, _ difference: [String] = []
                ) throws -> [String: JSONValue] {
                    let given = Self.approvals(record, in: store, among: records, recipe: try? store.recipe(id.repo), now: now())
                        .given.first { $0.id == offerID }
                    return try reply(record, in: store, [
                        "approved": .bool(approved), "already": .bool(already),
                        "refused": refused.map(JSONValue.string) ?? .null,
                        "difference": .array(difference.map(JSONValue.string)),
                        "approval": given?.json ?? .null,
                    ])
                }

                var history = try store.recipe(id.repo)
                let approvals = Self.approvals(record, in: store, among: records, recipe: history, now: now())
                if approvals.given.contains(where: { $0.id == offerID }) { return try answer(already: true) }
                guard let offer = approvals.offers.first(where: { $0.id == offerID }) else {
                    return try answer("The card no longer offers this. It shows how things are now")
                }
                let difference = shown.difference(to: offer.shown)
                guard difference.isEmpty else {
                    return try answer("Something changed since the card showed it, so nothing was approved", difference)
                }
                guard offer.locks.isEmpty else { return try answer("It is locked, so nothing was approved", offer.locks) }
                guard offer.kind != .tag || tagger != nil else { throw ReleaseError("this crowd can't push a tag") }
                guard ![.rerun, .cancelRun].contains(offer.kind) || runner != nil else {
                    throw ReleaseError("this crowd can't run or cancel anything on GitHub")
                }

                let time = now()
                record.approvals.append(ReleaseApproval(
                    id: offer.id, kind: offer.kind, by: by, at: time, commit: record.commit,
                    recipeVersion: offer.shown.recipeVersion, items: offer.shown.items, shown: offer.shown))
                switch offer.kind {
                case .recipe:
                    if let index = history?.versions.indices.last, var changed = history {
                        changed.versions[index].approved = .init(by: by, at: time)
                        try store.save(changed)
                        history = changed
                    }
                    record.tell("\(by) approved the recipe of \(id.repo), version \(offer.shown.recipeVersion ?? 0).", at: time)
                case .reads, .tests, .filing:
                    let what = switch offer.kind {
                    case .reads: "running these checks, which only read,"
                    case .tests: "running these tests"
                    default: "filing these findings"
                    }
                    record.tell(
                        "\(by) approved \(what) for \(id) (approval \(offer.id)), and nothing else:\n"
                            + offer.shown.items.map { "- \($0)" }.joined(separator: "\n"),
                        // A later check can fail days after the release's session ended.
                        must: offer.kind == .filing, at: time)
                case .tag:
                    // The session hears how the push ended.
                    tag = offer.id
                case .rerun, .cancelRun:
                    // Written with the approval, so a second release of the
                    // lane that is approved now finds this one under way.
                    asked = try Self.addAction(offer, to: &record, now: time)
                case .rollback:
                    record.rollback?.run = record.run?.id
                    record.rollback?.attempt = record.run?.attempt ?? 1
                    record.tell(
                        "\(by) approved rolling back \(id) (approval \(offer.id)). Run exactly these commands, in this order, once, "
                            + "and nothing else:\n" + offer.shown.items.map { "- \($0)" }.joined(separator: "\n")
                            + "\nIf one fails, stop. Then say how it went: "
                            + "`crow release rollback --release \(id) --result done` or `--result failed`, with --note.", at: time)
                }
                try store.save(record)
                CrowLog.info("[release] \(id): \(by) approved \(offer.id)")
                return try answer(approved: true)
            }
            if let tag { await tagger?.begin(id, tag) }
            if let asked { await runner?.begin(id, asked) }
            return result
        }
    }

    /// `release-tag-cancel {release, id}` → `{cancelled, refused, release}`:
    /// end the approval that counts down. Too late once the push started.
    public func cancelTag(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let id = try release(params)
            let approvalID = try requiredText(params, "id")
            try requireOn()
            let by = await operatorName(id.repo)
            return try store.transaction { store in
                var record = try Self.existing(id, in: store)
                var refused: String?
                if record.countingTag?.id == approvalID {
                    record.endApprovals("Cancelled by \(by)", by: by, at: now()) { $0.id == approvalID }
                    try store.save(record)
                    CrowLog.info("[release] \(id): \(by) cancelled \(approvalID)")
                } else if record.actions.contains(where: { $0.approval == approvalID }) {
                    refused = "Too late to cancel: the push had started"
                } else if !record.approvals.contains(where: { $0.id == approvalID && $0.ended != nil }) {
                    throw ReleaseError("\(id) has no approval \(approvalID) to cancel")
                }
                return try reply(record, in: store, [
                    "cancelled": .bool(refused == nil), "refused": refused.map(JSONValue.string) ?? .null,
                ])
            }
        }
    }

    /// `release-stop {release, stopped}`: stop a release before its tag, which
    /// ends its approvals, or take that back, which doesn't bring them back.
    public func stop(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let id = try release(params)
            guard case .bool(let stopped)? = params["stopped"] else { throw ReleaseError("stopped must be true or false") }
            try requireOn()
            let by = await operatorName(id.repo)
            return try store.transaction { store in
                var record = try Self.existing(id, in: store)
                guard stopped != (record.stopped != nil) else { return try reply(record, in: store) }
                let time = now()
                if stopped {
                    let approvals = Self.approvals(
                        record, in: store, among: store.records().records, recipe: try? store.recipe(id.repo), now: time)
                    guard approvals.canStop else {
                        throw ReleaseError("too late to stop \(id): its tag is \(record.isPushing ? "being pushed" : "on GitHub")")
                    }
                    record.stopped = ReleaseStop(at: time, by: by)
                    // A recipe is the repo's, and other releases use it.
                    record.endApprovals("\(by) stopped the release", by: by, at: time) { $0.kind != ReleaseApproval.Kind.recipe.rawValue }
                    record.tell(
                        "\(by) stopped \(id). Its approvals have ended: run nothing more for it, and don't tag it. "
                            + "Its changes and open holds move to the next plan.", at: time)
                } else {
                    record.takeBackStop(by: by, at: time)
                    record.tell("\(by) took back the stop of \(id). What it needs has to be approved again on its card.", at: time)
                }
                try store.save(record)
                if stopped { try ReleaseHandOn.run(id, in: store, now: time) }
                CrowLog.info("[release] \(id): \(by) \(stopped ? "stopped it" : "took back the stop")")
                return try reply(try Self.existing(id, in: store), in: store)
            }
        }
    }

    /// A hold the operator put on the card, or took off it: the session is told.
    public func holdFromCard(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try tellAfter(try hold(params), params) { record in
            record.holds.last.map { "The operator put \(record.id) on hold\($0.change.map { " for \($0)" } ?? ""): \($0.reason)" }
        }
    }

    public func clearFromCard(_ params: [String: JSONValue]) throws -> [String: JSONValue] {
        try tellAfter(try clear(params), params) { record in
            let id = params["id"]?.stringValue
            if let hold = record.holds.first(where: { $0.id == id }) { return "The operator ended the hold of \(record.id): \(hold.reason)" }
            return record.questions.first { $0.id == id }.map {
                "The operator answered '\($0.question)' for \(record.id): \($0.cleared?.note ?? "")"
            }
        }
    }

    private func tellAfter(
        _ result: [String: JSONValue], _ params: [String: JSONValue], _ words: (ReleaseRecord) -> String?
    ) throws -> [String: JSONValue] {
        guard approving() else { return result }
        try refusing {
            let id = try release(params)
            try store.transaction { store in
                var record = try Self.existing(id, in: store)
                guard let text = words(record) else { return }
                record.tell(text, at: now())
                try store.save(record)
            }
        }
        return result
    }

    func requireOn() throws {
        guard approving() else {
            throw ReleaseError("approving a release on its card is a trial that is off: crow flag on \(ExperimentSpec.releaseApprovals.key)")
        }
    }

    /// Whoever set up this Mac: the clone's git name, else the account's.
    func operatorName(_ repo: String) async -> String {
        if let clone = await planner.io.clone(repo), let name = try? await planner.io.git(clone, ["config", "user.name"]) {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        let name = NSFullUserName()
        return name.isEmpty ? "the operator" : name
    }

    // MARK: - Shared with the push

    static func approvals(
        _ record: ReleaseRecord, in store: ReleaseStore.Transaction, among records: [ReleaseRecord],
        recipe: ReleaseRecipeHistory?, lane: ReleaseLane? = nil, now: Date
    ) -> ReleaseApprovals {
        let lane = lane ?? ReleaseLane(store, now: now)
        return ReleaseApprovals(
            record, recipe: recipe, waitsFor: waitsFor(record, in: store).map(\.why),
            sharing: lane.sharing(with: record.repo), lane: lane.locks(for: record),
            others: records.filter { $0.repo == record.repo && $0.id != record.id }, now: now)
    }

    /// Why an approval to tag no longer fits the release; nil when it does.
    static func changed(
        _ approval: ReleaseApproval, _ record: ReleaseRecord, in store: ReleaseStore.Transaction, now: Date
    ) -> String? {
        let current = approvals(record, in: store, among: [record], recipe: try? store.recipe(record.repo), now: now)
        guard let shown = approval.shown else { return "What was approved isn't known" }
        let changes = shown.difference(to: current.tagShown) + current.tagLocks
        return changes.isEmpty ? nil : "Something changed after the approval. " + changes.joined(separator: ". ")
    }

    /// Ends an approval to tag as soon as what it was given for changes, and
    /// not only when the push looks.
    func endStaleTag(_ record: inout ReleaseRecord, in store: ReleaseStore.Transaction) {
        guard let approval = record.countingTag, let why = Self.changed(approval, record, in: store, now: now()) else { return }
        record.endApprovals(why, by: nil, at: now()) { $0.id == approval.id }
    }

    /// Puts the approval that covers each check, test and finding beside it, or
    /// null: what the session's agent goes by.
    static func nameApprovals(of record: ReleaseRecord, in release: inout [String: JSONValue]) {
        func name(_ key: String, _ covering: [String?]) {
            guard case .array(let rows)? = release[key], rows.count == covering.count else { return }
            release[key] = .array(zip(rows, covering).map { row, id in
                guard case .object(var row) = row else { return row }
                row["approval"] = id.map(JSONValue.string) ?? .null
                return .object(row)
            })
        }
        name("reads", (record.reads ?? []).map { record.approval(.reads, covering: $0.check)?.id })
        name("tests", record.tests.map { test in
            test.result != nil ? test.approval : record.approval(test.onlyReads ? .reads : .tests, covering: test.words)?.id
        })
        if case .object(var rollback)? = release["rollback"] {
            // The commands may run only while this names an approval.
            rollback["approval"] = record.openRollback.map { .string($0.id) } ?? .null
            release["rollback"] = .object(rollback)
        }
        name("findings", (record.findings ?? []).map { finding in
            finding.filedAt != nil ? finding.approval : record.approval(.filing, covering: finding.words)?.id
        })
    }

    // MARK: - Telling the session

    public struct PendingMessage: Sendable {
        /// Nil for a release that never had one.
        public var session: UUID?
        public var release: String
        public var message: ReleaseMessage
        /// It has to be done, also when its session is gone: others wait for the
        /// release, or the operator answered a check or approved a finding days
        /// after the deploy.
        public var holdsLane: Bool
    }

    /// What the sessions still have to be told, oldest first, one per release.
    public func pendingMessages() -> [PendingMessage] {
        store.transaction { store in
            let read = store.records()
            let waiting = read.records.filter { $0.messages?.isEmpty == false }
            guard !waiting.isEmpty else { return [] }
            let lane = ReleaseLane(store, read: read, now: now())
            return waiting.map {
                PendingMessage(
                    session: $0.session.flatMap(UUID.init), release: $0.id, message: $0.messages![0],
                    holdsLane: lane.isHeld(by: $0.id) || $0.messages![0].must == true)
            }
        }
    }

    /// The session took it, or never will.
    public func messageDone(_ release: String, _ message: UUID) {
        change(release) { record in
            record.messages?.removeAll { $0.id == message }
            if record.messages?.isEmpty == true { record.messages = nil }
        }
    }

    /// The runner keeps its refusal of an id, so the next try needs another.
    public func renewMessage(_ release: String, _ message: UUID) {
        change(release) { record in
            guard let index = record.messages?.firstIndex(where: { $0.id == message }) else { return }
            record.messages?[index].id = UUID()
        }
    }

    private func change(_ release: String, _ body: (inout ReleaseRecord) -> Void) {
        do {
            try store.transaction { store in
                guard var record = try store.record(try ReleaseID(release)) else { return }
                body(&record)
                try store.save(record)
            }
        } catch {
            CrowLog.info("[release] the messages of \(release) can't be written: \(error.localizedDescription)")
        }
    }
}
