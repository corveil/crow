import CrowCore
import CrowIPC
import Foundation

/// The daily jobs that the release skill registered before `crowd` kept the
/// clock of a release's later checks (crow#2021): "`{folder}` ops re-checks",
/// one for each run folder. No skill deletes them any more. `crowd` does, once
/// nothing is left for one to do.
public enum ReleaseOldJobs {
    static let suffix = " ops re-checks"
    /// Where the skill keeps, or kept, a release's run folder, under `.claude/`.
    static let roots = ["release", "release-test"]

    /// The run folder a job is for; nil when the skill didn't make the job, or
    /// someone changed what it does since.
    static func folder(_ job: JobConfig) -> String? {
        guard !job.shared, job.target == .newManager, job.prompts.count == 1, job.name.hasSuffix(suffix) else { return nil }
        let folder = String(job.name.dropLast(suffix.count))
        guard folder.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9._+-]*/) != nil,
              ["/crow-release \(folder) ops", "/crow-release-test \(folder) ops"]
                .contains(job.prompts[0].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return folder
    }

    /// Why nothing is left for `job` to do; nil while it still has something,
    /// or when that can't be told.
    static func isDone(_ job: JobConfig, devRoot: String, record: (String) -> ReleaseRecord?) -> String? {
        guard let folder = folder(job) else { return nil }
        let files = FileManager.default
        let home = URL(fileURLWithPath: devRoot).appendingPathComponent(".claude")
        guard files.fileExists(atPath: home.path) else { return nil }
        let runs = roots.map { home.appendingPathComponent($0).appendingPathComponent(folder) }.filter { files.fileExists(atPath: $0.path) }
        guard !runs.isEmpty else { return "its release's folder is gone" }
        for run in runs {
            // Written by the skill after a look at what is still to run.
            if json(run.appendingPathComponent("ops/left.json"))?["left"] == .array([]) { return "no check is left for it" }
            guard let id = json(run.appendingPathComponent("record.json"))?["id"]?.stringValue, let record = record(id) else { continue }
            if record.isOver { return "\(id) is over" }
            // One that only came from an earlier release says nothing of this one's.
            if record.later?.contains(where: { $0.from == nil }) == true { return "Crow keeps the clock for \(id)" }
        }
        return nil
    }

    private static func json(_ file: URL) -> [String: JSONValue]? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) }
    }

    /// The jobs that can go, each with why. Only while `crowd` keeps the clock
    /// does it count as doing so.
    public static func done(in jobs: [JobConfig], devRoot: String, releases: ReleaseRPC) -> [(job: JobConfig, why: String)] {
        let ours = jobs.filter { folder($0) != nil }
        guard !ours.isEmpty else { return [] }
        let on = releases.approving()
        return ours.compactMap { job in
            isDone(job, devRoot: devRoot) { on ? releases.record($0) : nil }.map { (job, $0) }
        }
    }
}

extension ReleaseRPC {
    fileprivate func record(_ id: String) -> ReleaseRecord? {
        store.transaction { store in try? store.record(ReleaseID(id)) }
    }
}
