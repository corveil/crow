import CrowCore
import CrowIPC
import Foundation

/// The checks of a release that wait for a date (crow#2021, ADR 0046): what the
/// session lists and finds, and what the operator says on the card.
/// ``ReleaseSchedule`` keeps the clock.
extension ReleaseRPC {
    /// `release-note --kind later`: list a check that waits, say when it is due
    /// and which test's approval covers it, or say how it went.
    func noteLater(
        _ name: String, _ result: String?, _ words: String?, remove: Bool, _ params: [String: JSONValue], _ record: inout ReleaseRecord
    ) throws {
        var later = record.later ?? []
        let index = later.firstIndex { $0.name == name }
        if remove {
            guard let index else { throw ReleaseError("\(record.id) has no later check '\(name)'") }
            later.remove(at: index)
            record.later = later
            return
        }
        if let moved = index.flatMap({ later[$0].movedTo }) {
            throw ReleaseError("the later check '\(name)' moved to \(moved): note it there")
        }
        guard let result else { throw ReleaseError("the result of a later check is open, passed, failed, skipped or not_needed") }
        guard result == "open" else {
            guard let outcome = ReleaseLater.Result(rawValue: result) else {
                throw ReleaseError("the result of a later check is open, passed, failed, skipped or not_needed")
            }
            guard let index else { throw ReleaseError("\(record.id) has no later check '\(name)': list it first, with --result open") }
            if let by = later[index].by { throw ReleaseError("\(by) said how '\(name)' went, so that stays. To check it again, note it as open") }
            guard outcome == .passed || words != nil else {
                throw ReleaseError(outcome == .failed ? "say what shows that it failed with --note" : "say why it isn't checked with --note")
            }
            settle(&later[index], outcome, words, by: nil)
            record.later = later
            if outcome == .failed { record.reopenIfCrowClosedIt() }
            return
        }

        let when = try text(params, "when"), test = try text(params, "test"), by = try text(params, "by")
        guard let test = test ?? index.map({ later[$0].test }) else {
            throw ReleaseError("say which test's approval covers it with --test")
        }
        guard record.tests.contains(where: { $0.title == test }) else { throw ReleaseError("\(record.id) has no test '\(test)': list it first") }
        guard let days = try when.map(Self.days) ?? index.map({ later[$0].days }) else {
            throw ReleaseError("say when it is due with --when, such as deploy+1d")
        }
        guard [nil, "person", "session"].contains(by) else { throw ReleaseError("by is person or session") }
        if index == nil, later.count >= Self.maxTexts { throw ReleaseError("\(record.id) has \(Self.maxTexts) of them already") }
        let number = later.compactMap { Int($0.id.dropFirst()) }.max() ?? 0
        var check = index.map { later[$0] } ?? ReleaseLater(id: "l\(number + 1)", name: name, test: test, days: days)
        if check.result != nil {
            // It is to be checked again.
            check.runs = nil
            check.at = nil
            check.note = nil
            check.by = nil
            check.seenAt = nil
            check.problem = nil
        }
        check.result = nil
        check.test = test
        check.days = days
        if let words { check.what = words }
        if let by { check.byPerson = by == "person" ? true : nil }
        if let index { later[index] = check } else { later.append(check) }
        record.later = later
        record.reopenIfCrowClosedIt()
    }

    /// `deploy+3d` as days. One that is due with the deploy isn't a later check:
    /// the session that tests the release does it.
    static func days(_ when: String) throws -> Int {
        guard let match = when.wholeMatch(of: /deploy\+([1-9][0-9]?)d/), let days = Int(match.output.1) else {
            throw ReleaseError("when is deploy+1d to deploy+99d: days after the version is live")
        }
        return days
    }

    private func settle(_ check: inout ReleaseLater, _ result: ReleaseLater.Result, _ words: String?, by: String?) {
        // The same failure said again is no new one.
        if result != .failed || check.result != .failed { check.seenAt = nil }
        check.result = result
        check.at = now()
        check.note = words
        check.by = by
        check.problem = nil
        check.endRuns(at: now())
    }

    /// `release-later-answer {release, id, answer, note?}` → `{refused,
    /// release}`: the operator says how a later check went (`passed`, `failed`,
    /// `skipped`), that they know it failed (`seen`), or that Crow should try
    /// again (`again`). From the card only.
    public func answerLater(_ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        try await refusing {
            let id = try release(params)
            let checkID = try requiredText(params, "id"), answer = try requiredText(params, "answer"), words = try text(params, "note")
            try requireOn()
            let by = await operatorName(id.repo)
            return try store.transaction { store in
                var record = try Self.existing(id, in: store)
                guard let index = record.later?.firstIndex(where: { $0.id == checkID }), var check = record.later?[index] else {
                    throw ReleaseError("\(id) has no later check \(checkID)")
                }
                func reply(_ refused: String? = nil) throws -> [String: JSONValue] {
                    try self.reply(record, in: store, ["refused": refused.map(JSONValue.string) ?? .null])
                }
                switch answer {
                case "seen":
                    guard check.result == .failed else { return try reply("It hasn't failed") }
                    check.seenAt = check.seenAt ?? now()
                case "again":
                    guard record.state(of: check, at: now()).kind == .stuck else { return try reply("Crow isn't stuck on it any more") }
                    check.runs = nil
                    check.problem = nil
                case "passed", "failed", "skipped":
                    guard check.isOpen, let result = ReleaseLater.Result(rawValue: answer) else {
                        return try reply(check.movedTo.map { "It moved to \($0)" } ?? "It has a result already")
                    }
                    settle(&check, result, words ?? "\(by) said so on the card", by: by)
                    if result == .failed { check.seenAt = now() }
                    record.tell(
                        "\(by) says that a later check of \(id) \(result == .skipped ? "is skipped" : answer): \(check.label) (\(check.name))."
                            + (words.map { " \($0)" } ?? "")
                            + " Run `/crow-release later \(id)`: it puts that on the release's page and settles its test.",
                        must: true, at: now())
                default: throw ReleaseError("answer is passed, failed, skipped, seen or again")
                }
                record.later?[index] = check
                try store.save(record)
                CrowLog.info("[release] \(id): \(by) answered the later check \(checkID): \(answer)")
                return try reply()
            }
        }
    }
}

extension ReleaseRecord {
    /// Crow closed it because nothing was left. Now something is.
    mutating func reopenIfCrowClosedIt() {
        if closed?.tested == true { closed = nil }
    }
}
