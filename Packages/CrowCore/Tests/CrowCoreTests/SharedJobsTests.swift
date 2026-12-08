import Foundation
import Testing
@testable import CrowCore

// CROW-1607 / ADR 0036: the pieces every machine must compute identically.

private let newYork = TimeZone(identifier: "America/New_York")!
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!

private func date(_ iso: String) -> Date {
    ISO8601DateFormatter().date(from: iso)!
}

private func calendar(_ zone: TimeZone) -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = zone
    return cal
}

private func dailyJob(
    hour: Int = 9, minute: Int = 0, weekdays: Set<Int> = [],
    createdAt: Date = date("2026-12-01T00:00:00Z"), timeZone: String? = "America/New_York"
) -> JobConfig {
    JobConfig(
        name: "brief", workspace: "Corveil", repo: "corveil/crow", prompts: ["go"],
        schedule: .dailyAt(hour: hour, minute: minute, weekdays: weekdays),
        createdAt: createdAt, shared: true, timeZone: timeZone)
}

@Suite struct SharedJobPeriodTests {
    @Test func dailyPeriodIsTheFireDateInTheJobsZone() {
        let job = dailyJob()
        // 08:59 in New York on Dec 8 is still Dec 7's period.
        #expect(SharedJobPeriod.current(for: job, at: date("2026-12-08T13:59:00Z"))?.key == "d2026-12-07")
        // 09:00 EST is 14:00Z: Dec 8's period opens.
        let period = SharedJobPeriod.current(for: job, at: date("2026-12-08T14:00:00Z"))
        #expect(period?.key == "d2026-12-08")
        #expect(period?.start == date("2026-12-08T14:00:00Z"))
    }

    @Test func twoMachinesInDifferentZonesAgreeOnThePeriod() {
        // The machines' own calendars differ; the job's zone decides.
        let job = dailyJob()
        for now in ["2026-12-08T13:59:00Z", "2026-12-08T14:00:00Z", "2026-12-09T03:00:00Z"].map(date) {
            let a = SharedJobPeriod.current(for: job, at: now, calendar: calendar(newYork))
            let b = SharedJobPeriod.current(for: job, at: now, calendar: calendar(tokyo))
            #expect(a == b)
            #expect(a != nil)
        }
    }

    @Test func weekdaySetSkipsToTheLastMatchingDay() {
        // Mon–Fri (2…6). Sunday Dec 13 is still Friday Dec 11's period.
        let job = dailyJob(weekdays: [2, 3, 4, 5, 6])
        #expect(SharedJobPeriod.current(for: job, at: date("2026-12-13T18:00:00Z"))?.key == "d2026-12-11")
    }

    @Test func noPeriodBeforeTheFirstFireAfterCreation() {
        // Created at 10:00 New York on Dec 8: today's 09:00 fire predates it.
        let job = dailyJob(createdAt: date("2026-12-08T15:00:00Z"))
        #expect(SharedJobPeriod.current(for: job, at: date("2026-12-08T20:00:00Z")) == nil)
        #expect(SharedJobPeriod.current(for: job, at: date("2026-12-09T14:00:00Z"))?.key == "d2026-12-09")
    }

    @Test func movingTheTimeTheSameDayKeepsThePeriod() {
        let now = date("2026-12-08T15:00:00Z")
        let early = SharedJobPeriod.current(for: dailyJob(hour: 9, minute: 0), at: now)
        let later = SharedJobPeriod.current(for: dailyJob(hour: 9, minute: 30), at: now)
        #expect(early?.key == later?.key)
    }

    @Test func intervalPeriodsCountWholeIntervalsSinceCreation() {
        let created = date("2026-12-08T00:00:00Z")
        let job = JobConfig(
            name: "hourly", workspace: "W", repo: "o/r", prompts: ["x"],
            schedule: .interval(seconds: 3600), createdAt: created, shared: true, timeZone: "UTC")
        let from = Int(created.timeIntervalSince1970)
        #expect(SharedJobPeriod.current(for: job, at: created.addingTimeInterval(3599)) == nil)
        #expect(SharedJobPeriod.current(for: job, at: created.addingTimeInterval(3600))?.key == "i\(from)-1")
        let p = SharedJobPeriod.current(for: job, at: created.addingTimeInterval(7300))
        #expect(p?.key == "i\(from)-2")
        #expect(p?.start == created.addingTimeInterval(7200))
        #expect(SharedJobPeriod.nextStart(for: job, after: created.addingTimeInterval(7300))
            == created.addingTimeInterval(10800))
    }

}

@Suite struct SharedJobEncodingTests {
    @Test func claimCommitMessageRoundTrips() throws {
        let run = SharedJobRun(
            jobID: UUID(), period: "d2026-12-08", machine: "dustins-mbp",
            operatorName: "Dustin Hilgaertner", claimedAt: date("2026-12-08T14:00:05Z"))
        let parsed = try #require(SharedJobRun.parse(commitMessage: run.commitMessage(jobName: "brief")))
        #expect(parsed == run)
    }

    @Test func aRefWithoutTrailersIsNotARun() {
        #expect(SharedJobRun.parse(commitMessage: "some other commit\n\nbody") == nil)
    }

    @Test func runRefsParseBackToJobAndPeriod() throws {
        let id = UUID()
        let ref = SharedJobRefs.run(jobID: id, period: "i42")
        #expect(ref == "refs/crow/runs/\(id.uuidString.lowercased())/i42")
        let remote = try #require(SharedJobRefs.parseRun(ref))
        #expect(remote.jobID == id && remote.period == "i42")
        let mirrored = try #require(SharedJobRefs.parseRun(SharedJobRefs.mirror(of: ref)))
        #expect(mirrored.jobID == id && mirrored.period == "i42")
        #expect(SharedJobRefs.parseRun("refs/crow/runs/not-a-uuid/i1") == nil)
    }

    @Test func documentNormalizesDefinitions() throws {
        var job = dailyJob(createdAt: Date(timeIntervalSince1970: 1_765_000_000.75))
        job.shared = false
        job.lastRunAt = Date()
        // A local job's run history (CROW-1606) stays on its machine.
        job.runs = [JobRunRecord(at: Date(), outcome: .launched, sessionID: UUID(), detail: "local", manual: true)]
        let data = try SharedJobsDocument.encode([job])
        let decoded = try SharedJobsDocument.decode(data)
        #expect(decoded.count == 1)
        #expect(decoded[0].shared)
        #expect(decoded[0].lastRunAt == nil)
        #expect(decoded[0].runs.isEmpty)
        #expect(!String(decoding: data, as: UTF8.self).contains("local"))
        #expect(decoded[0].timeZone == "America/New_York")
        #expect(decoded[0].createdAt == Date(timeIntervalSince1970: 1_765_000_000))
        // Stable bytes: encoding what was decoded changes nothing.
        #expect(try SharedJobsDocument.encode(decoded) == SharedJobsDocument.encode([job]))
    }

    @Test func clonePathFollowsTheJobLayout() {
        let settings = SharedJobsSettings(workspace: "Corveil", repo: "corveil/crow")
        #expect(settings.clonePath(devRoot: "/dev") == "/dev/Corveil/crow")
    }
}

@Suite struct LocalJobsUnchangedTests {
    @Test func aPreSharedJobDecodesAsLocalWithNoZone() throws {
        let json = """
        {"id":"5F0C1D4E-8C2B-4F3A-9D7E-1A2B3C4D5E6F","name":"old","workspace":"W","repo":"o/r",
         "prompts":["x"],"schedule":{"type":"interval","seconds":60},"enabled":true}
        """
        let job = try JSONDecoder().decode(JobConfig.self, from: Data(json.utf8))
        #expect(job.shared == false)
        #expect(job.timeZone == nil)
    }

    @Test func aJobWithoutAZoneUsesTheGivenCalendar() {
        // A local job keeps reading its schedule in the machine's zone.
        let job = dailyJob(timeZone: nil)
        let ref = date("2026-12-08T00:00:00Z")
        let inNewYork = job.nextRunDate(after: ref, calendar: calendar(newYork))
        let inTokyo = job.nextRunDate(after: ref, calendar: calendar(tokyo))
        #expect(inNewYork == date("2026-12-08T14:00:00Z"))
        #expect(inTokyo == date("2026-12-09T00:00:00Z"))
    }

    @Test func aJobWithAZoneIgnoresTheMachinesCalendar() {
        let job = dailyJob()
        let ref = date("2026-12-08T00:00:00Z")
        #expect(job.nextRunDate(after: ref, calendar: calendar(tokyo)) == date("2026-12-08T14:00:00Z"))
    }

    @Test func duplicatingASharedJobKeepsItShared() {
        let copy = dailyJob().duplicated(existingNames: ["brief"])
        #expect(copy.shared)
        #expect(copy.timeZone == "America/New_York")
        #expect(!copy.enabled)
    }
}

/// Review R1/Y2 (PR #1610): a schedule edit must neither double-fire a period
/// nor silence the job, and only the shared store sets the record.
@Suite struct SharedJobPublishTests {
    private let t0 = date("2026-12-01T00:00:00Z")

    private func hourly(createdAt: Date) -> JobConfig {
        JobConfig(
            name: "hourly", workspace: "W", repo: "o/r", prompts: ["x"],
            schedule: .interval(seconds: 3600), createdAt: createdAt, shared: true, timeZone: "UTC")
    }

    private func published(_ job: JobConfig, at now: Date, by editor: String = "Dana") -> JobConfig {
        SharedJobsDocument.publish([job], over: [], by: editor, on: "machine-a", at: now)[0]
    }

    private func edit(
        _ old: JobConfig, at now: Date, by editor: String = "Sam", _ change: (inout JobConfig) -> Void
    ) -> JobConfig {
        var next = old
        change(&next)
        return SharedJobsDocument.publish([next], over: [old], by: editor, on: "machine-b", at: now)[0]
    }

    @Test func aNewDefinitionCountsPeriodsFromWhenItIsPublished() throws {
        // A local job created a week ago, shared now: nothing fires on the spot.
        let now = t0.addingTimeInterval(7 * 86_400 + 1800.4)
        let job = published(hourly(createdAt: t0), at: now)
        let record = try #require(job.sharedRecord)
        #expect(record.periodsFrom == Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)))
        #expect(record.editedBy == "Dana" && record.editedOn == "machine-a")
        #expect(SharedJobPeriod.current(for: job, at: now.addingTimeInterval(3599)) == nil)
        #expect(SharedJobPeriod.current(for: job, at: now.addingTimeInterval(3600)) != nil)
    }

    @Test func lengtheningAnIntervalNeitherRepeatsAKeyNorGoesSilent() throws {
        // The reviewer's example: hourly from T0, edited to 2 h at T0+20.5h.
        let job = published(hourly(createdAt: t0), at: t0)
        let before = try #require(SharedJobPeriod.current(for: job, at: t0.addingTimeInterval(20.5 * 3600)))
        let edited = edit(job, at: t0.addingTimeInterval(20.5 * 3600)) { $0.schedule = .interval(seconds: 7200) }
        // Nothing until one new interval after the edit, then a key never used before.
        #expect(SharedJobPeriod.current(for: edited, at: t0.addingTimeInterval(22.4 * 3600)) == nil)
        #expect(SharedJobPeriod.nextStart(for: edited, after: t0.addingTimeInterval(21 * 3600))
            == t0.addingTimeInterval(22.5 * 3600))
        let after = try #require(SharedJobPeriod.current(for: edited, at: t0.addingTimeInterval(22.5 * 3600)))
        #expect(after.key != before.key)
        #expect(!after.key.hasPrefix("i\(Int(t0.timeIntervalSince1970))-"))
    }

    @Test func shorteningAnIntervalStartsTheNewGridAtTheEdit() throws {
        let job = published(hourly(createdAt: t0), at: t0)
        let edited = edit(job, at: t0.addingTimeInterval(20.5 * 3600)) { $0.schedule = .interval(seconds: 600) }
        let first = try #require(SharedJobPeriod.current(for: edited, at: t0.addingTimeInterval(20.5 * 3600 + 600)))
        #expect(first.start == t0.addingTimeInterval(20.5 * 3600 + 600))
    }

    @Test func periodsFromOnlyMovesForwardEvenFromASlowClock() throws {
        let job = published(hourly(createdAt: t0), at: t0.addingTimeInterval(10 * 3600))
        // An editor whose clock is five hours behind the last publish.
        let edited = edit(job, at: t0.addingTimeInterval(5 * 3600)) { $0.schedule = .interval(seconds: 1800) }
        #expect(try #require(edited.sharedRecord).periodsFrom > job.periodsFrom)
    }

    @Test func switchingToDailyWaitsForTheFirstFireAfterTheEdit() {
        // Hourly, switched to 09:00 New York at 15:00 New York: today's 09:00 has passed.
        let job = published(hourly(createdAt: t0), at: t0)
        let editAt = date("2026-12-08T20:00:00Z")
        let daily = edit(job, at: editAt) {
            $0.schedule = .dailyAt(hour: 9, minute: 0, weekdays: [])
            $0.timeZone = "America/New_York"
        }
        #expect(SharedJobPeriod.current(for: daily, at: editAt.addingTimeInterval(60)) == nil)
        #expect(SharedJobPeriod.current(for: daily, at: date("2026-12-09T14:00:00Z"))?.key == "d2026-12-09")
    }

    @Test func anEditThatKeepsTheScheduleStampsTheEditorButKeepsThePeriods() throws {
        let job = published(hourly(createdAt: t0), at: t0)
        let renamed = edit(job, at: t0.addingTimeInterval(3600)) { $0.name = "hourly-v2" }
        let record = try #require(renamed.sharedRecord)
        #expect(record.periodsFrom == job.periodsFrom)
        #expect(record.editedBy == "Sam" && record.editedOn == "machine-b")
        #expect(record.editedAt == t0.addingTimeInterval(3600))
    }

    @Test func callersCannotSetTheRecord() throws {
        let job = published(hourly(createdAt: t0), at: t0)
        let forged = edit(job, at: t0.addingTimeInterval(60), by: "Sam") {
            $0.sharedRecord = SharedJobRecord(
                periodsFrom: t0.addingTimeInterval(-86_400), editedBy: "someone-else", editedOn: "x", editedAt: t0)
        }
        #expect(forged.sharedRecord == job.sharedRecord)
    }

    @Test func theRecordRoundTripsThroughTheDocument() throws {
        var job = published(hourly(createdAt: t0), at: t0.addingTimeInterval(0.9))
        job.sharedRecord?.editedAt = t0.addingTimeInterval(12.7)
        let decoded = try SharedJobsDocument.decode(SharedJobsDocument.encode([job]))
        #expect(decoded[0].sharedRecord?.editedAt == t0.addingTimeInterval(12))
        #expect(decoded[0].sharedRecord?.periodsFrom == t0)
        #expect(try SharedJobsDocument.encode(decoded) == SharedJobsDocument.encode([job]))
    }
}

/// Review R1 (PR #1610): pruning ranks claims by when they were made, so the
/// claim just won is never deleted, whatever its key looks like.
@Suite struct SharedJobPruneTests {
    private let id = UUID()
    private let now = date("2026-12-08T20:00:00Z")

    private func run(_ period: String, _ ago: TimeInterval) -> SharedJobRun {
        SharedJobRun(jobID: id, period: period, machine: "m", operatorName: "o", claimedAt: now.addingTimeInterval(-ago))
    }

    @Test func aFreshDailyClaimOutranksOlderIntervalClaims() {
        // The reproduction: i…-10 and i…-11, then the job moved to daily. Text
        // order put `d…` first; claim time puts it last, so it stays.
        let runs = [run("i1765000000-10", 7200), run("i1765000000-11", 3600), run("d2026-12-08", 0)]
        #expect(SharedJobRun.prunable(runs, keep: 2, justWon: "d2026-12-08", now: now) == ["i1765000000-10"])
    }

    @Test func theClaimJustWonIsNeverPrunedEvenWithASkewedClock() {
        // Our clock is behind, so our claim looks oldest of all.
        let runs = [run("i1765003600-1", 10_000), run("i1765000000-5", 300), run("i1765000000-6", 200)]
        #expect(!SharedJobRun.prunable(runs, keep: 1, justWon: "i1765003600-1", now: now).contains("i1765003600-1"))
    }

    @Test func recentDailyClaimsAreKeptPastTheCount() {
        // Daily, then a fast interval for a while: today's daily claim must
        // survive in case the job moves back to daily today.
        let runs = [run("d2026-12-08", 6 * 3600), run("d2026-12-03", 5 * 86_400)]
            + (1...5).map { run("i1765100000-\($0)", Double(6 - $0) * 600) }
        let prunable = SharedJobRun.prunable(runs, keep: 2, justWon: "i1765100000-5", now: now)
        #expect(!prunable.contains("d2026-12-08"))
        #expect(prunable.contains("d2026-12-03"))
        #expect(prunable.contains("i1765100000-1"))
        #expect(!prunable.contains("i1765100000-5") && !prunable.contains("i1765100000-4"))
    }

    @Test func nothingIsPrunableUnderTheCount() {
        let runs = [run("d2026-12-01", 7 * 86_400), run("d2026-12-02", 6 * 86_400)]
        #expect(SharedJobRun.prunable(runs, keep: 30, justWon: "d2026-12-02", now: now).isEmpty)
    }
}
