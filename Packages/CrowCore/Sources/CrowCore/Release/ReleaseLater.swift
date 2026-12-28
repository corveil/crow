import Foundation

/// A check of a release that has to wait, such as "no new errors after a day"
/// (crow#2021, ADR 0046). Its time counts from when the version went live.
/// `crowd` keeps the clock, and starts a session for those an approval covers.
public struct ReleaseLater: Codable, Equatable, Sendable {
    /// A new case must raise ``ReleaseRecord/currentSchema``.
    public enum Result: String, Codable, Sendable, CaseIterable {
        case passed, failed, skipped
        /// Nothing is left to check, such as when a later release took over.
        case notNeeded = "not_needed"
    }

    /// `l1`, `l2`, … in this release.
    public var id: String
    /// What the session calls it: with the kind it is the key of the note.
    public var name: String
    /// What to look at, in words.
    public var what: String?
    /// The ``ReleaseTest/title`` whose approval covers it.
    public var test: String
    /// How many days after it went live it is due.
    public var days: Int
    /// Only a person can do it. Nil: a session does.
    public var byPerson: Bool?
    /// Nil until it was checked.
    public var result: Result?
    public var at: Date?
    /// The evidence, or why it wasn't checked.
    public var note: String?
    /// The operator who said how it went, when it was one.
    public var by: String?
    /// The sessions Crow started for it, oldest first.
    public var runs: [ReleaseLaterRun]?
    /// Why the last session for it couldn't start. Nil once one did.
    public var problem: String?
    /// When the operator said that they know it failed.
    public var seenAt: Date?
    /// The release that handed it on, open.
    public var from: String?
    /// The release it moved to. It isn't open here any more.
    public var movedTo: String?

    public init(id: String, name: String, test: String, days: Int) {
        self.id = id
        self.name = name
        self.test = test
        self.days = days
    }

    /// It still has to be checked, here.
    public var isOpen: Bool { result == nil && movedTo == nil }
    /// The session that has it now.
    public var openRun: ReleaseLaterRun? { isOpen ? runs?.last { $0.endedAt == nil } : nil }

    enum CodingKeys: String, CodingKey {
        case id, name, what, test, days, byPerson = "by_person", result, at, note, by, runs, problem, seenAt = "seen_at"
        case from, movedTo = "moved_to"
    }
}

/// One session that Crow started for a later check. It is written down before
/// the session opens, so a restart in between starts no second one.
public struct ReleaseLaterRun: Codable, Equatable, Sendable {
    public var session: String
    public var startedAt: Date
    /// When the session was there. Nil: it is opening, or couldn't start.
    public var openedAt: Date?
    /// When it was over: the check has a result, or the session stopped.
    public var endedAt: Date?
    /// It waits for an AWS sign-in. That counts neither as idle nor as failed.
    public var waitsForAWS: Bool?

    public init(session: String, startedAt: Date) {
        self.session = session
        self.startedAt = startedAt
    }

    /// It ended before it was there.
    public var couldNotStart: Bool { openedAt == nil && endedAt != nil }

    enum CodingKeys: String, CodingKey {
        case session, startedAt = "started_at", openedAt = "opened_at", endedAt = "ended_at", waitsForAWS = "waits_for_aws"
    }
}
