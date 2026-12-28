import CrowCore
import Foundation

/// What GitHub, and the recipe's version URLs, say about a release right now
/// (crow#2016). ``ReleaseWatchJudge`` decides what it means.
struct ReleaseFacts: Equatable, Sendable {
    struct Job: Equatable, Sendable {
        var name: String
        var status: String
        var conclusion: String?
        var url: String?
        /// It got a runner. A job skipped, or cancelled while it waited, never
        /// did, so it changed nothing.
        var ran: Bool
        var completedAt: Date?
    }

    struct Run: Equatable, Sendable {
        var id: Int
        var url: String
        var status: String
        var conclusion: String?
        var attempt: Int
        var startedAt: Date?
        var jobs: [Job] = []

        var isDone: Bool { status == "completed" }
    }

    struct Published: Equatable, Sendable {
        var url: String
        var files: Set<String>
    }

    enum Reading: Equatable, Sendable {
        case notAllowed
        case failed(String)
        case answered(String)
    }

    /// The commit the tag points at; nil when GitHub has no such tag.
    var tag: String?
    /// The run the tag started, by the recipe's name of its workflow.
    var runs: [String: Run] = [:]
    /// The longest of the last runs of each workflow, in seconds; 0 when it
    /// has none, and no entry when it isn't known.
    var longestRecent: [String: Int] = [:]
    /// The version's GitHub release; nil when it isn't there or is a draft.
    var published: Published?
    /// What each version URL answered. Empty before there is a reason to ask.
    var readings: [String: Reading] = [:]
}

/// Reads ``ReleaseFacts``. Every call to GitHub goes through ``get(_:_:)``,
/// which can only send a `GET`.
struct ReleaseWatchReader: Sendable {
    /// Events a pushed tag sets off. A run someone started by hand isn't the
    /// tag's.
    static let tagEvents: Set<String> = ["push", "create", "release"]
    /// Past runs whose length is looked up.
    static let pastRuns = 5

    /// `gh` with these arguments: stdout, or a ``ReleaseError``.
    let gh: @Sendable (_ args: [String]) async throws -> String

    /// `-f` alone would make `gh` send a `POST`, so the method is always named.
    private func get(_ path: String, _ fields: KeyValuePairs<String, String> = [:]) async throws -> Any {
        let text = try await gh(
            ["api", "--method", "GET", path] + fields.flatMap { ["-f", "\($0.key)=\($0.value)"] })
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else {
            throw ReleaseError("GitHub's answer about \(path) can't be read")
        }
        return json
    }

    /// Nil for a 404.
    private func getIfThere(_ path: String, _ fields: KeyValuePairs<String, String> = [:]) async throws -> Any? {
        do {
            return try await get(path, fields)
        } catch let error as ReleaseError where error.description.contains("HTTP 404") {
            return nil
        }
    }

    // MARK: The tag

    /// The commit `tag` points at, or nil when the repo has no such tag. A
    /// repo that can't be seen is an error: the list of matching tags is then
    /// a 404, and empty when only the tag is missing.
    func tag(_ tag: String, repo: String) async throws -> String? {
        guard let refs = try await get("repos/\(repo)/git/matching-refs/tags/\(Self.escaped(tag))") as? [[String: Any]] else {
            throw ReleaseError("GitHub's answer about the tag \(tag) can't be read")
        }
        guard let ref = refs.first(where: { $0["ref"] as? String == "refs/tags/\(tag)" }) else { return nil }
        // An annotated tag is an object of its own that names a commit, or in
        // theory another tag.
        var object = ref["object"] as? [String: Any]
        for _ in 0..<5 {
            guard let sha = object?["sha"] as? String, let type = object?["type"] as? String else { break }
            if type == "commit" { return sha }
            guard type == "tag" else { break }
            object = (try await get("repos/\(repo)/git/tags/\(sha)") as? [String: Any])?["object"] as? [String: Any]
        }
        throw ReleaseError("the tag \(tag) on GitHub doesn't point at a commit")
    }

    // MARK: Runs

    /// The run of `workflow` the tag started, with its jobs. Two tags can be
    /// on one commit, so both have to match.
    func run(of workflow: String, tag: String, commit: String, repo: String) async throws -> ReleaseFacts.Run? {
        let answer = try await getIfThere(
            "repos/\(repo)/actions/workflows/\(workflow)/runs",
            ["branch": tag, "head_sha": commit, "per_page": "50"])
        guard let answer else { return nil }
        let own = try Self.runs(answer).filter {
            Self.tagEvents.contains($0["event"] as? String ?? "") && $0["head_branch"] as? String == tag
                && ($0["head_sha"] as? String)?.lowercased() == commit.lowercased()
        }
        // A tag deleted and pushed again starts a second run.
        guard var run = own.compactMap(Self.run).max(by: { $0.id < $1.id }) else { return nil }
        run.jobs = try await jobs(of: run.id, repo: repo)
        return run
    }

    /// One run by its number, as it is now (crow#2019).
    func run(_ number: Int, repo: String, withJobs: Bool = true) async throws -> ReleaseFacts.Run {
        guard let json = try await get("repos/\(repo)/actions/runs/\(number)") as? [String: Any], var run = Self.run(json) else {
            throw ReleaseError("GitHub's answer about the run \(number) can't be read")
        }
        if withJobs { run.jobs = try await jobs(of: number, repo: repo) }
        return run
    }

    /// The jobs of the run's latest attempt, with those it didn't run again.
    func jobs(of run: Int, repo: String) async throws -> [ReleaseFacts.Job] {
        var jobs: [ReleaseFacts.Job] = []
        for page in 1...10 {
            guard let answer = try await get(
                "repos/\(repo)/actions/runs/\(run)/jobs", ["filter": "latest", "per_page": "100", "page": "\(page)"])
                as? [String: Any], let batch = answer["jobs"] as? [[String: Any]] else {
                throw ReleaseError("GitHub's answer about the jobs of run \(run) can't be read")
            }
            jobs += batch.compactMap { job in
                guard let name = job["name"] as? String, let status = job["status"] as? String else { return nil }
                return ReleaseFacts.Job(
                    name: name, status: status, conclusion: job["conclusion"] as? String, url: job["html_url"] as? String,
                    ran: (job["runner_name"] as? String)?.isEmpty == false || (job["steps"] as? [Any])?.isEmpty == false,
                    completedAt: Self.date(job["completed_at"]))
            }
            if batch.count < 100 { break }
        }
        return jobs
    }

    /// How long the longest of the workflow's last runs took, in seconds; 0
    /// when it has none.
    ///
    /// From the jobs: GitHub moves a run's `updated_at` again months later.
    func longestRecent(of workflow: String, except run: Int, repo: String) async throws -> Int {
        let answer = try await get(
            "repos/\(repo)/actions/workflows/\(workflow)/runs",
            ["event": "push", "status": "completed", "per_page": "20"])
        let past = try Self.runs(answer).filter { ["success", "failure"].contains($0["conclusion"] as? String ?? "") }
            .compactMap(Self.run).filter { $0.id != run }.prefix(Self.pastRuns)
        var longest = 0
        for run in past {
            guard let started = run.startedAt,
                  let ended = try await jobs(of: run.id, repo: repo).compactMap(\.completedAt).max() else { continue }
            longest = max(longest, Int(ended.timeIntervalSince(started)))
        }
        return longest
    }

    private static func runs(_ answer: Any) throws -> [[String: Any]] {
        guard let runs = (answer as? [String: Any])?["workflow_runs"] as? [[String: Any]] else {
            throw ReleaseError("GitHub's answer about the workflow runs can't be read")
        }
        return runs
    }

    private static func run(_ json: [String: Any]) -> ReleaseFacts.Run? {
        guard let id = json["id"] as? Int, let url = json["html_url"] as? String,
              let status = json["status"] as? String else { return nil }
        return ReleaseFacts.Run(
            id: id, url: url, status: status, conclusion: json["conclusion"] as? String,
            attempt: json["run_attempt"] as? Int ?? 1, startedAt: date(json["run_started_at"]))
    }

    // MARK: The GitHub release

    /// The version's GitHub release and its files; nil when there is none, or
    /// only a draft.
    func published(_ tag: String, repo: String) async throws -> ReleaseFacts.Published? {
        guard let answer = try await getIfThere("repos/\(repo)/releases/tags/\(Self.escaped(tag))") else { return nil }
        guard let json = answer as? [String: Any], let url = json["html_url"] as? String,
              let assets = json["assets"] as? [[String: Any]] else {
            throw ReleaseError("GitHub's answer about the release \(tag) can't be read")
        }
        if json["draft"] as? Bool == true { return nil }
        // A file still being uploaded isn't there yet.
        return .init(url: url, files: Set(assets.filter { ($0["state"] as? String ?? "uploaded") == "uploaded" }
            .compactMap { $0["name"] as? String }))
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? String).flatMap(SharedISO8601.plain.date(from:))
    }

    /// A version can have a `+` in it.
    private static func escaped(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? text
    }
}
