import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowDaemon

/// crow#1818: the wakeups and crons a runner's Claude Code arms in its own
/// process, folded from its tool calls. A park would drop them.
@Suite("Armed schedules (crow#1818)")
struct AgentArmedSchedulesTests {
    typealias Schedules = AgentArmedSchedules
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let utc = TimeZone(identifier: "UTC")!

    func call(
        _ tool: String, at offset: TimeInterval = 0, stop: Bool = false, delay: Double? = nil, cron: String? = nil,
        recurring: Bool? = nil, id: String? = nil, output: String = ""
    ) -> Schedules.Call {
        Schedules.Call(
            itemID: "item:\(UUID().uuidString)", toolName: tool, completedAt: t0 + offset, stop: stop,
            delaySeconds: delay, cron: cron, recurring: recurring, id: id, output: output)
    }

    @Test func aWakeupHoldsUntilItIsDueThenItsGrace() {
        var s = Schedules()
        #expect(!s.isArmed(at: t0))
        s.apply(call("ScheduleWakeup", delay: 1200, output: "Next wakeup scheduled for 21:38:00 (in 1240s). Then end the turn."))
        #expect(s.isArmed(at: t0 + 1240 + Schedules.grace - 1), "the answer's delay, not the one asked")
        #expect(!s.isArmed(at: t0 + 1240 + Schedules.grace))

        // An answer it can't read: the asked delay, within 60 s to 1 h.
        var asked = Schedules()
        asked.apply(call("ScheduleWakeup", delay: 9000, output: "scheduled"))
        #expect(asked.isArmed(at: t0 + 3600 + Schedules.grace - 1))
        #expect(!asked.isArmed(at: t0 + 3600 + Schedules.grace))
    }

    @Test func aNewWakeupReplacesThePendingOneAndStopCancelsIt() {
        var s = Schedules()
        s.apply(call("ScheduleWakeup", output: "(in 3600s)"))
        s.apply(call("ScheduleWakeup", at: 60, output: "(in 600s)"))
        #expect(!s.isArmed(at: t0 + 60 + 600 + Schedules.grace), "one pending wakeup per loop")
        s.apply(call("ScheduleWakeup", at: 120, output: "(in 3600s)"))
        s.apply(call("ScheduleWakeup", at: 130, stop: true, output: "Loop stopped — cancelled 1 pending wakeup(s)."))
        #expect(!s.isArmed(at: t0 + 131))
    }

    @Test func aRecurringCronHoldsUntilDeletedOrItsLastRunAt30Days() {
        #expect(Schedules.cronCap == 30 * 24 * 60 * 60, "CronCreate: recurring tasks auto-expire after 30 days")
        var s = Schedules()
        s.apply(call("CronCreate", cron: "*/5 * * * *", output: "Scheduled recurring job 7f3a9c21 (*/5 * * * *)."))
        #expect(s.isArmed(at: t0 + Schedules.cronCap + Schedules.grace - 1), "its last run, at expiry")
        #expect(!s.isArmed(at: t0 + Schedules.cronCap + Schedules.grace))
        s.apply(call("CronDelete", at: 10, id: "someone-else"))
        #expect(s.isArmed(at: t0 + 11))
        s.apply(call("CronDelete", at: 20, id: "7f3a9c21"))
        #expect(!s.isArmed(at: t0 + 21))
    }

    @Test func aOneShotCronHoldsUntilJustAfterItFires() throws {
        // 2027-01-15 08:00 UTC is t0; the cron fires at 15:09 that day.
        var s = Schedules()
        s.apply(call("CronCreate", cron: "9 15 15 1 *", recurring: false,
                     output: "Scheduled one-shot task 49eb2683 (9 15 15 1 *). It will fire once then auto-delete."),
                timeZone: utc)
        let fires = try #require(Schedules.nextRun("9 15 15 1 *", after: t0, timeZone: utc))
        #expect(ISO8601DateFormatter().string(from: fires) == "2027-01-15T15:09:00Z")
        #expect(s.isArmed(at: fires + Schedules.grace - 1))
        #expect(!s.isArmed(at: fires + Schedules.grace))

        // A one-shot whose next run isn't a plain time holds for the cap.
        var ranged = Schedules()
        ranged.apply(call("CronCreate", cron: "0 9-17 * * 1-5", recurring: false, output: "Scheduled one-shot task 1234abcd"),
                     timeZone: utc)
        #expect(ranged.isArmed(at: t0 + Schedules.cronCap - 1))
        #expect(!ranged.isArmed(at: t0 + Schedules.cronCap + Schedules.grace))
    }

    @Test func nextRunReadsPlainFieldsOnly() throws {
        // t0 is a Friday.
        let daily = try #require(Schedules.nextRun("30 6 * * *", after: t0, timeZone: utc))
        #expect(ISO8601DateFormatter().string(from: daily) == "2027-01-16T06:30:00Z")
        let sunday = try #require(Schedules.nextRun("0 12 * * 0", after: t0, timeZone: utc))
        #expect(ISO8601DateFormatter().string(from: sunday) == "2027-01-17T12:00:00Z")
        #expect(Schedules.nextRun("0 12 * * 7", after: t0, timeZone: utc) == sunday, "7 is Sunday too")
        for cron in ["*/5 * * * *", "0 9-17 * * *", "0 9,12 * * *", "* 9 * * *", "0 9 * *", "bad"] {
            #expect(Schedules.nextRun(cron, after: t0, timeZone: utc) == nil, "\(cron)")
        }
    }

    @Test func theJobIDComesFromTheAnswerElseTheItem() {
        #expect(Schedules.jobID(in: "Scheduled one-shot task 49eb2683 (9 15 20 12 *). Next run: Dec 20") == "49eb2683")
        #expect(Schedules.jobID(in: "Scheduled recurring job 7f3a9c21 (*/5 * * * *).") == "7f3a9c21")
        #expect(Schedules.jobID(in: "ok") == nil)
        var s = Schedules()
        let unread = call("CronCreate", cron: "*/5 * * * *", output: "ok")
        s.apply(unread)
        #expect(s.crons.keys.contains(unread.itemID), "kept, under the item's id")
    }

    @Test func aProcessEndDropsEverySchedule() throws {
        // `durable: true` "has no effect" (CronCreate): every job is session-only.
        let durable: [String: JSONValue] = [
            "item_id": .string("item:claude:toolu_d"), "kind": .string("tool_call"), "status": .string("completed"),
            "tool_name": .string("CronCreate"),
            "input": .object(["cron": .string("0 * * * *"), "prompt": .string("poll"), "durable": .bool(true)]),
            "output_text": .string("Scheduled recurring job bbbb2222 (0 * * * *)."),
            "completed_at": .string("2027-01-15T08:00:00.000Z"),
        ]
        var s = Schedules()
        s.apply(call("ScheduleWakeup", output: "(in 3600s)"))
        s.apply(call("CronCreate", cron: "0 * * * *", output: "Scheduled recurring job aaaa1111"))
        s.apply(try #require(Schedules.Call(event: durable)))
        #expect(Set(s.crons.keys) == ["aaaa1111", "bbbb2222"])
        s.processEnded()
        #expect(s.wakeupUntil == nil)
        #expect(s.crons.isEmpty)
        #expect(!s.isArmed(at: t0 + 60))
    }

    @Test func foldingKeepsOnlyTheProcessesOwnCalls() {
        let start = t0 + 1000
        let folded = Schedules.folding([
            call("ScheduleWakeup", at: 0, output: "(in 3600s)"),  // an earlier process's
            call("CronCreate", at: 10, cron: "0 * * * *", output: "Scheduled recurring job aaaa1111"),
            call("CronCreate", at: 1010, cron: "0 * * * *", output: "Scheduled recurring job cccc3333"),
            call("CronCreate", at: 1015, cron: "0 * * * *", output: "Scheduled recurring job dddd4444"),
            call("CronDelete", at: 1020, id: "dddd4444"),
        ], since: start)
        #expect(folded.wakeupUntil == nil)
        #expect(Array(folded.crons.keys) == ["cccc3333"])
    }

    @Test func aCallIsReadFromTheRunnersEventAndFromTheStore() throws {
        let payload: [String: JSONValue] = [
            "item_id": .string("item:claude:toolu_1"), "kind": .string("tool_call"), "status": .string("completed"),
            "tool_name": .string("ScheduleWakeup"), "input": .object(["delaySeconds": .int(1200)]),
            "output_text": .string("Next wakeup scheduled for 21:38:00 (in 1240s)."),
            "completed_at": .string("2027-01-15T08:00:00.000Z"),
        ]
        let fromEvent = try #require(Schedules.Call(event: payload))
        #expect(fromEvent.toolName == "ScheduleWakeup")
        #expect(fromEvent.delaySeconds == 1200)
        #expect(fromEvent.completedAt == t0)
        #expect(Schedules.wakeupDelay(fromEvent) == 1240)

        var failed = payload
        failed["is_error"] = .bool(true)
        #expect(Schedules.Call(event: failed) == nil, "a failed call arms nothing")
        var running = payload
        running["status"] = .string("running")
        #expect(Schedules.Call(event: running) == nil, "not finished yet")
        var other = payload
        other["tool_name"] = .string("Bash")
        #expect(Schedules.Call(event: other) == nil)

        let item = AgentRuntimeItem(
            itemID: "item:claude:toolu_2", turnID: "turn:1", kind: .toolCall, status: .completed,
            completedAt: "2027-01-15T08:00:00.000Z", toolName: "CronCreate",
            input: .object(["cron": .string("9 15 15 1 *"), "recurring": .bool(false)]),
            outputText: "Scheduled one-shot task 49eb2683 (9 15 15 1 *).")
        let fromItem = try #require(Schedules.Call(item: item))
        #expect(fromItem.cron == "9 15 15 1 *")
        #expect(fromItem.recurring == false)
        #expect(fromItem.completedAt == t0)
    }
}
