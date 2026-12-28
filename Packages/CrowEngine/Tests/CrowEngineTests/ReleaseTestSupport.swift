import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// A repo with an `origin`, in a temp folder, and a GitHub that knows a pull
/// request for each `(#N)` in a commit's subject. Real git, on invented repos.
final class ReleaseFixture: @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("release-\(UUID().uuidString)")
    var origin: String { root.appendingPathComponent("origin.git").path }
    /// Where commits are made: another machine's clone.
    var work: String { root.appendingPathComponent("work").path }
    /// The clone Crow has, which only sees what was pushed.
    var clone: String { root.appendingPathComponent("clone").path }
    var storeFolder: URL { root.appendingPathComponent("releases") }

    /// Every `git` the planner ran, without the clone.
    var gitRuns: [[String]] { lock.withLock { started } }
    /// Those that have answered.
    var gitAnswers: [[String]] { lock.withLock { answered } }
    private var started: [[String]] = []
    private var answered: [[String]] = []
    private(set) var queries = 0
    var gitHubFails = false
    /// The merged pull requests of a commit, by SHA, when a subject isn't enough.
    var pullRequests: [String: [[String: Any]]] = [:]
    var now = Date(timeIntervalSince1970: 1_780_000_000)
    private let lock = NSLock()

    /// The repos are made once and copied: git takes a second to make them.
    private static let template = Task { () -> URL in
        let made = ReleaseFixture(empty: ())
        try FileManager.default.createDirectory(at: made.root, withIntermediateDirectories: true)
        try await made.git(made.root.path, "init", "--quiet", "--bare", "--initial-branch=main", made.origin)
        try await made.git(made.root.path, "clone", "--quiet", made.origin, made.work)
        try await made.git(made.work, "checkout", "--quiet", "-b", "main")
        try await made.commit("Start")
        try await made.git(made.work, "tag", "v0.5.0")
        try await made.commit("Add retries (#11)")
        try await made.commit("Move the sessions table (#12)")
        try await made.commit("Fix a typo")
        try await made.push()
        try await made.git(made.root.path, "clone", "--quiet", made.origin, made.clone)
        let kept = TestProcess.scratchDirectory("release-template")
        try? FileManager.default.removeItem(at: kept)
        try FileManager.default.copyItem(at: made.root, to: kept)
        return kept
    }

    private init(empty: Void) {}

    init() async throws {
        try FileManager.default.copyItem(at: try await Self.template.value, to: root)
        for folder in [work, clone] {
            try await git(folder, "remote", "set-url", "origin", origin)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func git(_ folder: String, _ args: String...) async throws -> String { try await git(folder, args) }

    func git(_ folder: String, _ args: [String]) async throws -> String {
        let run = await StartWorkProcess.run(
            ["git", "-C", folder, "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
             "-c", "tag.gpgsign=false"] + args,
            env: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"], cwd: nil)
        guard run.exitCode == 0 else { throw ReleaseError("git \(args.joined(separator: " ")): \(run.stderr)") }
        return run.stdout
    }

    @discardableResult
    func commit(_ subject: String) async throws -> String {
        try await git(work, "commit", "--quiet", "--allow-empty", "-m", subject)
        return try await head()
    }

    func head(_ ref: String = "HEAD") async throws -> String {
        try await git(work, "rev-parse", "\(ref)^{commit}").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func push() async throws { try await git(work, "push", "--quiet", "--tags", "origin", "HEAD") }

    func remoteTags() async throws -> String { try await git(clone, "ls-remote", "--tags", "origin") }

    /// The queue the planner fetches in.
    let gate = ChildSpawnFetchGate(retryDelayNanoseconds: 0)
    /// Runs before each `git` of the planner; what it throws is git's failure.
    var beforeGit: (@Sendable ([String]) async throws -> Void)?

    var planner: ReleasePlanner {
        ReleasePlanner(io: .init(
            clone: { [self] repo in repo == "acme/api" ? clone : nil },
            git: { [self] folder, args in
                lock.withLock { started.append(args) }
                try await beforeGit?(args)
                let output = try await git(folder, args)
                lock.withLock { answered.append(args) }
                return output
            },
            gh: { [self] args in try await answer(args.last ?? "") }), fetchGate: gate)
    }

    /// A new one on the same files is a restarted crowd.
    func service() -> ReleaseRPC {
        ReleaseRPC(store: ReleaseStore(directory: storeFolder, log: { _ in }), planner: planner, now: { [self] in now })
    }

    private func answer(_ query: String) async throws -> String {
        lock.withLock { queries += 1 }
        if gitHubFails { throw ReleaseError("gh exited 1: offline") }
        var repository: [String: Any] = ["nameWithOwner": "Acme/api"]
        for match in query.matches(of: /c(\d+):object\(oid:"([0-9a-f]+)"\)/) {
            let sha = String(match.output.2)
            var nodes = pullRequests[sha] ?? []
            let subject = try await git(work, "log", "-1", "--format=%s", sha)
            if nodes.isEmpty, let number = subject.firstMatch(of: /\(#(\d+)\)/).flatMap({ Int($0.output.1) }) {
                nodes = [Self.pullRequest(number, title: "PR \(number)", mergeCommit: sha)]
            }
            repository["c\(match.output.1)"] = ["associatedPullRequests": ["nodes": nodes]]
        }
        let data = try JSONSerialization.data(withJSONObject: ["data": ["repository": repository]])
        return String(decoding: data, as: UTF8.self)
    }

    static func pullRequest(
        _ number: Int, title: String, mergeCommit: String, state: String = "MERGED", base: String = "acme/api"
    ) -> [String: Any] {
        ["number": number, "title": title, "url": "https://github.com/acme/api/pull/\(number)", "state": state,
         "mergedAt": "2026-03-01T10:00:00Z", "mergeCommit": ["oid": mergeCommit], "author": ["login": "sam"],
         "baseRepository": ["nameWithOwner": base]]
    }
}

/// The words `body` was refused with; fails the test when it wasn't.
func refusal(
    _ location: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
) async -> String {
    do {
        try await body()
        Issue.record("nothing was refused", sourceLocation: location)
        return ""
    } catch {
        return error.localizedDescription
    }
}

extension [String: JSONValue] {
    var release: [String: JSONValue] { self["release"]?.objectValue ?? [:] }
    func list(_ key: String) -> [[String: JSONValue]] { self[key]?.arrayValue?.compactMap(\.objectValue) ?? [] }
    func strings(_ key: String) -> [String] { self[key]?.arrayValue?.compactMap(\.stringValue) ?? [] }
}
