import CrowCore
import Foundation

/// This machine's runs of shared jobs (crow#1980).
///
/// A shared job's last run is its claim in the shared repo (ADR 0036), which
/// says that a machine took the period, not whether the run worked. The machine
/// that ran it keeps that here, in a file beside crowd's store, so its operator
/// sees a shared job that keeps failing. Nothing here is published, and no
/// schedule reads it.
@MainActor
public final class SharedJobRunLog {
    private let url: URL
    private var loaded: [UUID: [JobRunRecord]]?

    public init(url: URL) { self.url = url }

    /// `jobID`'s runs on this machine, newest first.
    public func runs(_ jobID: UUID) -> [JobRunRecord] { all()[jobID] ?? [] }

    /// `job`'s failures in a row, when the operator should see them (see
    /// ``JobConfig/failing``).
    public func failing(_ job: JobConfig) -> JobFailureStreak? {
        var copy = job
        copy.runs = runs(job.id)
        return copy.failing
    }

    func record(_ jobID: UUID, _ record: JobRunRecord, retried: Bool) {
        change(jobID) { $0.record(record, retried: retried) }
    }

    func end(_ jobID: UUID, startedAt: Date, sessionID: UUID, _ end: JobRunEnd) {
        change(jobID) { $0.end(startedAt: startedAt, sessionID: sessionID, end) }
    }

    private func change(_ jobID: UUID, _ body: (inout [JobRunRecord]) -> Bool) {
        var all = all()
        guard body(&all[jobID, default: []]) else { return }
        loaded = all
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.key.uuidString, $0.value) })
            try JSONEncoder().encode(byID).write(to: url, options: .atomic)
        } catch {
            CrowLog.info("[JobScheduler] the shared jobs' run log wasn't written: \(error)")
        }
    }

    private func all() -> [UUID: [JobRunRecord]] {
        if let loaded { return loaded }
        var runs: [UUID: [JobRunRecord]] = [:]
        if let data = try? Data(contentsOf: url) {
            do {
                for (id, records) in try JSONDecoder().decode([String: [JobRunRecord]].self, from: data) {
                    if let id = UUID(uuidString: id) { runs[id] = records }
                }
            } catch {
                CrowLog.info("[JobScheduler] the shared jobs' run log can't be read, starting a new one: \(error)")
            }
        }
        loaded = runs
        return runs
    }
}
