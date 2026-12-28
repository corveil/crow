import CrowCore
import CrowIPC
import Foundation

/// How a release goes on after a failure, a stop or without its tests
/// (crow#2019, ADR 0046). `choose` and `close` are the operator's, and the
/// daemon takes them from the web UI only. `rollback` is the session's: it
/// writes down commands and how they went, and runs nothing.
extension ReleaseRPC {
    /// `release-choose {release, id}` → `{chosen, refused, release}`: say how to
    /// go on. A second click is the same choice.
    public func choose(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let id = try release(params)
            let choiceID = try requiredText(params, "id")
            try requireOn()
            let by = await operatorName(id.repo)
            var waits = false
            let result = try store.transaction { store -> [String: JSONValue] in
                var record = try Self.existing(id, in: store)
                func answer(_ refused: String? = nil) throws -> [String: JSONValue] {
                    try reply(record, in: store, [
                        "chosen": .bool(refused == nil), "refused": refused.map(JSONValue.string) ?? .null,
                    ])
                }
                if record.choices?.contains(where: { $0.id == choiceID }) == true { return try answer() }
                let time = now()
                let approvals = Self.approvals(
                    record, in: store, among: store.records().records, recipe: try? store.recipe(id.repo), now: time)
                guard let choice = approvals.choices.first(where: { $0.id == choiceID }) else {
                    return try answer("The card no longer offers this. It shows how things are now")
                }
                record.choices = (record.choices ?? []) + [ReleaseChoice(
                    id: choice.id, kind: choice.kind, by: by, at: time, since: record.watch?.since ?? record.plannedAt)]
                switch choice.kind {
                case .nextVersion:
                    record.tell(
                        "\(by) chose to fix \(id) in the next version. Leave this one as it is: don't run it again. "
                            + "Fix what failed, then plan the next version.", at: time)
                case .rollback:
                    record.tell(
                        "\(by) wants to roll back \(id). Work out the exact commands and write them down, in order, with "
                            + "`crow release rollback --release \(id) --command \"…\"`, once per command. Say what they do with --note. "
                            + "Run none of them: the operator approves those words on the card first.", at: time)
                case .look:
                    record.tell("\(by) asks you to look into the check of \(id) that failed: \(record.watch?.detail ?? "")", at: time)
                case .test where approvals.stage == .halfRolledBack:
                    record.tell("\(by) says \(id) is still live although its roll-back failed. Go on with its tests.", at: time)
                case .test:
                    record.tell("\(by) goes on to the tests of \(id), with the failed check known.", at: time)
                case .wait:
                    waits = true
                case .keep:
                    break
                }
                try store.save(record)
                CrowLog.info("[release] \(id): \(by) chose \(choice.kind.rawValue)")
                return try answer()
            }
            if waits { await watcher?.planned(id) }
            return result
        }
    }

    /// `release-close {release, reason}`: end a release after its deploy
    /// without testing it. Its open tests go to the next release, and what its
    /// tests left in production stays listed.
    public func close(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let id = try release(params)
            let reason = try requiredText(params, "reason")
            try requireOn()
            let by = await operatorName(id.repo)
            return try store.transaction { store in
                var record = try Self.existing(id, in: store)
                // One whose deploy failed after it was closed is open again.
                guard !record.isClosed else { return try reply(record, in: store) }
                let time = now()
                let approvals = Self.approvals(
                    record, in: store, among: store.records().records, recipe: try? store.recipe(id.repo), now: time)
                guard approvals.canClose else {
                    throw ReleaseError(
                        "\(id) can't be closed: " + (approvals.closeLock.map { $0.lowercasedFirst }
                            ?? (!record.isTagged ? "it isn't tagged, so stop it instead"
                                : record.watch?.state.isFailure == true ? "it failed, so choose how to go on" : "nothing in it is open")))
                }
                record.closed = ReleaseClosed(at: time, by: by, reason: reason)
                record.endApprovals("\(by) closed the release", by: by, at: time) {
                    ![ReleaseApproval.Kind.recipe.rawValue, ReleaseApproval.Kind.filing.rawValue].contains($0.kind)
                }
                let left = record.leftObjects
                record.tell(
                    "\(by) closed \(id) without testing it: \(reason). Run no more tests for it. Its open ones move to the next release."
                        + (left.isEmpty ? "" : "\nStill to clean up in production:\n"
                            + left.map { "- \($0.name)\($0.note.map { ": \($0)" } ?? "")" }.joined(separator: "\n")
                            + "\nNote each one with `crow release note --release \(id) --kind object --name \"…\" --result cleaned`."),
                    at: time)
                try store.save(record)
                try ReleaseHandOn.run(id, in: store, now: time)
                CrowLog.info("[release] \(id): \(by) closed it without testing")
                return try reply(try Self.existing(id, in: store), in: store)
            }
        }
    }

    /// `release-rollback {release, commands | result | remove, note?}`: the
    /// commands that would roll it back, or how running them went.
    public func rollback(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        var ended = false
        let reply = try writeRollback(params, ended: &ended)
        // Someone may run it again on GitHub, so Crow goes on looking.
        if ended { await watcher?.planned(try refusing { try release(params) }) }
        return reply
    }

    /// - Parameter ended: set when a roll-back was reported, or an approved one
    ///   given up.
    private func writeRollback(_ params: [String: JSONValue], ended: inout Bool) throws -> [String: JSONValue] {
        let commands = try refusing {
            try requireOn()
            return try texts(params, "commands")
        }
        // A later release may have been tagged while it was rolled back.
        return try edit(params, handsOn: true) { record, _ in
            let result = try text(params, "result")
            let note = try text(params, "note")
            let remove = try flag(params, "remove")
            guard [!commands.isEmpty, result != nil, remove].count(where: { $0 }) == 1 else {
                throw ReleaseError("pass the commands, their result, or remove, and one of them alone")
            }
            let time = now()
            /// Ends the approval of commands that aren't the ones to run any
            /// more. They may have been running, and nobody said how far they
            /// got: that stays in the record, and holds the lane.
            func giveUp(_ rollback: ReleaseRollback?, _ why: String) {
                guard let open = record.openRollback else { return }
                ended = true
                record.endApprovals(why, by: nil, at: time) { $0.id == open.id }
                var action = ReleaseAction(
                    id: "a\(record.actions.count + 1)", kind: ReleaseAction.rollback, approval: open.id, startedAt: open.at)
                action.finishedAt = time
                action.outcome = ReleaseAction.RollbackOutcome.unreported.rawValue
                action.detail = "\(why) after they were approved, and some may have run"
                action.run = rollback?.run ?? record.run?.id
                action.attempt = rollback?.attempt ?? record.run?.attempt ?? 1
                record.actions.append(action)
                record.noteRollbackDuringDeploy(at: time)
                record.tell("The approval \(open.id) to roll back \(record.id) has ended. \(why). Run nothing until the operator approves again.", at: time)
            }

            if let result {
                guard let outcome = ReleaseAction.RollbackOutcome(rawValue: result) else {
                    throw ReleaseError("the result of a roll-back is done or failed")
                }
                guard let rollback = record.rollback, record.isTagged else { throw ReleaseError("\(record.id) has no roll-back to report on") }
                let approval = record.openRollback
                var action = ReleaseAction(
                    id: "a\(record.actions.count + 1)", kind: ReleaseAction.rollback, approval: approval?.id,
                    startedAt: approval?.at ?? time)
                action.finishedAt = time
                action.outcome = outcome.rawValue
                action.run = rollback.run ?? record.run?.id
                action.attempt = rollback.attempt ?? record.run?.attempt ?? 1
                action.detail = [approval == nil ? "No approval covered it" : nil, note].compactMap { $0 }.joined(separator: ". ")
                if action.detail?.isEmpty == true { action.detail = nil }
                record.actions.append(action)
                if let approval, let index = record.approvals.firstIndex(where: { $0.id == approval.id }) {
                    record.approvals[index].used = rollback.commands
                }
                // To run anything again, its commands are written again.
                record.rollback = nil
                record.noteRollbackDuringDeploy(at: time)
                ended = true
                return
            }
            if remove {
                guard record.rollback != nil else { throw ReleaseError("\(record.id) has no roll-back") }
                let old = record.rollback
                record.rollback = nil
                giveUp(old, "Its commands were removed")
                return
            }
            for command in commands { try Self.requirePlain(command) }
            // The card offers them only while the release is open.
            record.reopenIfCrowClosedIt()
            if record.rollback?.commands == commands {
                if let note { record.rollback?.note = note }
                return
            }
            let old = record.rollback
            record.rollback = ReleaseRollback(commands: commands, note: note, at: time, session: try uuid(params, "from_session"))
            giveUp(old, "Its commands changed")
        }
    }

    /// What the card shows has to be all of the command: nothing hidden, turned
    /// around or outside a line.
    private static func requirePlain(_ command: String) throws {
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate]
        let isPlain = command.unicodeScalars.allSatisfy {
            !hidden.contains($0.properties.generalCategory) && ($0.properties.generalCategory != .spaceSeparator || $0 == " ")
        }
        guard isPlain else {
            throw ReleaseError("a command has a character that wouldn't show, or more than one line: write each command as one plain line")
        }
    }

    /// `release-note --kind object`: something a test made in production.
    func noteObject(
        _ name: String, result: String?, _ words: String?, _ params: [String: JSONValue], _ record: inout ReleaseRecord
    ) throws {
        var objects = record.objects ?? []
        let index = objects.firstIndex { $0.name == name }
        guard let result else {
            guard let index else { throw ReleaseError("\(record.id) has no object '\(name)'") }
            objects.remove(at: index)
            record.objects = objects.isEmpty ? nil : objects
            return
        }
        if index == nil, objects.count >= Self.maxTexts { throw ReleaseError("\(record.id) has \(Self.maxTexts) of them already") }
        let number = objects.compactMap { Int($0.id.dropFirst()) }.max() ?? 0
        let session = try uuid(params, "from_session")
        var object = index.map { objects[$0] } ?? ReleaseObject(id: "o\(number + 1)", name: name, note: nil, at: now(), session: session)
        object.note = words ?? object.note
        object.cleanedAt = result == "cleaned" ? object.cleanedAt ?? now() : nil
        if let index { objects[index] = object } else { objects.append(object) }
        record.objects = objects
    }

    /// The entry of a run again or a cancel, before GitHub is asked.
    static func addAction(_ offer: ReleaseApprovals.Offer, to record: inout ReleaseRecord, now: Date) throws -> String {
        guard let run = record.run else { throw ReleaseError("\(record.id) has no run") }
        let isRerun = offer.kind == .rerun
        for index in record.actions.indices
        where !isRerun && record.actions[index].kind == ReleaseAction.cancelRun
            && record.actions[index].outcome == ReleaseAction.CancelOutcome.asked.rawValue {
            record.actions[index].outcome = ReleaseAction.CancelOutcome.notDone.rawValue
            record.actions[index].detail = "It went on, and was cancelled again"
        }
        var action = ReleaseAction(
            id: "a\(record.actions.count + 1)", kind: isRerun ? ReleaseAction.rerun : ReleaseAction.cancelRun, approval: offer.id,
            startedAt: now)
        action.run = run.id
        action.attempt = run.attempt ?? 1
        record.actions.append(action)
        return action.id
    }
}

extension ReleaseRecord {
    /// A stop that is taken back holds again with all that had moved on: the
    /// next plan keeps its copies. The operator wants this one, so the week
    /// that a quiet plan gets doesn't count any more.
    mutating func takeBackStop(by: String, at now: Date) {
        stopped = nil
        for index in holds.indices { holds[index].movedTo = nil }
        for index in questions.indices { questions[index].movedTo = nil }
        for index in tests.indices { tests[index].movedTo = nil }
        for index in (later ?? []).indices { later?[index].movedTo = nil }
        let count = (choices ?? []).count { $0.kind == .keep }
        choices = (choices ?? []) + [ReleaseChoice(
            id: "keep-\(watch?.history.count ?? 0).\(count + 1)", kind: .keep, by: by, at: now, since: watch?.since ?? plannedAt)]
    }
}
