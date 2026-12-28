import Foundation
import Testing
@testable import CrowCore

/// Trial flags (crow#1810): the registry, the stored state, and the one read
/// path, `ExperimentFlags.isOn`.
@Suite("Trial flags (crow#1810)")
struct ExperimentFlagsTests {
    let sample = ExperimentRegistry.testSample
    let global = ExperimentRegistry.testGlobalSample
    let t0 = Date(timeIntervalSince1970: 1_797_000_000)  // whole seconds
    let day: TimeInterval = 86_400

    func config(_ entries: [String: ExperimentState] = [:]) -> AppConfig {
        AppConfig(experiments: entries)
    }

    // MARK: Registry

    @Test func everyRegisteredSpecIsCompleteAndKeysAreUnique() {
        let problems = ExperimentRegistry.problems(in: ExperimentRegistry.all + ExperimentRegistry.testSpecs)
        #expect(problems.isEmpty, "\(problems)")
    }

    @Test func theTestSampleIsNeverShipped() {
        for spec in ExperimentRegistry.testSpecs {
            #expect(!ExperimentRegistry.all.contains(spec), "\(spec.key) is test-only")
        }
        #expect(ExperimentRegistry.testSample.scope == .perSession)
        #expect(ExperimentRegistry.testGlobalSample.scope == .global)
    }

    /// crow#1984: the trials that ended on 2026-12-26 are gone from the
    /// registry, and state a config still holds for them is ignored.
    @Test func removedTrialsAreUnknownAndTheirStateIsIgnored() throws {
        let json = #"{"experiments":{"threads.settle":{"enabled":true},"threads.groups":{"enabled":true},"skills.catchUp":{"enabled":true}}}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        for key in ["threads.settle", "threads.groups", "skills.catchUp"] {
            #expect(ExperimentRegistry.spec(key) == nil)
            #expect(config.experiments[key]?.enabled == true, "kept in the file, read by nothing")
        }
    }

    /// crow#1986: the kept trials are permanent, so their keys are gone too.
    /// State a config still holds for them, and the `threads` block that held
    /// the auto-adopt switch, are ignored, whichever way they were set.
    @Test func keptTrialsAreUnknownAndTheirStateIsIgnored() throws {
        let keys = ["inbox", "idlePark", "snooze", "lineage", "children", "quickSpawn"].map { "threads.\($0)" }
        let states = keys.map { "\"\($0)\":{\"enabled\":false,\"verdict\":\"kill\"}" }.joined(separator: ",")
        let json = "{\"chatView\":{\"enabled\":true},\"experiments\":{\(states)},\"threads\":{\"children\":{\"autoAdopt\":true}}}"
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.chatView.enabled, "the rest of the config still loads")
        #expect(!ExperimentRegistry.all.contains { $0.key.hasPrefix("threads.") })
        for key in keys { #expect(ExperimentRegistry.spec(key) == nil, "\(key)") }
        let written = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        #expect(!written.contains("autoAdopt"), "the next save drops the switch")
    }

    @Test func problemsCatchAnIncompleteOrDuplicateSpec() {
        let blank = ExperimentSpec(key: "a.b", summary: " ", owner: "", metric: "", scope: .global, issue: 0)
        let badKey = ExperimentSpec(key: "nodots", summary: "s", owner: "@me", metric: "m", scope: .global, issue: 1)
        let problems = ExperimentRegistry.problems(in: [blank, badKey, sample, sample])
        #expect(problems.contains("a.b: no summary"))
        #expect(problems.contains("a.b: no owner"))
        #expect(problems.contains("a.b: no metric"))
        #expect(problems.contains("a.b: no issue"))
        #expect(problems.contains { $0.hasPrefix("nodots: the key must be dotted words") })
        #expect(problems.contains("nodots: the owner is a bare GitHub handle, without @"))
        #expect(problems.contains("sample.trial: the key is registered twice"))
    }

    @Test func keysAreDottedWords() {
        for good in ["ci.fullChip", "session.autonomy", "machines.identity2", "a.b.c"] {
            #expect(ExperimentRegistry.isValidKey(good), "\(good)")
        }
        for bad in ["", "threads", "threads.", ".idle", "threads..idle", "threads.idle-park", "1x.y", "a b.c"] {
            #expect(!ExperimentRegistry.isValidKey(bad), "\(bad)")
        }
    }

    @Test func anUnknownKeyIsRefusedWithTheKnownKeys() throws {
        #expect(try ExperimentFlags.spec("sample.trial", in: ExperimentRegistry.testSpecs) == sample)
        #expect(throws: ExperimentChangeError.unknownKey("sample.trail", known: ["sample.trial", "sample.globalTrial"])) {
            try ExperimentFlags.spec("sample.trail", in: ExperimentRegistry.testSpecs)
        }
        let message = ExperimentChangeError.unknownKey("x.y", known: ["b.b", "a.a"]).errorDescription ?? ""
        #expect(message == "Unknown flag 'x.y'. Known flags: a.a, b.b.")
        let none = ExperimentChangeError.unknownKey("x.y", known: []).errorDescription ?? ""
        #expect(none.contains("registers no trial flags yet"))
    }

    // MARK: Stored state

    @Test func theBlockRoundTripsWithISODates() throws {
        var cfg = config()
        try ExperimentFlags.startTrial(sample, days: 3, now: t0, in: &cfg)
        try ExperimentFlags.recordVerdict(.keep, on: sample, by: "Ada", note: "moved the metric", now: t0 + day, in: &cfg)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(cfg)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains(#""startedAt":"2026-12-11T14:40:00Z""#), "dates are ISO strings on disk: \(json)")
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.experiments == cfg.experiments)
        #expect(decoded == cfg)
    }

    @Test func anAbsentBlockIsEveryFlagOff() throws {
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(decoded.experiments.isEmpty)
        #expect(!ExperimentFlags.isOn(sample, in: decoded))
        #expect(ExperimentFlags.status(of: sample, in: decoded, sessions: [], now: t0).phase == .off)
    }

    @Test(arguments: [
        #""experiments": true"#,
        #""experiments": "on""#,
        #""experiments": ["sample.trial"]"#,
        #""experiments": {"sample.trial": "on"}"#,
        #""experiments": {"sample.trial": {"enabled": "yes", "startedAt": 12}}"#,
        #""experiments": {"sample.trial": {"enabled": true, "verdict": "maybe"}, "other.flag": 3}"#,
    ])
    func aMalformedBlockReadsAsOffAndNeverFailsTheConfig(block: String) throws {
        let json = #"{"chatView": {"enabled": true}, "#.appending(block).appending("}")
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(decoded.chatView.enabled, "the rest of the config still loads")
        let isOn = ExperimentFlags.isOn(sample, in: decoded)
        if block.contains(#""enabled": true"#) {
            // A wrong-typed verdict is dropped, so the trial itself still reads.
            #expect(isOn)
            #expect(decoded.experiments["sample.trial"]?.verdict == nil)
        } else {
            #expect(!isOn)
        }
    }

    @Test func aHandWrittenStartGetsTheDefaultLength() throws {
        let json = #"{"experiments": {"sample.trial": {"enabled": true, "startedAt": "2026-12-01T00:00:00Z"}}}"#
        let state = try #require(try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8)).experiments["sample.trial"])
        #expect(state.expiresAt == ExperimentFlags.parseISO("2026-12-08T00:00:00Z"))
    }

    // MARK: Session overrides

    @Test func aSessionWrittenBeforeOverridesDecodesWithNone() throws {
        let json = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0}"#
        let legacy = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        #expect(legacy.experimentOverrides == nil)

        let wrong = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0,"experimentOverrides":"on"}"#
        #expect(try JSONDecoder().decode(Session.self, from: Data(wrong.utf8)).experimentOverrides == nil)

        var session = Session(name: "s")
        session.setExperimentOverride("sample.trial", true)
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(decoded.experimentOverrides == ["sample.trial": true])
    }

    @Test func clearingTheLastOverrideLeavesNil() {
        var session = Session(name: "s")
        let first = session.setExperimentOverride("sample.trial", false)
        let again = session.setExperimentOverride("sample.trial", false)
        let cleared = session.setExperimentOverride("sample.trial", nil)
        #expect(first)
        #expect(!again, "no change")
        #expect(cleared)
        #expect(session.experimentOverrides == nil)
    }

    // MARK: isOn

    @Test func theSessionOverrideComesFirstThenTheGlobalState() throws {
        var cfg = config()
        var on = Session(name: "on")
        on.setExperimentOverride(sample.key, true)
        var off = Session(name: "off")
        off.setExperimentOverride(sample.key, false)
        let plain = Session(name: "plain")

        // Global off: only the session turned on sees it.
        #expect(ExperimentFlags.isOn(sample, session: on, in: cfg))
        #expect(!ExperimentFlags.isOn(sample, session: off, in: cfg))
        #expect(!ExperimentFlags.isOn(sample, session: plain, in: cfg))
        #expect(!ExperimentFlags.isOn(sample, in: cfg))

        // Global on: only the session turned off misses it.
        try ExperimentFlags.startTrial(sample, now: Date(), in: &cfg)
        #expect(ExperimentFlags.isOn(sample, session: on, in: cfg))
        #expect(!ExperimentFlags.isOn(sample, session: off, in: cfg))
        #expect(ExperimentFlags.isOn(sample, session: plain, in: cfg))
        #expect(ExperimentFlags.isOn(sample, in: cfg))
    }

    @Test func aGlobalFlagIgnoresSessionOverrides() throws {
        var cfg = config()
        var session = Session(name: "s")
        session.setExperimentOverride(global.key, true)
        #expect(!ExperimentFlags.isOn(global, session: session, in: cfg))
        try ExperimentFlags.startTrial(global, now: Date(), in: &cfg)
        session.setExperimentOverride(global.key, false)
        #expect(ExperimentFlags.isOn(global, session: session, in: cfg))
        #expect(throws: ExperimentChangeError.notPerSession(global.key)) {
            try ExperimentFlags.validateOverride(global, on: true, in: cfg)
        }
    }

    @Test func aKilledFlagIsOffEverywhere() throws {
        var cfg = config()
        try ExperimentFlags.startTrial(sample, now: t0, in: &cfg)
        try ExperimentFlags.recordVerdict(.kill, on: sample, by: nil, note: nil, now: t0, in: &cfg)
        var session = Session(name: "s")
        session.setExperimentOverride(sample.key, true)
        #expect(!ExperimentFlags.isOn(sample, in: cfg))
        #expect(!ExperimentFlags.isOn(sample, session: session, in: cfg), "an override can't revive a killed flag")
        #expect(cfg.experiments[sample.key]?.enabled == false)
        #expect(ExperimentFlags.status(of: sample, in: cfg, sessions: [], now: t0).phase == .killed)
        #expect(throws: ExperimentChangeError.killed(sample.key)) {
            try ExperimentFlags.validateOverride(sample, on: true, in: cfg)
        }
        // Turning it off in a session is still allowed: it is off anyway.
        try ExperimentFlags.validateOverride(sample, on: false, in: cfg)
    }

    @Test func aHandEditedKillWinsOverEnabled() {
        let cfg = config([sample.key: ExperimentState(enabled: true, startedAt: t0, verdict: .kill)])
        #expect(!ExperimentFlags.isOn(sample, in: cfg))
    }

    @Test func pastExpiryWithNoVerdictStaysOnAndNeedsAVerdict() throws {
        var cfg = config()
        try ExperimentFlags.startTrial(sample, days: 1, now: Date().addingTimeInterval(-2 * day), in: &cfg)
        #expect(ExperimentFlags.isOn(sample, in: cfg), "expiry never turns a flag off")
        let status = ExperimentFlags.status(of: sample, in: cfg, sessions: [], now: Date())
        #expect(status.phase == .needsVerdict)
        #expect(status.phase.rawValue == "needs_verdict")
        #expect(status.daysLeft == 0)
        #expect(status.waiting)
        #expect(!status.expiringSoon, "past expiry is needs_verdict, not expiring soon")
    }

    @Test func keepLeavesItOn() throws {
        var cfg = config()
        try ExperimentFlags.startTrial(sample, now: t0, in: &cfg)
        try ExperimentFlags.recordVerdict(.keep, on: sample, by: " Ada ", note: "  ", now: t0 + day, in: &cfg)
        #expect(ExperimentFlags.isOn(sample, in: cfg))
        let state = try #require(cfg.experiments[sample.key])
        #expect(state.verdict == .keep)
        #expect(state.verdictBy == "Ada")
        #expect(state.note == nil, "a blank note is no note")
        #expect(state.verdictAt == t0 + day)
        #expect(state.startedAt == t0, "the trial it judged is kept")
        let status = ExperimentFlags.status(of: sample, in: cfg, sessions: [], now: t0 + 10 * day)
        #expect(status.phase == .kept)
        #expect(status.daysLeft == nil)
        #expect(!status.waiting)
    }

    // MARK: Changes

    @Test func aTrialRunsOneToThirtyDays() throws {
        var cfg = config()
        for days in [0, -1, 31] {
            #expect(throws: ExperimentChangeError.daysOutOfRange(days)) {
                try ExperimentFlags.startTrial(sample, days: days, now: t0, in: &cfg)
            }
        }
        #expect(cfg.experiments.isEmpty)
        try ExperimentFlags.startTrial(sample, days: 30, now: t0.addingTimeInterval(0.75), in: &cfg)
        let state = try #require(cfg.experiments[sample.key])
        #expect(state.startedAt == t0, "trials start on a whole second")
        #expect(state.expiresAt == t0 + 30 * day)
        try ExperimentFlags.startTrial(sample, now: t0, in: &cfg)
        #expect(cfg.experiments[sample.key]?.expiresAt == t0 + 7 * day, "7 days by default")
    }

    @Test func restartingOrTurningOffEndsTheTrialButKeepsItsVerdict() throws {
        var cfg = config()
        try ExperimentFlags.startTrial(sample, now: t0, in: &cfg)
        try ExperimentFlags.recordVerdict(.kill, on: sample, by: "Ada", note: "no", now: t0 + 60, in: &cfg)
        let killed = ExperimentPastVerdict(
            startedAt: t0, expiresAt: t0 + 7 * day, verdict: .kill, verdictAt: t0 + 60, verdictBy: "Ada", note: "no")

        // A new trial starts clean, and the kill waits in earlierVerdicts.
        try ExperimentFlags.startTrial(sample, now: t0 + day, in: &cfg)
        #expect(cfg.experiments[sample.key] == ExperimentState(
            enabled: true, startedAt: t0 + day, expiresAt: t0 + 8 * day, earlierVerdicts: [killed]))
        #expect(ExperimentFlags.isOn(sample, in: cfg), "an earlier kill never turns the new trial off")

        // Keep it, then turn it off: both verdicts stay, oldest first.
        try ExperimentFlags.recordVerdict(.keep, on: sample, by: nil, note: nil, now: t0 + 2 * day, in: &cfg)
        ExperimentFlags.turnOff(sample, in: &cfg)
        let kept = ExperimentPastVerdict(startedAt: t0 + day, expiresAt: t0 + 8 * day, verdict: .keep, verdictAt: t0 + 2 * day)
        #expect(cfg.experiments[sample.key] == ExperimentState(earlierVerdicts: [killed, kept]))
        let status = ExperimentFlags.status(of: sample, in: cfg, sessions: [], now: t0)
        #expect(status.phase == .off)
        #expect(status.state.expiresAt == nil, "expires_at is null while off")

        // Off again, or a trial with no verdict ended: nothing more to keep.
        ExperimentFlags.turnOff(sample, in: &cfg)
        try ExperimentFlags.startTrial(sample, now: t0 + 3 * day, in: &cfg)
        try ExperimentFlags.startTrial(sample, now: t0 + 4 * day, in: &cfg)
        #expect(cfg.experiments[sample.key]?.earlierVerdicts == [killed, kept])
    }

    @Test func earlierVerdictsKeepTheNewestTwenty() throws {
        var cfg = config()
        for n in 0..<(ExperimentFlags.earlierVerdictLimit + 3) {
            try ExperimentFlags.startTrial(sample, now: t0 + Double(n) * day, in: &cfg)
            try ExperimentFlags.recordVerdict(.keep, on: sample, by: nil, note: "\(n)", now: t0 + Double(n) * day + 60, in: &cfg)
        }
        ExperimentFlags.turnOff(sample, in: &cfg)
        let earlier = try #require(cfg.experiments[sample.key]?.earlierVerdicts)
        #expect(earlier.count == ExperimentFlags.earlierVerdictLimit)
        #expect(earlier.first?.note == "3", "the oldest go first")
        #expect(earlier.last?.note == "22")
    }

    @Test func aRestartNeverReusesAnEarlierTrialsStart() throws {
        // The start is the Decision's external id: a restart in the same
        // second as a judged trial (or with the clock set back) moves past it.
        var cfg = config()
        try ExperimentFlags.startTrial(sample, now: t0, in: &cfg)
        try ExperimentFlags.recordVerdict(.kill, on: sample, by: nil, note: nil, now: t0, in: &cfg)
        try ExperimentFlags.startTrial(sample, now: t0 + 0.4, in: &cfg)
        #expect(cfg.experiments[sample.key]?.startedAt == t0 + 1)
        #expect(cfg.experiments[sample.key]?.earlierVerdicts.map(\.startedAt) == [t0])
    }

    @Test func earlierVerdictsRoundTripAndABadEntryIsDropped() throws {
        var cfg = config()
        try ExperimentFlags.startTrial(sample, now: t0, in: &cfg)
        try ExperimentFlags.recordVerdict(.kill, on: sample, by: "Ada", note: "no", now: t0 + 60, in: &cfg)
        ExperimentFlags.turnOff(sample, in: &cfg)
        let data = try JSONEncoder().encode(cfg)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains(#""earlierVerdicts":[{"#), "\(json)")
        #expect(try JSONDecoder().decode(AppConfig.self, from: data).experiments == cfg.experiments)

        let hand = #"""
        {"experiments": {"sample.trial": {"enabled": false, "earlierVerdicts": [
          {"startedAt": "2026-12-01T00:00:00Z", "verdict": "keep", "verdictAt": "2026-12-08T00:00:00Z"},
          {"startedAt": "2026-12-09T00:00:00Z", "verdict": "maybe", "verdictAt": "2026-12-10T00:00:00Z"},
          {"verdict": "kill", "verdictAt": "2026-12-10T00:00:00Z"},
          7,
          {"startedAt": "2026-12-11T00:00:00Z", "verdict": "kill", "verdictAt": "2026-12-12T00:00:00Z", "note": "  "}
        ]}, "other.flag": {"enabled": true, "earlierVerdicts": "none"}}}
        """#
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(hand.utf8)).experiments
        let earlier = try #require(decoded["sample.trial"]?.earlierVerdicts)
        #expect(earlier.map(\.verdict) == [.keep, .kill], "entries with no start or verdict are dropped")
        #expect(earlier.last?.note == nil)
        #expect(decoded["other.flag"]?.enabled == true, "a bad list reads as none, and the flag still reads")
        #expect(decoded["other.flag"]?.earlierVerdicts == [])
    }

    @Test func aVerdictNeedsATrial() {
        var cfg = config()
        #expect(throws: ExperimentChangeError.noTrial(sample.key)) {
            try ExperimentFlags.recordVerdict(.keep, on: sample, by: nil, note: nil, now: t0, in: &cfg)
        }
        ExperimentFlags.turnOff(sample, in: &cfg)
        #expect(throws: ExperimentChangeError.noTrial(sample.key)) {
            try ExperimentFlags.recordVerdict(.kill, on: sample, by: nil, note: nil, now: t0, in: &cfg)
        }
    }

    // MARK: Status

    @Test func daysLeftRoundsUpAndExpiringSoonIsTwoDays() throws {
        var cfg = config()
        try ExperimentFlags.startTrial(sample, now: t0, in: &cfg)
        func status(after elapsed: TimeInterval) -> ExperimentFlags.Status {
            ExperimentFlags.status(of: sample, in: cfg, sessions: [], now: t0 + elapsed)
        }
        #expect(status(after: 0).daysLeft == 7)
        #expect(!status(after: 0).waiting)
        #expect(status(after: 4.5 * day).daysLeft == 3)
        #expect(!status(after: 4.5 * day).expiringSoon)
        #expect(status(after: 5 * day).expiringSoon, "two days left")
        #expect(status(after: 5 * day).daysLeft == 2)
        #expect(status(after: 6.9 * day).waiting)
        #expect(status(after: 6.9 * day).phase == .on)
        #expect(status(after: 6.9 * day).daysLeft == 1)
        #expect(status(after: 7 * day).phase == .needsVerdict)
    }

    @Test func statusListsPerSessionOverridesOnly() throws {
        var a = Session(name: "a")
        a.setExperimentOverride(sample.key, true)
        a.setExperimentOverride(global.key, true)
        var b = Session(name: "b")
        b.setExperimentOverride(sample.key, false)
        let sessions = [a, b, Session(name: "c")]
        let perSession = ExperimentFlags.status(of: sample, in: config(), sessions: sessions, now: t0)
        #expect(perSession.overrides == [
            .init(sessionID: a.id, sessionName: "a", on: true),
            .init(sessionID: b.id, sessionName: "b", on: false),
        ])
        #expect(ExperimentFlags.status(of: global, in: config(), sessions: sessions, now: t0).overrides.isEmpty)
    }

    @Test func isoDatesAreWholeSecondsInUTC() throws {
        #expect(ExperimentFlags.isoString(t0) == "2026-12-11T14:40:00Z")
        #expect(ExperimentFlags.parseISO("2026-12-11T14:40:00Z") == t0)
        #expect(ExperimentFlags.parseISO("2026-12-11T14:40:00.000Z") == t0)
        #expect(ExperimentFlags.parseISO("yesterday") == nil)
    }
}
