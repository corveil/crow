import Foundation

/// A trial's verdict (crow#1810). Either one means a follow-up that deletes
/// the flag: by making the behavior the default (`keep`) or by removing its
/// code (`kill`).
public enum ExperimentVerdict: String, Codable, Sendable, CaseIterable {
    /// Leave it on.
    case keep
    /// Turn it off.
    case kill
}

/// Where a trial flag stands, as `crow flag list` prints it (crow#1810).
public enum ExperimentPhase: String, Sendable, CaseIterable {
    /// Never started, or turned off before a verdict.
    case off
    /// A trial is running and hasn't expired.
    case on
    /// The trial passed its expiry with no verdict. It stays on: expiry
    /// never changes behavior under anyone. It waits on its owner.
    case needsVerdict = "needs_verdict"
    /// The verdict was keep. On.
    case kept
    /// The verdict was kill. Off, for every session.
    case killed
}

/// One trial flag's stored state, `AppConfig.experiments[key]` (crow#1810).
///
/// Dates are written as ISO 8601 strings, whatever the encoder's date
/// strategy, so `config.json` stays readable by hand and by the skills.
/// Decoding is tolerant: a wrong-typed field reads as unset, so a bad entry
/// reads as off rather than failing the config.
public struct ExperimentState: Codable, Sendable, Equatable {
    /// The global switch. `kill` sets it false; `keep` leaves it true.
    public var enabled: Bool
    /// When the current trial started. Nil while off.
    public var startedAt: Date?
    /// When the current trial expires: `startedAt` plus its days (7 unless
    /// `crow flag on --days` said otherwise). Nil while off.
    public var expiresAt: Date?
    public var verdict: ExperimentVerdict?
    public var verdictAt: Date?
    /// Who gave the verdict, as a display name.
    public var verdictBy: String?
    /// Why, in the words of whoever gave the verdict.
    public var note: String?
    /// The verdicts given on earlier trials, oldest first: a new trial or
    /// `crow flag off` moves the current verdict here instead of dropping it,
    /// so /crow-record-decisions still records it as a Corveil Decision even
    /// when the flag changed before the control room's next run. At most
    /// ``ExperimentFlags/earlierVerdictLimit``; the oldest goes first. They
    /// never change whether the flag is on.
    public var earlierVerdicts: [ExperimentPastVerdict]

    public init(
        enabled: Bool = false, startedAt: Date? = nil, expiresAt: Date? = nil,
        verdict: ExperimentVerdict? = nil, verdictAt: Date? = nil, verdictBy: String? = nil,
        note: String? = nil, earlierVerdicts: [ExperimentPastVerdict] = []
    ) {
        self.enabled = enabled
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.verdict = verdict
        self.verdictAt = verdictAt
        self.verdictBy = verdictBy
        self.note = note
        self.earlierVerdicts = earlierVerdicts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        startedAt = ExperimentCoding.date(c, .startedAt)
        // A hand-written trial with a start and no expiry gets the default length.
        expiresAt = ExperimentCoding.date(c, .expiresAt)
            ?? startedAt.map { $0.addingTimeInterval(ExperimentFlags.day * Double(ExperimentFlags.defaultDays)) }
        verdict = ExperimentCoding.verdict(c, .verdict)
        verdictAt = ExperimentCoding.date(c, .verdictAt)
        verdictBy = ExperimentCoding.text(c, .verdictBy)
        note = ExperimentCoding.text(c, .note)
        earlierVerdicts = ExperimentCoding.pastVerdicts(c, .earlierVerdicts)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(startedAt.map(ExperimentFlags.isoString), forKey: .startedAt)
        try c.encodeIfPresent(expiresAt.map(ExperimentFlags.isoString), forKey: .expiresAt)
        try c.encodeIfPresent(verdict?.rawValue, forKey: .verdict)
        try c.encodeIfPresent(verdictAt.map(ExperimentFlags.isoString), forKey: .verdictAt)
        try c.encodeIfPresent(verdictBy, forKey: .verdictBy)
        try c.encodeIfPresent(note, forKey: .note)
        if !earlierVerdicts.isEmpty { try c.encode(earlierVerdicts, forKey: .earlierVerdicts) }
    }

    enum CodingKeys: String, CodingKey {
        case enabled, startedAt, expiresAt, verdict, verdictAt, verdictBy, note, earlierVerdicts
    }

    /// Where this state stands at `now`. A verdict wins over `enabled`, so a
    /// hand-edited `kill` with `enabled: true` still reads as killed.
    public func phase(at now: Date) -> ExperimentPhase {
        switch verdict {
        case .kill?: return .killed
        case .keep?: return .kept
        case nil:
            guard enabled else { return .off }
            if let expiresAt, now >= expiresAt { return .needsVerdict }
            return .on
        }
    }

    /// Decode `AppConfig.experiments` tolerantly: a block that isn't an object
    /// reads as empty, and an entry that isn't an object is dropped. Either
    /// way the flags involved read as off.
    static func decodeMap<K: CodingKey>(
        from container: KeyedDecodingContainer<K>, forKey key: K
    ) -> [String: ExperimentState] {
        guard let map = try? container.nestedContainer(keyedBy: AnyExperimentKey.self, forKey: key) else {
            return [:]
        }
        var result: [String: ExperimentState] = [:]
        for entry in map.allKeys {
            if let state = try? map.decode(ExperimentState.self, forKey: entry) {
                result[entry.stringValue] = state
            }
        }
        return result
    }
}

/// A verdict given on an earlier trial of a flag, kept in
/// ``ExperimentState/earlierVerdicts`` after a new trial or `crow flag off`
/// replaced that trial (crow#1810). It has everything the Corveil Decision
/// needs; its trial's `startedAt` keeps the Decision's external id.
public struct ExperimentPastVerdict: Codable, Sendable, Equatable {
    public var startedAt: Date
    public var expiresAt: Date?
    public var verdict: ExperimentVerdict
    public var verdictAt: Date
    public var verdictBy: String?
    public var note: String?

    public init(
        startedAt: Date, expiresAt: Date? = nil, verdict: ExperimentVerdict, verdictAt: Date,
        verdictBy: String? = nil, note: String? = nil
    ) {
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.verdict = verdict
        self.verdictAt = verdictAt
        self.verdictBy = verdictBy
        self.note = note
    }

    /// The verdict `state` holds on its current trial, if it has one.
    init?(of state: ExperimentState) {
        guard let startedAt = state.startedAt, let verdict = state.verdict, let verdictAt = state.verdictAt
        else { return nil }
        self.init(
            startedAt: startedAt, expiresAt: state.expiresAt, verdict: verdict, verdictAt: verdictAt,
            verdictBy: state.verdictBy, note: state.note)
    }

    /// Tolerant like ``ExperimentState``, but an entry with no trial start,
    /// verdict or verdict time can't become a Decision, so it fails and
    /// ``ExperimentState`` drops it.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let startedAt = ExperimentCoding.date(c, .startedAt),
              let verdict = ExperimentCoding.verdict(c, .verdict),
              let verdictAt = ExperimentCoding.date(c, .verdictAt)
        else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "an earlier verdict needs startedAt, verdict and verdictAt"))
        }
        self.init(
            startedAt: startedAt, expiresAt: ExperimentCoding.date(c, .expiresAt), verdict: verdict,
            verdictAt: verdictAt, verdictBy: ExperimentCoding.text(c, .verdictBy), note: ExperimentCoding.text(c, .note))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ExperimentFlags.isoString(startedAt), forKey: .startedAt)
        try c.encodeIfPresent(expiresAt.map(ExperimentFlags.isoString), forKey: .expiresAt)
        try c.encode(verdict.rawValue, forKey: .verdict)
        try c.encode(ExperimentFlags.isoString(verdictAt), forKey: .verdictAt)
        try c.encodeIfPresent(verdictBy, forKey: .verdictBy)
        try c.encodeIfPresent(note, forKey: .note)
    }

    enum CodingKeys: String, CodingKey { case startedAt, expiresAt, verdict, verdictAt, verdictBy, note }
}

/// The tolerant field readers ``ExperimentState`` and
/// ``ExperimentPastVerdict`` share: a wrong-typed field reads as unset.
private enum ExperimentCoding {
    /// An ISO 8601 string, or a number of seconds since 2001 (`JSONEncoder`'s
    /// default date form). Anything else reads as unset.
    static func date<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Date? {
        if let raw = (try? c.decodeIfPresent(String.self, forKey: key)).flatMap({ $0 }) {
            return ExperimentFlags.parseISO(raw)
        }
        if let seconds = (try? c.decodeIfPresent(Double.self, forKey: key)).flatMap({ $0 }), seconds.isFinite {
            return Date(timeIntervalSinceReferenceDate: seconds)
        }
        return nil
    }

    static func text<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> String? {
        guard let raw = (try? c.decodeIfPresent(String.self, forKey: key)).flatMap({ $0 }) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func verdict<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> ExperimentVerdict? {
        (try? c.decodeIfPresent(String.self, forKey: key)).flatMap { $0 }.flatMap(ExperimentVerdict.init(rawValue:))
    }

    /// An array of earlier verdicts, dropping each entry that doesn't decode.
    /// Anything but an array reads as none.
    static func pastVerdicts<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> [ExperimentPastVerdict] {
        guard var list = try? c.nestedUnkeyedContainer(forKey: key) else { return [] }
        var result: [ExperimentPastVerdict] = []
        while !list.isAtEnd {
            if let past = try? list.decode(ExperimentPastVerdict.self) {
                result.append(past)
            } else if (try? list.decode(Skip.self)) == nil {
                break
            }
        }
        return result
    }

    /// Decodes any value, so a bad array entry can be stepped over.
    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }
}

private struct AnyExperimentKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Why a `crow flag` change was refused (crow#1810).
public enum ExperimentChangeError: Error, Equatable, LocalizedError, Sendable {
    case unknownKey(String, known: [String])
    case daysOutOfRange(Int)
    /// A per-session override for a global flag.
    case notPerSession(String)
    /// A verdict for a flag that has no trial to judge.
    case noTrial(String)
    /// A per-session override on for a killed flag.
    case killed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownKey(let key, let known):
            guard !known.isEmpty else {
                return "Unknown flag '\(key)': this build of Crow registers no trial flags yet."
            }
            return "Unknown flag '\(key)'. Known flags: \(known.sorted().joined(separator: ", "))."
        case .daysOutOfRange(let days):
            return "A trial runs \(ExperimentFlags.dayRange.lowerBound) to \(ExperimentFlags.dayRange.upperBound) days (got \(days))."
        case .notPerSession(let key):
            return "'\(key)' is a global flag: it has no per-session override. Leave out --session."
        case .noTrial(let key):
            return "'\(key)' has no trial to judge: start one with crow flag on \(key)."
        case .killed(let key):
            return "'\(key)' was killed, so it is off in every session. Start a new trial with crow flag on \(key)."
        }
    }
}

/// The one read path for trial flags, and the rules that change them
/// (crow#1810). Pure: the caller passes the config (and session) it read, so
/// a gate and its test see the same thing.
public enum ExperimentFlags {
    /// A trial's length unless `crow flag on --days` says otherwise.
    public static let defaultDays = 7
    /// The lengths `crow flag on --days` accepts.
    public static let dayRange = 1...30
    /// How close to expiry a running trial starts to wait on its owner.
    public static let expiringSoonWindow: TimeInterval = 2 * day
    static let day: TimeInterval = 24 * 60 * 60

    /// Whether `spec` is on, for `session` when given.
    ///
    /// In order: a killed flag is off, for every session. Otherwise, for a
    /// ``ExperimentScope/perSession`` flag, the session's override when it has
    /// one. Otherwise the global state: on while a trial runs, past its expiry
    /// with no verdict (it never turns itself off), and once kept.
    public static func isOn(_ spec: ExperimentSpec, session: Session? = nil, in config: AppConfig) -> Bool {
        // Phases that are on or off don't depend on the time, only
        // `needsVerdict` vs `on` does, and both are on.
        let phase = config.experiments[spec.key]?.phase(at: Date()) ?? .off
        if phase == .killed { return false }
        if spec.scope == .perSession, let override = session?.experimentOverrides?[spec.key] {
            return override
        }
        return phase == .on || phase == .needsVerdict || phase == .kept
    }

    /// How many earlier verdicts a flag keeps in
    /// ``ExperimentState/earlierVerdicts``. A flag gets a new trial at most
    /// every few days, so the oldest one dropped was recorded long before.
    public static let earlierVerdictLimit = 20

    /// Start (or restart) a trial of `spec`: on, from `now`, for `days`. A
    /// restart is a new trial: the current verdict, if any, moves to
    /// ``ExperimentState/earlierVerdicts`` so it can still be recorded.
    public static func startTrial(
        _ spec: ExperimentSpec, days: Int = defaultDays, now: Date, in config: inout AppConfig
    ) throws {
        guard dayRange.contains(days) else { throw ExperimentChangeError.daysOutOfRange(days) }
        let earlier = earlierVerdicts(keeping: config.experiments[spec.key])
        var start = wholeSecond(now)
        // A trial's start is its Decision's external id, so a new one never
        // reuses an earlier trial's (a restart in the same second, a clock
        // set back).
        if let latest = earlier.map(\.startedAt).max(), start <= latest { start = latest.addingTimeInterval(1) }
        config.experiments[spec.key] = ExperimentState(
            enabled: true, startedAt: start, expiresAt: start.addingTimeInterval(day * Double(days)),
            earlierVerdicts: earlier)
    }

    /// Turn `spec` off globally and end its trial, so `crow flag list` shows
    /// plain `off`. A verdict already given moves to
    /// ``ExperimentState/earlierVerdicts``, so it can still be recorded.
    public static func turnOff(_ spec: ExperimentSpec, in config: inout AppConfig) {
        config.experiments[spec.key] = ExperimentState(earlierVerdicts: earlierVerdicts(keeping: config.experiments[spec.key]))
    }

    /// `state`'s earlier verdicts plus the one on its current trial, if any,
    /// oldest first and at most ``earlierVerdictLimit``.
    static func earlierVerdicts(keeping state: ExperimentState?) -> [ExperimentPastVerdict] {
        guard let state else { return [] }
        var earlier = state.earlierVerdicts
        if let current = ExperimentPastVerdict(of: state) { earlier.append(current) }
        return Array(earlier.suffix(earlierVerdictLimit))
    }

    /// Record a verdict on `spec`'s trial. `kill` also turns it off; `keep`
    /// leaves it on. A later verdict on the same trial replaces this one.
    public static func recordVerdict(
        _ verdict: ExperimentVerdict, on spec: ExperimentSpec, by: String?, note: String?, now: Date,
        in config: inout AppConfig
    ) throws {
        guard var state = config.experiments[spec.key], state.startedAt != nil else {
            throw ExperimentChangeError.noTrial(spec.key)
        }
        state.enabled = verdict == .keep
        state.verdict = verdict
        state.verdictAt = wholeSecond(now)
        state.verdictBy = by.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        state.note = note.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        config.experiments[spec.key] = state
    }

    /// Check a per-session override before it is stored: only a per-session
    /// flag has one, and a killed flag can't be turned on in a session.
    public static func validateOverride(_ spec: ExperimentSpec, on: Bool?, in config: AppConfig) throws {
        guard spec.scope == .perSession else { throw ExperimentChangeError.notPerSession(spec.key) }
        if on == true, config.experiments[spec.key]?.verdict == .kill {
            throw ExperimentChangeError.killed(spec.key)
        }
    }

    /// The registered spec for `key`, or the refusal that names the known keys.
    public static func spec(_ key: String, in specs: [ExperimentSpec]) throws -> ExperimentSpec {
        guard let spec = ExperimentRegistry.spec(key, in: specs) else {
            throw ExperimentChangeError.unknownKey(key, known: specs.map(\.key))
        }
        return spec
    }

    // MARK: - Status

    /// Everything `crow flag list` says about one flag.
    public struct Status: Sendable, Equatable {
        public let spec: ExperimentSpec
        public let state: ExperimentState
        public let phase: ExperimentPhase
        /// Whole days until expiry, rounded up, and 0 once past. Nil unless a
        /// trial is running (``ExperimentPhase/on`` or `needsVerdict`) with an
        /// expiry.
        public let daysLeft: Int?
        /// A running trial within ``expiringSoonWindow`` of its expiry.
        public let expiringSoon: Bool
        /// The sessions that override it, in the order they were listed.
        public let overrides: [Override]

        /// It waits on a person: past expiry with no verdict, or expiring soon.
        public var waiting: Bool { phase == .needsVerdict || expiringSoon }
    }

    /// One session's override of a per-session flag.
    public struct Override: Sendable, Equatable {
        public let sessionID: UUID
        public let sessionName: String
        public let on: Bool
    }

    /// The status of every flag in `specs`, in registry order.
    public static func statuses(
        _ specs: [ExperimentSpec], in config: AppConfig, sessions: [Session], now: Date
    ) -> [Status] {
        specs.map { status(of: $0, in: config, sessions: sessions, now: now) }
    }

    public static func status(
        of spec: ExperimentSpec, in config: AppConfig, sessions: [Session], now: Date
    ) -> Status {
        let state = config.experiments[spec.key] ?? ExperimentState()
        let phase = state.phase(at: now)
        var daysLeft: Int?
        var expiringSoon = false
        if phase == .on || phase == .needsVerdict, let expiresAt = state.expiresAt {
            let remaining = expiresAt.timeIntervalSince(now)
            daysLeft = max(0, Int((remaining / day).rounded(.up)))
            expiringSoon = phase == .on && remaining <= expiringSoonWindow
        }
        let overrides: [Override] = spec.scope == .perSession
            ? sessions.compactMap { session in
                session.experimentOverrides?[spec.key].map {
                    Override(sessionID: session.id, sessionName: session.name, on: $0)
                }
            }
            : []
        return Status(
            spec: spec, state: state, phase: phase, daysLeft: daysLeft, expiringSoon: expiringSoon,
            overrides: overrides)
    }

    // MARK: - Dates

    /// `2026-12-20T15:04:05Z`: UTC, whole seconds.
    public static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    /// An ISO 8601 time, with or without fractional seconds.
    public static func parseISO(_ raw: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let date = f.date(from: raw) { return date }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: raw)
    }

    /// Trials start and verdicts land on whole seconds, so the ISO form (and
    /// the Corveil external id built from it) round-trips exactly.
    static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}

extension Session {
    /// Set this session's override of the trial flag `key` (crow#1810), or
    /// clear it with nil so the session follows the global state again. The
    /// map goes back to nil once empty. Returns whether anything changed.
    @discardableResult
    public mutating func setExperimentOverride(_ key: String, _ on: Bool?) -> Bool {
        var overrides = experimentOverrides ?? [:]
        guard overrides[key] != on else { return false }
        overrides[key] = on
        experimentOverrides = overrides.isEmpty ? nil : overrides
        return true
    }
}
