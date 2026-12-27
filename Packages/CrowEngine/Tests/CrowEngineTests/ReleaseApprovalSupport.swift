import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// A release that can be approved, with real git and an `origin` in a temp
/// folder (crow#2018). Every push in these tests goes there: the address is
/// checked before each.
final class ApprovalFixture: @unchecked Sendable {
    static let release: JSONValue = "acme/api@v0.6.0"
    static let session = "5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21"
    static let recipe = """
        {"tag_starts": [{"workflow": "deploy.yml", "does": "Builds and deploys"}],
         "deploy": {"kind": "github_job", "workflow": "deploy.yml", "job": "Deploy to production"},
         "live": [{"kind": "version_url", "url": "https://api.example.test/version", "field": "version"}], "lane": "acme-prod"}
        """

    let repo: ReleaseFixture
    private(set) var store: ReleaseStore
    private(set) var tagger: ReleaseTagger!
    private(set) var service: ReleaseRPC!

    private let lock = NSLock()
    private var _on = true
    private var _pushes: [[String]] = []
    private var _sleeps: [TimeInterval] = []
    private var blocked: [CheckedContinuation<Void, Never>] = []
    private var _blocking = false

    var on: Bool { get { lock.withLock { _on } } set { lock.withLock { _on = newValue } } }
    var pushes: [[String]] { lock.withLock { _pushes } }
    var sleeps: [TimeInterval] { lock.withLock { _sleeps } }
    /// While true, a countdown waits for ``letGo()``.
    var blocking: Bool { get { lock.withLock { _blocking } } set { lock.withLock { _blocking = newValue } } }
    /// Runs in place of the push; it gets the real one.
    var onPush: (@Sendable (_ real: () async throws -> ReleaseTagger.Push) async throws -> ReleaseTagger.Push)?

    /// Planned, with a draft recipe and its checks passed.
    init(recipe: String? = ApprovalFixture.recipe, checked: Bool = true) async throws {
        repo = try await ReleaseFixture()
        store = ReleaseStore(directory: repo.storeFolder, log: { _ in })
        start()
        if let recipe { _ = try service.setRecipe(["repo": "acme/api", "recipe": try JSONDecoder().decode(JSONValue.self, from: Data(recipe.utf8))]) }
        _ = try await service.plan(["release": Self.release, "session": .string(Self.session)])
        if checked { try note("check", "CI on the commit", "passed") }
    }

    /// A new store, service and tagger on the same files: a restarted crowd.
    /// The old tagger pushes nothing more.
    func restart() async {
        await tagger.stop()
        letGo()
        await tagger.idle()
        store = ReleaseStore(directory: repo.storeFolder, log: { _ in })
        start()
        await tagger.start()
    }

    private func start() {
        let now: @Sendable () -> Date = { [repo] in repo.now }
        let isOn: @Sendable () -> Bool = { [weak self] in self?.on ?? false }
        tagger = ReleaseTagger(
            store: store, planner: repo.planner, watcher: nil,
            io: .init(
                isRepo: { [repo] url, name in url == repo.origin && name == "acme/api" },
                push: { [weak self] clone, args in
                    guard let self else { throw ReleaseError("gone") }
                    return try await self.push(clone, args)
                },
                sleep: { [weak self] in await self?.sleep($0) }),
            isOn: isOn, now: now, log: { _ in })
        service = ReleaseRPC(store: store, planner: repo.planner, tagger: tagger, approving: isOn, now: now)
    }

    private func push(_ clone: String, _ args: [String]) async throws -> ReleaseTagger.Push {
        lock.withLock { _pushes.append(args) }
        // Only ever to the bare repo in the temp folder.
        let url = try await repo.git(clone, "remote", "get-url", "--push", "origin").trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(url == repo.origin && url.hasPrefix(FileManager.default.temporaryDirectory.path))
        let real = {
            let run = await StartWorkProcess.run(
                ["git", "-C", clone] + args, env: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"], cwd: nil)
            return ReleaseTagger.Push(status: run.exitCode, stdout: run.stdout, stderr: run.stderr)
        }
        if let onPush { return try await onPush(real) }
        return await real()
    }

    private func sleep(_ seconds: TimeInterval) async {
        let wait = lock.withLock { () -> Bool in
            _sleeps.append(seconds)
            return _blocking
        }
        if wait { await withCheckedContinuation { next in lock.withLock { blocked.append(next) } } }
        repo.now = repo.now.addingTimeInterval(seconds)
    }

    /// Ends the countdown that waits.
    func letGo() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { blocked = [] }
            _blocking = false
            return blocked
        }
        waiting.forEach { $0.resume() }
    }

    /// Until a countdown waits.
    func counting() async throws {
        for _ in 0..<2_000 {
            if lock.withLock({ !blocked.isEmpty }) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("nothing counts down")
    }

    // MARK: Asking

    var record: ReleaseRecord { try! store.transaction { try $0.record(try ReleaseID("acme/api@v0.6.0"))! } }
    var shown: [String: JSONValue] { try! service.get(["release": Self.release]).release }
    var card: [String: JSONValue] { shown["card"]?.objectValue ?? [:] }
    var approvals: [String: JSONValue] { card["approvals"]?.objectValue ?? [:] }
    var offers: [[String: JSONValue]] { approvals.list("offers") }
    var offerIDs: [String] { offers.compactMap { $0["id"]?.stringValue } }
    var note: String? { approvals["note"]?.stringValue }
    var pushState: String? { approvals["push"]?.objectValue?["state"]?.stringValue }

    func offer(_ kind: String) -> [String: JSONValue]? { offers.first { $0["kind"] == .string(kind) } }
    func locks() -> [String] { offer("tag")?.strings("locks") ?? ["not offered"] }

    /// Presses the button of `offer`, as the page that shows it does.
    @discardableResult
    func approve(_ offer: [String: JSONValue]?) async throws -> [String: JSONValue] {
        let offer = try #require(offer)
        return try await service.approve([
            "release": Self.release, "id": try #require(offer["id"]), "shown": try #require(offer["shown"]),
        ])
    }

    @discardableResult
    func approve(_ kind: String) async throws -> [String: JSONValue] { try await approve(offer(kind)) }

    func note(_ kind: String, _ name: String, _ result: String? = nil, _ words: String? = nil, effects: [String] = [], does: String? = nil) throws {
        var params: [String: JSONValue] = ["release": Self.release, "kind": .string(kind), "name": .string(name)]
        params["result"] = result.map(JSONValue.string)
        params["note"] = words.map(JSONValue.string)
        if !effects.isEmpty { params["effects"] = .array(effects.map(JSONValue.string)) }
        params["does"] = does.map(JSONValue.string)
        _ = try service.note(params)
    }

    /// The recipe is approved, so the tag can be.
    func ready() async throws { try await approve("recipe") }

    /// Every push it ran, and what `origin` has now.
    func tag(on ref: String = "v0.6.0") async throws -> String? {
        let line = try await repo.remoteTags().split(separator: "\n").first { $0.hasSuffix("refs/tags/\(ref)") }
        return line?.split(separator: "\t").first.map(String.init)
    }
}

extension JSONValue: @retroactive ExpressibleByStringLiteral, @retroactive ExpressibleByBooleanLiteral,
    @retroactive ExpressibleByIntegerLiteral, @retroactive ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }
}
