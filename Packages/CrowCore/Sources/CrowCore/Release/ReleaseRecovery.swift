import Foundation

// What a record keeps of a failure, a stop and a close (crow#2019, ADR 0046).

/// What the operator chose on the card when a release failed, when Crow
/// couldn't tell, or when a plan went quiet. It changes nothing in production:
/// what does is a ``ReleaseApproval``.
public struct ReleaseChoice: Codable, Equatable, Sendable {
    /// A new case must raise ``ReleaseRecord/currentSchema``.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Leave this version as it is, and fix it in the next one.
        case nextVersion = "next_version"
        /// The session writes the commands that roll it back.
        case rollback
        /// Find out why a check failed after the deploy.
        case look
        /// Go on to the tests, with the failed check known.
        case test
        /// Wait longer for what Crow can't tell yet.
        case wait
        /// Keep a plan that nothing happened to for a week.
        case keep
    }

    public var id: String
    public var kind: Kind
    public var by: String
    public var at: Date
    /// The state it was an answer to, by when that began. It says nothing about
    /// a later one.
    public var since: Date

    public init(id: String, kind: Kind, by: String, at: Date, since: Date) {
        self.id = id
        self.kind = kind
        self.by = by
        self.at = at
        self.since = since
    }
}

/// The exact commands that roll a release back. The session's agent writes
/// them, the operator approves those words, and the agent runs them.
public struct ReleaseRollback: Codable, Equatable, Sendable {
    public var commands: [String]
    /// What they do, and what to know before.
    public var note: String?
    public var at: Date
    public var session: String?
    /// The run and its attempt when it was approved: what it takes back. A
    /// later attempt deploys anew.
    public var run: Int?
    public var attempt: Int?

    public init(commands: [String], note: String?, at: Date, session: String?) {
        self.commands = commands
        self.note = note
        self.at = at
        self.session = session
    }
}

/// The operator closed a release after its deploy, without testing it, or Crow
/// closed one whose checks all have a result (crow#2021).
public struct ReleaseClosed: Codable, Equatable, Sendable {
    public var at: Date
    public var by: String
    public var reason: String
    /// Crow closed it: every check has a result, and none failed.
    public var tested: Bool?

    public init(at: Date, by: String, reason: String) {
        self.at = at
        self.by = by
        self.reason = reason
    }
}

/// A later version was tagged, so this one is tested no further.
public struct ReleaseReplaced: Codable, Equatable, Sendable {
    /// `owner/name@version`.
    public var by: String
    public var at: Date

    public init(by: String, at: Date) {
        self.by = by
        self.at = at
    }
}

/// Something a test made in production. It stays listed until it is gone.
public struct ReleaseObject: Codable, Equatable, Sendable {
    /// `o1`, `o2`, … in this release.
    public var id: String
    public var name: String
    /// How to clean it up.
    public var note: String?
    public var at: Date
    public var session: String?
    public var cleanedAt: Date?

    public init(id: String, name: String, note: String?, at: Date, session: String?) {
        self.id = id
        self.name = name
        self.note = note
        self.at = at
        self.session = session
    }

    enum CodingKeys: String, CodingKey { case id, name, note, at, session, cleanedAt = "cleaned_at" }
}

/// Hours in which a release mustn't be tagged, each as the plan spelled it:
/// `22:00-06:00` every day, or `fri 16:00-24:00` on the days it names.
public struct ReleaseNoTagHours: Codable, Equatable, Sendable {
    public var windows: [String]
    /// The time zone they are in: the Mac's when they were set.
    public var timeZone: String

    public init(windows: [String], timeZone: String) {
        self.windows = windows
        self.timeZone = timeZone
    }

    enum CodingKeys: String, CodingKey { case windows, timeZone = "time_zone" }

    /// One window, read. It belongs to the day it starts on, and can go on
    /// past midnight.
    public struct Window: Equatable, Sendable {
        /// As `Calendar` numbers them: 1 is Sunday.
        public var days: Set<Int>
        /// Minutes since midnight. An end at or before the start is the next day's.
        public var start: Int
        public var end: Int

        static let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

        public init(_ text: String) throws {
            func refuse() -> ReleaseError {
                ReleaseError(
                    "'\(text)' isn't hours: write HH:MM-HH:MM, such as 22:00-06:00, with the days before it if not every day, "
                        + "such as 'sat,sun 00:00-24:00'")
            }
            let parts = text.lowercased().split(separator: " ").map(String.init)
            guard (1...2).contains(parts.count), let hours = parts.last else { throw refuse() }
            if parts.count == 2 {
                let named = parts[0].split(separator: ",", omittingEmptySubsequences: false).map { Self.names.firstIndex(of: String($0)) }
                guard named.allSatisfy({ $0 != nil }) else { throw refuse() }
                days = Set(named.compactMap { $0 }.map { $0 + 1 })
            } else {
                days = Set(1...7)
            }
            let ends = hours.split(separator: "-", omittingEmptySubsequences: false).map { Self.minutes(String($0)) }
            guard ends.count == 2, let start = ends[0], let end = ends[1], start != end, start < 24 * 60 else { throw refuse() }
            self.start = start
            self.end = end
        }

        private static func minutes(_ text: String) -> Int? {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  let hour = Int(parts[0]), let minute = Int(parts[1]), minute < 60, hour < 24 || (hour == 24 && minute == 0)
            else { return nil }
            return hour * 60 + minute
        }

        func holds(weekday: Int, minute: Int) -> Bool {
            if end > start { return days.contains(weekday) && (start..<end).contains(minute) }
            let before = weekday == 1 ? 7 : weekday - 1
            return (days.contains(weekday) && minute >= start) || (days.contains(before) && minute < end)
        }
    }

    /// Why nothing may be tagged at `now`; nil when it may. Hours that can't be
    /// read allow nothing.
    public func lock(at now: Date) -> String? {
        guard let zone = TimeZone(identifier: timeZone) else { return "The hours it mustn't be tagged in can't be read: \(timeZone)" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let at = calendar.dateComponents([.weekday, .hour, .minute], from: now)
        for text in windows {
            guard let window = try? Window(text), let weekday = at.weekday, let hour = at.hour, let minute = at.minute else {
                return "The hours it mustn't be tagged in can't be read: \(text)"
            }
            if window.holds(weekday: weekday, minute: hour * 60 + minute) {
                return "The plan allows no tag now: \(text) (\(timeZone))"
            }
        }
        return nil
    }
}
