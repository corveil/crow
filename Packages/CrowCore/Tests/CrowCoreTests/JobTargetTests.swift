import Foundation
import Testing
@testable import CrowCore

/// Manager job targets and run history on `JobConfig` (CROW-1606).
@Suite("Job targets and run history")
struct JobTargetTests {
    private func roundTrip(_ job: JobConfig) throws -> (JobConfig, [String: Any]) {
        let data = try JSONEncoder().encode(job)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (try JSONDecoder().decode(JobConfig.self, from: data), object)
    }

    private func job(target: JobTarget = .repo, repo: String = "corveil/crow") -> JobConfig {
        JobConfig(
            name: "brief", workspace: target == .newManager ? "Corveil" : "", repo: repo,
            prompts: ["/crow-backlog-brief crow check"], schedule: .dailyAt(hour: 9, minute: 0, weekdays: []),
            target: target)
    }

    // MARK: - Encoding

    @Test func managerJobRoundTripsWithoutARepoKey() throws {
        let manager = UUID()
        let (decoded, object) = try roundTrip(job(target: .manager(sessionID: manager), repo: ""))
        #expect(decoded.target == .manager(sessionID: manager))
        #expect(decoded.repo == "")
        #expect(object["target"] as? String == "manager")
        #expect(object["managerSessionId"] as? String == manager.uuidString)
        #expect(object["repo"] == nil)
    }

    @Test func newManagerJobRoundTrips() throws {
        let (decoded, object) = try roundTrip(job(target: .newManager, repo: ""))
        #expect(decoded.target == .newManager)
        #expect(decoded.workspace == "Corveil")
        #expect(object["target"] as? String == "newManager")
        #expect(object["managerSessionId"] == nil)
        #expect(object["repo"] == nil)
    }

    @Test func repoJobKeepsItsRepoAndSaysSo() throws {
        let (decoded, object) = try roundTrip(job())
        #expect(decoded.target == .repo)
        #expect(decoded.repo == "corveil/crow")
        #expect(object["target"] as? String == "repo")
        #expect(object["repo"] as? String == "corveil/crow")
    }

    /// `JobConfig`'s hand-written encoding must carry the shared-job fields
    /// (CROW-1607) the synthesized one wrote, or `jobs.json` in the shared
    /// repo would lose them on the next publish.
    @Test func aSharedJobKeepsItsSharedFields() throws {
        var shared = job()
        shared.shared = true
        shared.timeZone = "America/New_York"
        shared.sharedRecord = SharedJobRecord(
            periodsFrom: Date(timeIntervalSince1970: 1_800_000_000), editedBy: "Ada",
            editedOn: "ada-mbp", editedAt: Date(timeIntervalSince1970: 1_800_000_100))
        let (decoded, object) = try roundTrip(shared)
        #expect(decoded == shared)
        #expect(object["shared"] as? Bool == true)
        #expect(object["timeZone"] as? String == "America/New_York")
        #expect(object["sharedRecord"] != nil)

        let (local, localObject) = try roundTrip(job())
        #expect(!local.shared && local.timeZone == nil && local.sharedRecord == nil)
        #expect(localObject["shared"] as? Bool == false)
        #expect(localObject["timeZone"] == nil && localObject["sharedRecord"] == nil)
    }

    /// A job saved before CROW-1606 has no `target` or `runs`: it is a repo
    /// job with an empty history, and still runs as before.
    @Test func jobsFromBeforeTargetsDecodeAsRepoJobs() throws {
        let json = """
        {"id":"\(UUID().uuidString)","name":"nightly","workspace":"Corveil","repo":"corveil/crow",
         "prompts":["go"],"schedule":{"type":"interval","seconds":3600},"enabled":false,"createdAt":0}
        """
        let decoded = try JSONDecoder().decode(JobConfig.self, from: Data(json.utf8))
        #expect(decoded.target == .repo)
        #expect(decoded.repo == "corveil/crow")
        #expect(decoded.enabled == false)
        #expect(decoded.runs.isEmpty)
    }

    /// An unreadable target never fails the config, and never points a job at
    /// a Manager nobody chose.
    @Test func unreadableTargetsFallBackToRepo() throws {
        for extra in [#""target":"weekly""#, #""target":"manager""#, #""target":"manager","managerSessionId":"nope""#] {
            let json = """
            {"id":"\(UUID().uuidString)","name":"n","prompts":["go"],\(extra)}
            """
            let decoded = try JSONDecoder().decode(JobConfig.self, from: Data(json.utf8))
            #expect(decoded.target == .repo, "\(extra)")
        }
    }

    @Test func unreadableHistoryDecodesAsEmptyNotAnError() throws {
        let json = """
        {"id":"\(UUID().uuidString)","name":"n","prompts":["go"],"runs":[{"outcome":"sent"}]}
        """
        let decoded = try JSONDecoder().decode(JobConfig.self, from: Data(json.utf8))
        #expect(decoded.runs.isEmpty)
    }

    @Test func aNewerOutcomeReadsAsFailed() throws {
        let json = #"{"at":0,"outcome":"teleported","manual":true}"#
        let record = try JSONDecoder().decode(JobRunRecord.self, from: Data(json.utf8))
        #expect(record.outcome == .failed)
        #expect(record.manual)
    }

    @Test func duplicateKeepsTheTargetAndDropsTheHistory() {
        var original = job(target: .manager(sessionID: UUID()), repo: "")
        original.recordRun(JobRunRecord(at: Date(), outcome: .sent), advancesSchedule: true)
        let copy = original.duplicated(existingNames: [original.name])
        #expect(copy.target == original.target)
        #expect(copy.runs.isEmpty)
        #expect(copy.lastRunAt == nil)
    }

    // MARK: - recordRun

    @Test func recordRunPutsTheNewestFirstAndMovesLastRunAt() {
        var j = job()
        let first = Date(timeIntervalSince1970: 1_000)
        let second = Date(timeIntervalSince1970: 2_000)
        j.recordRun(JobRunRecord(at: first, outcome: .sent), advancesSchedule: true)
        j.recordRun(JobRunRecord(at: second, outcome: .skipped, detail: "busy"), advancesSchedule: true)
        #expect(j.runs.map(\.at) == [second, first])
        #expect(j.lastRunAt == second)
    }

    @Test func recordRunKeepsAtMostTheCap() {
        var j = job()
        for i in 0..<(JobConfig.maxRunRecords + 5) {
            j.recordRun(JobRunRecord(at: Date(timeIntervalSince1970: Double(i)), outcome: .launched),
                        advancesSchedule: true)
        }
        #expect(j.runs.count == JobConfig.maxRunRecords)
        #expect(j.runs.first?.at == Date(timeIntervalSince1970: Double(JobConfig.maxRunRecords + 4)))
    }

    /// A repo job whose clone keeps failing retries every tick without
    /// advancing its schedule; the streak keeps one record, and asks for no
    /// config write.
    @Test func aRetryingFailureStreakKeepsItsFirstRecord() {
        var j = job()
        let failure = { (t: Double) in JobRunRecord(at: Date(timeIntervalSince1970: t), outcome: .failed, detail: "clone failed") }
        let firstChanged = j.recordRun(failure(1), advancesSchedule: false)
        #expect(j.failing == nil)
        // The first repeat marks the record, so the job reads as failing.
        let repeatChanged = j.recordRun(failure(31), advancesSchedule: false)
        let thirdChanged = j.recordRun(failure(61), advancesSchedule: false)
        #expect(firstChanged)
        #expect(repeatChanged)
        #expect(!thirdChanged)
        #expect(j.failing == JobFailureStreak(
            count: 2, since: Date(timeIntervalSince1970: 1), error: "clone failed", repeated: true))
        #expect(j.runs.count == 1)
        #expect(j.runs[0].at == Date(timeIntervalSince1970: 1))
        #expect(j.lastRunAt == nil)
        // A different failure is news.
        let otherChanged = j.recordRun(
            JobRunRecord(at: Date(timeIntervalSince1970: 61), outcome: .failed, detail: "other"),
            advancesSchedule: false)
        #expect(otherChanged)
        #expect(j.runs.count == 2)
    }

    /// Each scheduled Manager slot is its own attempt, so identical failures
    /// that advance the schedule are all kept.
    @Test func scheduledFailuresAreEachKept() {
        var j = job(target: .manager(sessionID: UUID()), repo: "")
        let gone = { (t: Double) in JobRunRecord(at: Date(timeIntervalSince1970: t), outcome: .failed, detail: "gone") }
        j.recordRun(gone(1), advancesSchedule: true)
        j.recordRun(gone(86_401), advancesSchedule: true)
        #expect(j.runs.count == 2)
        #expect(j.lastRunAt == Date(timeIntervalSince1970: 86_401))
    }

    // MARK: - preservingRunState

    /// A Settings modal opened before a run re-sends the job it loaded; the
    /// save keeps the scheduler's history and the later `lastRunAt`.
    @Test func settingsSavesKeepTheSchedulersRunState() {
        var stored = job()
        stored.recordRun(JobRunRecord(at: Date(timeIntervalSince1970: 5_000), outcome: .launched), advancesSchedule: true)
        var stale = stored
        stale.runs = []
        stale.lastRunAt = Date(timeIntervalSince1970: 1_000)
        stale.name = "renamed in the modal"
        let fresh = job()

        let merged = JobConfig.preservingRunState([stale, fresh], current: [stored]) { _ in true }
        #expect(merged[0].name == "renamed in the modal")
        #expect(merged[0].runs == stored.runs)
        #expect(merged[0].lastRunAt == Date(timeIntervalSince1970: 5_000))
        #expect(merged[1] == fresh)
    }

    /// A save made after the scheduler moved a job off a Manager that is gone
    /// (crow#1980) doesn't send it back there. One that names a Manager that
    /// exists is the operator's choice.
    @Test func settingsSavesDontUndoAMoveToAnotherManager() {
        let (gone, new, other) = (UUID(), UUID(), UUID())
        func aimed(_ target: JobTarget, _ workspace: String = "") -> JobConfig {
            JobConfig(
                id: gone, name: "brief", workspace: workspace, repo: "", prompts: ["go"],
                schedule: .interval(seconds: 60), target: target, createdAt: Date(timeIntervalSince1970: 0))
        }
        func save(_ incoming: JobConfig, over stored: JobConfig) -> JobConfig {
            JobConfig.preservingRunState([incoming], current: [stored]) { $0 != gone }[0]
        }
        let moved = aimed(.manager(sessionID: new), "Corveil")
        #expect(save(aimed(.manager(sessionID: gone)), over: moved) == moved)
        #expect(save(aimed(.manager(sessionID: new)), over: moved) == moved, "the noted workspace stays")
        for chosen in [aimed(.manager(sessionID: other)), aimed(.newManager, "Other"), aimed(.repo, "Other")] {
            #expect(save(chosen, over: moved) == chosen)
        }
        // Not replaced yet: nothing to keep.
        let still = aimed(.manager(sessionID: gone))
        #expect(save(still, over: still) == still)
    }
}
