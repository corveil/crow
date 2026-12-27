import Foundation
import Testing
@testable import CrowCore

/// crow#1828: snoozing a session until a time, waking it early only for an
/// event that needs the operator and happened after it was snoozed.
@Suite("Session snooze rules (crow#1828)")
struct SessionSnoozeTests {
    let snoozedAt = Date(timeIntervalSince1970: 1_797_000_000)
    var before: Date { snoozedAt.addingTimeInterval(-60) }
    var after: Date { snoozedAt.addingTimeInterval(60) }
    var now: Date { snoozedAt.addingTimeInterval(120) }
    let managerID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    func snoozed(until: Date? = nil, wakeOn: [SnoozePRWake] = []) -> Session {
        var s = Session(name: "work")
        s.snoozedUntil = until ?? snoozedAt.addingTimeInterval(3600)
        s.snoozedAt = snoozedAt
        s.snoozeWakeOn = wakeOn
        return s
    }

    // MARK: Fields

    @Test func snoozeFieldsRoundTripAndOldStoresReadEmpty() throws {
        var session = snoozed(wakeOn: [.review, .closed])
        session.lastSnoozeWakeAt = after
        session.lastSnoozeWakeReason = .failedRun
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(decoded.snoozedUntil == session.snoozedUntil)
        #expect(decoded.snoozedAt == snoozedAt)
        #expect(decoded.snoozeWakeOn == [.review, .closed])
        #expect(decoded.lastSnoozeWakeAt == after)
        #expect(decoded.lastSnoozeWakeReason == .failedRun)

        let legacy = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0}"#
        let old = try JSONDecoder().decode(Session.self, from: Data(legacy.utf8))
        #expect(old.snoozedUntil == nil && old.snoozedAt == nil && old.snoozeWakeOn.isEmpty)
        #expect(old.lastSnoozeWakeAt == nil && old.lastSnoozeWakeReason == nil)
        #expect(!old.isSnoozed)
    }

    @Test func onlyAnOpenSessionTheOperatorSnoozedWithNoEndTimeIsHeld() throws {
        var s = snoozed(until: SessionSnooze.indefiniteUntil)
        #expect(s.isHeld)
        #expect(try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(s)).isHeld, "over a restart")
        s.snoozedForIdle = true
        #expect(!s.isHeld, "Crow set it aside, for being idle")
        s.snoozedForIdle = false
        s.status = .completed
        #expect(!s.isHeld)
        #expect(!snoozed(until: after).isHeld, "until a time")
        #expect(!Session(name: "open").isHeld)
    }

    @Test func wrongTypesAndUnknownWordsDecodeTolerantly() throws {
        let wrong = #"""
            {"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0,
             "snoozedUntil":"soon","snoozedAt":true,"snoozeWakeOn":["review","later","closed"],
             "lastSnoozeWakeAt":"x","lastSnoozeWakeReason":"boredom"}
            """#
        let s = try JSONDecoder().decode(Session.self, from: Data(wrong.utf8))
        #expect(s.snoozedUntil == nil)
        #expect(s.snoozedAt == nil)
        #expect(s.snoozeWakeOn == [.review, .closed], "an unknown word is dropped, the rest kept")
        #expect(s.lastSnoozeWakeAt == nil)
        #expect(s.lastSnoozeWakeReason == nil)

        let notAList = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0,"snoozeWakeOn":"review"}"#
        #expect(try JSONDecoder().decode(Session.self, from: Data(notAList.utf8)).snoozeWakeOn.isEmpty)
    }

    @Test func wokeUnseenUntilTheSessionIsOpened() {
        var s = Session(name: "work")
        #expect(!s.snoozeWokeUnseen)
        s.lastSnoozeWakeAt = after
        #expect(s.snoozeWokeUnseen, "never opened since")
        s.lastVisitedAt = before
        #expect(s.snoozeWokeUnseen, "opened before it woke")
        s.lastVisitedAt = now
        #expect(!s.snoozeWokeUnseen, "opened after it woke")
        s.lastVisitedAt = before
        s.snoozedUntil = now.addingTimeInterval(3600)
        #expect(!s.snoozeWokeUnseen, "snoozed again")
    }

    // MARK: Refusals

    @Test func refusesThePrimaryManagerAPendingApprovalAndAPastTime() {
        let until = now.addingTimeInterval(3600)
        let manager = Session(id: managerID, name: "Manager", kind: .manager)
        #expect(SessionSnooze.refusal(manager, pendingApproval: false, until: until, now: now, primaryManagerID: managerID) != nil)

        let extra = Session(name: "Manager 2", kind: .manager)
        #expect(SessionSnooze.refusal(extra, pendingApproval: false, until: until, now: now, primaryManagerID: managerID) == nil,
                "an extra Manager can snooze")
        for kind in [SessionKind.work, .review, .job] {
            let s = Session(name: "s", kind: kind)
            #expect(SessionSnooze.refusal(s, pendingApproval: false, until: until, now: now, primaryManagerID: managerID) == nil,
                    "\(kind)")
        }

        for status in [SessionStatus.completed, .archived] {
            let done = Session(name: "done", status: status)
            #expect(SessionSnooze.refusal(done, pendingApproval: false, until: until, now: now, primaryManagerID: managerID)
                    != nil, "\(status)")
        }
        for status in [SessionStatus.active, .paused, .inReview] {
            #expect(SessionSnooze.isOpen(Session(name: "s", status: status)))
        }

        let work = Session(name: "work")
        let approval = SessionSnooze.refusal(work, pendingApproval: true, until: until, now: now, primaryManagerID: managerID)
        #expect(approval?.contains("approval") == true)
        #expect(SessionSnooze.refusal(work, pendingApproval: false, until: now, now: now, primaryManagerID: managerID) != nil)
        #expect(SessionSnooze.refusal(work, pendingApproval: false, until: SessionSnooze.indefiniteUntil, now: now,
                                      primaryManagerID: managerID) == nil)
    }

    @Test func indefinitelyIsTheLastSecondOf9999() {
        let f = ISO8601DateFormatter()
        #expect(f.string(from: SessionSnooze.indefiniteUntil) == "9999-12-31T23:59:59Z")
        #expect(SessionSnooze.isIndefinite(SessionSnooze.indefiniteUntil))
        #expect(!SessionSnooze.isIndefinite(now.addingTimeInterval(86_400 * 365 * 50)))
    }

    // MARK: Wake rules

    @Test func theTimerWakesOnlyOnceItsTimeComes() {
        let s = snoozed(until: now.addingTimeInterval(1))
        #expect(SessionSnooze.wakeReason(s, request: nil, failedRunAt: nil, previousPR: nil, currentPR: nil, now: now) == nil)
        #expect(SessionSnooze.wakeReason(s, request: nil, failedRunAt: nil, previousPR: nil, currentPR: nil,
                                         now: now.addingTimeInterval(1)) == .timer)
        let forever = snoozed(until: SessionSnooze.indefiniteUntil)
        #expect(SessionSnooze.wakeReason(forever, request: nil, failedRunAt: nil, previousPR: nil, currentPR: nil,
                                         now: now.addingTimeInterval(86_400 * 3650)) == nil)
        #expect(SessionSnooze.wakeReason(Session(name: "awake"), request: nil, failedRunAt: nil, previousPR: nil,
                                         currentPR: nil, now: .distantFuture) == nil, "not snoozed")
    }

    @Test func aNewApprovalOrQuestionWakesButAnOlderOneDoesNot() {
        let s = snoozed()
        let newApproval = SnoozeRequestSignal(isQuestion: false, since: after)
        let newQuestion = SnoozeRequestSignal(isQuestion: true, since: after)
        let oldQuestion = SnoozeRequestSignal(isQuestion: true, since: before)
        #expect(SessionSnooze.wakeReason(s, request: newApproval, failedRunAt: nil, previousPR: nil, currentPR: nil, now: now) == .approval)
        #expect(SessionSnooze.wakeReason(s, request: newQuestion, failedRunAt: nil, previousPR: nil, currentPR: nil, now: now) == .question)
        #expect(SessionSnooze.wakeReason(s, request: oldQuestion, failedRunAt: nil, previousPR: nil, currentPR: nil, now: now) == nil,
                "a question open when it was snoozed doesn't wake it")
    }

    @Test func onlyAPermissionPromptOrAQuestionIsATerminalRequest() {
        #expect(SnoozeRequestSignal(notificationType: "permission_prompt", since: after)
            == SnoozeRequestSignal(isQuestion: false, since: after))
        #expect(SnoozeRequestSignal(notificationType: "question", since: after)
            == SnoozeRequestSignal(isQuestion: true, since: after))
        // Grok passes its raw `Notification` type through (idle-at-prompt
        // included); OpenCode sets `bridge_unavailable`. Neither is a request.
        for other in ["idle_prompt", "notification", "bridge_unavailable", "usage_limit", ""] {
            #expect(SnoozeRequestSignal(notificationType: other, since: after) == nil, "\(other) isn't a request")
        }
    }

    @Test func aRunThatFailsAfterTheSnoozeWakesIt() {
        let s = snoozed()
        #expect(SessionSnooze.wakeReason(s, request: nil, failedRunAt: after, previousPR: nil, currentPR: nil, now: now) == .failedRun)
        #expect(SessionSnooze.wakeReason(s, request: nil, failedRunAt: before, previousPR: nil, currentPR: nil, now: now) == nil)
    }

    @Test func aChangeRequestWakesOnlyWithReviewPickedAndOnlyWhenNewer() {
        let pr = SnoozePRSnapshot(headSha: "a", lastChangesRequestedAt: after)
        let old = SnoozePRSnapshot(headSha: "a", lastChangesRequestedAt: before)
        #expect(SessionSnooze.wakeReason(snoozed(wakeOn: [.review]), request: nil, failedRunAt: nil,
                                         previousPR: old, currentPR: pr, now: now) == .review)
        #expect(SessionSnooze.wakeReason(snoozed(wakeOn: [.checks, .closed]), request: nil, failedRunAt: nil,
                                         previousPR: old, currentPR: pr, now: now) == nil, "review not picked")
        #expect(SessionSnooze.wakeReason(snoozed(wakeOn: [.review]), request: nil, failedRunAt: nil,
                                         previousPR: old, currentPR: old, now: now) == nil, "change request before the snooze")
        #expect(SessionSnooze.wakeReason(snoozed(wakeOn: [.review]), request: nil, failedRunAt: nil,
                                         previousPR: nil, currentPR: pr, now: now) == .review,
                "a change request needs no baseline: it carries its own time")
    }

    @Test func aSelfReviewAskingForChangesWakesOnReview() {
        let passing = SnoozePRSnapshot(headSha: "a")
        let failing = SnoozePRSnapshot(headSha: "a", selfReviewFailing: true)
        #expect(SessionSnooze.prWake(previous: passing, current: failing, wakeOn: [.review], snoozedAt: snoozedAt) == .review)
        #expect(SessionSnooze.prWake(previous: failing, current: failing, wakeOn: [.review], snoozedAt: snoozedAt) == nil,
                "already failing")
        #expect(SessionSnooze.prWake(previous: nil, current: failing, wakeOn: [.review], snoozedAt: snoozedAt) == nil,
                "no baseline yet")
    }

    @Test func checksWakeOnlyWhenNewlyFailing() {
        let green = SnoozePRSnapshot(headSha: "a")
        let red = SnoozePRSnapshot(headSha: "a", checksFailing: true)
        let redOnNewHead = SnoozePRSnapshot(headSha: "b", checksFailing: true)
        #expect(SessionSnooze.prWake(previous: green, current: red, wakeOn: [.checks], snoozedAt: snoozedAt) == .checks)
        #expect(SessionSnooze.prWake(previous: red, current: red, wakeOn: [.checks], snoozedAt: snoozedAt) == nil,
                "was failing when snoozed")
        #expect(SessionSnooze.prWake(previous: red, current: redOnNewHead, wakeOn: [.checks], snoozedAt: snoozedAt) == .checks,
                "fails again on a new push")
        #expect(SessionSnooze.prWake(previous: nil, current: red, wakeOn: [.checks], snoozedAt: snoozedAt) == nil,
                "first look after a restart only records")
        #expect(SessionSnooze.prWake(previous: green, current: red, wakeOn: [.review, .closed], snoozedAt: snoozedAt) == nil,
                "checks not picked")
        var closedRed = red
        closedRed.open = false
        #expect(SessionSnooze.prWake(previous: green, current: closedRed, wakeOn: [.checks], snoozedAt: snoozedAt) == nil,
                "a closed PR's checks don't count")
    }

    @Test func closedWakesWhenAnOpenPRMergesOrCloses() {
        let open = SnoozePRSnapshot(headSha: "a")
        let shut = SnoozePRSnapshot(headSha: "a", open: false)
        #expect(SessionSnooze.prWake(previous: open, current: shut, wakeOn: [.closed], snoozedAt: snoozedAt) == .closed)
        #expect(SessionSnooze.prWake(previous: shut, current: shut, wakeOn: [.closed], snoozedAt: snoozedAt) == nil,
                "already closed when snoozed")
        #expect(SessionSnooze.prWake(previous: open, current: shut, wakeOn: [], snoozedAt: snoozedAt) == nil)

        var merged = PRStatus()
        merged.isOpen = true
        merged.mergeable = .merged
        #expect(!SnoozePRSnapshot(merged).open, "merged reads as closed")
    }

    @Test func theOrderIsRequestThenFailedRunThenPRThenTimer() {
        let s = snoozed(until: now, wakeOn: [.closed])
        let request = SnoozeRequestSignal(isQuestion: false, since: after)
        let open = SnoozePRSnapshot()
        let shut = SnoozePRSnapshot(open: false)
        #expect(SessionSnooze.wakeReason(s, request: request, failedRunAt: after, previousPR: open, currentPR: shut, now: now) == .approval)
        #expect(SessionSnooze.wakeReason(s, request: nil, failedRunAt: after, previousPR: open, currentPR: shut, now: now) == .failedRun)
        #expect(SessionSnooze.wakeReason(s, request: nil, failedRunAt: nil, previousPR: open, currentPR: shut, now: now) == .closed)
        #expect(SessionSnooze.wakeReason(s, request: nil, failedRunAt: nil, previousPR: open, currentPR: open, now: now) == .timer)
    }

    // MARK: Parsing

    @Test func wakeOnListsParse() {
        #expect(SnoozePRWake.parseList("closed,review") == [.review, .closed])
        #expect(SnoozePRWake.parseList(" Checks , REVIEW review") == [.review, .checks])
        #expect(SnoozePRWake.parseList("") == [])
        #expect(SnoozePRWake.parseList("review,merged") == nil)
        #expect(SnoozePRWake.normalized([.closed, .checks, .closed]) == [.checks, .closed])
    }

    @Test func durationsParse() {
        #expect(SessionSnooze.parseDuration("90m") == 5400)
        #expect(SessionSnooze.parseDuration("3h") == 10_800)
        #expect(SessionSnooze.parseDuration("1h30m") == 5400)
        #expect(SessionSnooze.parseDuration("2d") == 172_800)
        #expect(SessionSnooze.parseDuration("1w") == 604_800)
        #expect(SessionSnooze.parseDuration(" 45S ") == 45)
        for bad in ["", "h", "3", "3x", "0m", "-1h", "1.5h", "1h 30m"] {
            #expect(SessionSnooze.parseDuration(bad) == nil, "\(bad)")
        }
    }

    @Test func everyWakeReasonHasAPhraseAndALogWord() {
        for reason in SnoozeWakeReason.allCases {
            #expect(!reason.phrase.isEmpty)
        }
        #expect(SnoozeWakeReason.failedRun.rawValue == "failed_run")
        #expect(SnoozeWakeReason.operatorMessage.rawValue == "operator_message")
    }

    // MARK: - What was already there

    @Test("What a snooze remembers survives the store, as readable words")
    func knownNeedsRoundTrip() throws {
        var session = Session(name: "s")
        session.snoozeKnownNeeds = [.release: ["acme/api 2: Tag v2"], .agentExited: []]
        let data = try JSONEncoder().encode(session)
        #expect(String(decoding: data, as: UTF8.self).contains(#""agent_exited":[]"#))
        #expect(try JSONDecoder().decode(Session.self, from: data).snoozeKnownNeeds == session.snoozeKnownNeeds)
        // A kind a later build added is dropped; another shape reads as none.
        func decode(_ known: String) throws -> [SessionNeedKind: [String]]? {
            var row = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            row["snoozeKnownNeeds"] = try JSONSerialization.jsonObject(with: Data(known.utf8))
            return try JSONDecoder().decode(
                Session.self, from: JSONSerialization.data(withJSONObject: row)).snoozeKnownNeeds
        }
        #expect(try decode(#"{"release": ["a"], "later": ["b"]}"#) == [.release: ["a"]])
        #expect(try decode(#"["release"]"#) == nil)
    }

    @Test("A kind recorded before Crow could name it takes what it finds first, then wakes for another")
    func unnamedNeed() {
        func need(_ ids: String...) -> [SessionNeed] { [SessionNeed(.secondPR, message: "", ids: ids)] }
        let start = SessionSnooze.newNeed(known: nil, needs: [], unsettled: [.secondPR])
        #expect(start.known == [.secondPR: []] && start.wake == nil)
        let found = SessionSnooze.newNeed(known: start.known, needs: need("a"))
        #expect(found.known == [.secondPR: ["a"]] && found.wake == nil)
        #expect(SessionSnooze.newNeed(known: found.known, needs: need("a", "b")).wake == .secondPR)
        // Not found yet after a restart: it keeps its name.
        #expect(SessionSnooze.newNeed(known: found.known, needs: [], unsettled: [.secondPR]).known == found.known)
    }
}
