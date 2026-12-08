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
        #expect(SharedJobPeriod.current(for: job, at: created.addingTimeInterval(3599)) == nil)
        #expect(SharedJobPeriod.current(for: job, at: created.addingTimeInterval(3600))?.key == "i1")
        let p = SharedJobPeriod.current(for: job, at: created.addingTimeInterval(7300))
        #expect(p?.key == "i2")
        #expect(p?.start == created.addingTimeInterval(7200))
        #expect(SharedJobPeriod.nextStart(for: job, after: created.addingTimeInterval(7300))
            == created.addingTimeInterval(10800))
    }

    @Test func periodKeysOrderChronologically() {
        #expect(SharedJobPeriod.isOlder("i9", than: "i10"))
        #expect(!SharedJobPeriod.isOlder("i10", than: "i9"))
        #expect(SharedJobPeriod.isOlder("d2026-12-07", than: "d2026-12-08"))
        #expect(SharedJobPeriod.isOlder("d2026-11-30", than: "d2026-12-01"))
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
        let decoded = try SharedJobsDocument.decode(SharedJobsDocument.encode([job]))
        #expect(decoded.count == 1)
        #expect(decoded[0].shared)
        #expect(decoded[0].lastRunAt == nil)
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
