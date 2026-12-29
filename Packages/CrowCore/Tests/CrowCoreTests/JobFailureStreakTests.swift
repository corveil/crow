import Foundation
import Testing
@testable import CrowCore

/// What makes a job a failing one, and how an SDK run's end reaches its record
/// (crow#1980).
@Suite("Job failure streaks")
struct JobFailureStreakTests {
    private func at(_ t: Double) -> Date { Date(timeIntervalSince1970: t) }

    private func job(_ runs: [JobRunRecord], enabled: Bool = true) -> JobConfig {
        JobConfig(
            name: "brief", workspace: "", repo: "", prompts: ["p"], schedule: .interval(seconds: 60), enabled: enabled,
            target: .manager(sessionID: UUID()), runs: runs)
    }

    private func run(
        _ t: Double, _ outcome: JobRunRecord.Outcome, _ detail: String? = nil, running: Bool = false, of: Double? = nil
    ) -> JobRunRecord {
        JobRunRecord(at: at(t), outcome: outcome, detail: detail, running: running, runStartedAt: of.map(at))
    }

    @Test func twoFailuresInARowUntilASuccessOrTheJobIsOff() {
        #expect(job([]).failing == nil)
        #expect(job([run(2, .failed, "gone")]).failing == nil)
        let failed = [run(3, .failed, "still gone"), run(2, .failed, "gone"), run(1, .sent)]
        #expect(job(failed).failing == JobFailureStreak(count: 2, since: at(2), error: "still gone"))
        #expect(job(failed, enabled: false).failing == nil)
        #expect(job([run(4, .sent)] + failed).failing == nil)
        #expect(job([run(4, .launched)] + failed).failing == nil)
    }

    /// A dismissed Inbox card stays away for that streak only.
    @Test func aDismissalCoversItsStreakAlsoOnceTheHistoryIsFull() throws {
        let full = JobConfig.maxRunRecords * 3
        var j = job([run(3, .failed), run(2, .failed), run(1, .sent)])
        let dismissal = InboxDismissal(at: at(4))
        for i in 0..<full { j.recordRun(run(Double(10 + i), .failed), advancesSchedule: true) }
        #expect(j.runs.count == JobConfig.maxRunRecords)
        // crowd restarts: the start is in the file.
        j = try JSONDecoder().decode(JobConfig.self, from: JSONEncoder().encode(j))
        let long = try #require(j.failing)
        #expect(long.since == at(2), "its first failures left the history, and no run succeeded")
        #expect(dismissal.covers(long))

        // A success nobody looked at, and then enough failures to push it out.
        j.recordRun(run(100, .sent), advancesSchedule: true)
        #expect(j.failing == nil)
        for i in 0..<full { j.recordRun(run(Double(101 + i), .failed), advancesSchedule: true) }
        #expect(!j.runs.contains { $0.outcome == .sent })
        let next = try #require(j.failing)
        #expect(next.since == at(101))
        #expect(!dismissal.covers(next))
    }

    /// A skip says the Manager was busy, and a run under way says nothing yet.
    @Test func aSkipOrARunUnderWayChangesNothing() {
        let runs = [
            run(5, .sent, running: true), run(4, .failed, "b"), run(3, .skipped), run(2, .failed, "a"), run(1, .sent),
        ]
        #expect(job(runs).failing?.count == 2)
        #expect(job([run(3, .skipped), run(2, .failed)]).failing == nil)
    }

    /// A terminal run reads `sent`, then adds a record when a later prompt
    /// never went in: one failed run, not a failure after a success.
    @Test func aLaterPromptsFailureCountsAsItsRuns() {
        let once = [run(20, .failed, "prompt 2", of: 10), run(10, .sent)]
        #expect(job(once).failing == nil)
        let twice = [run(40, .failed, "prompt 2", of: 30), run(30, .sent)] + once
        #expect(job(twice).failing == JobFailureStreak(count: 2, since: at(10), error: "prompt 2"))
    }

    @Test func skipsDontPushAFailingJobsFailuresOut() {
        var j = job([])
        j.recordRun(run(1, .failed, "a"), advancesSchedule: true)
        j.recordRun(run(2, .failed, "b"), advancesSchedule: true)
        for i in 0..<(JobConfig.maxRunRecords * 2) { j.recordRun(run(Double(10 + i), .skipped), advancesSchedule: true) }
        #expect(j.runs.count == JobConfig.maxRunRecords)
        #expect(j.failing?.count == 2)
    }

    /// A run withdrawn before anything was sent is no success.
    @Test func aRunThatEndedUnsentDoesntEndTheStreak() {
        let session = UUID()
        var j = job([run(20, .failed, "b"), run(10, .failed, "a")])
        j.recordRun(JobRunRecord(at: at(30), outcome: .sent, sessionID: session, running: true), advancesSchedule: true)
        j.runs.end(startedAt: at(30), sessionID: session, JobRunEnd(at: at(31), skipped: true, detail: "x"))
        #expect(j.runs[0].outcome == .skipped && !j.runs[0].running)
        #expect(j.failing?.count == 2)
    }

    @Test func anEndIsWrittenOnceIntoItsOwnRun() throws {
        let session = UUID()
        var runs = [
            JobRunRecord(at: at(20), outcome: .sent, sessionID: session, running: true),
            JobRunRecord(at: at(10), outcome: .sent, sessionID: session),
        ]
        let wrongRun = runs.end(startedAt: at(10), sessionID: session, JobRunEnd(at: at(30), failed: true))
        let wrongSession = runs.end(startedAt: at(20), sessionID: UUID(), JobRunEnd(at: at(30), failed: true))
        let ended = runs.end(startedAt: at(20), sessionID: session, JobRunEnd(at: at(30), failed: true, detail: "x"))
        let again = runs.end(startedAt: at(20), sessionID: session, JobRunEnd(at: at(40)))
        #expect([wrongRun, wrongSession, ended, again] == [false, false, true, false])
        #expect(runs[0].outcome == .failed && runs[0].finishedAt == at(30) && runs[0].detail == "x")
        #expect(runs[1].outcome == .sent)
        // A record from an older Crow, with none of the new keys, still reads.
        let old = try JSONDecoder().decode(JobRunRecord.self, from: Data(#"{"at":1,"outcome":"sent"}"#.utf8))
        #expect(!old.running && !old.repeated && old.finishedAt == nil)
        let back = try JSONDecoder().decode([JobRunRecord].self, from: JSONEncoder().encode(runs))
        #expect(back == runs)
    }
}
