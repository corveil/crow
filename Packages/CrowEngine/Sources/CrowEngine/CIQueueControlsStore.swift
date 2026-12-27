import CrowCore
import CrowIPC
import Foundation

/// The per-repo queue files, `{devRoot}/.claude/ci-queues/{owner}-{name}.json`:
/// the same files `/crow-ci-queue` reads (`repo`, `add`, `order`, `hold`), plus
/// the controller's fields (`run`, `manual`, `stopped`, `holder`).
///
/// A write is a read-modify-write of the JSON object, so a field this type
/// doesn't know is kept. A malformed file throws on load: a queue file that's
/// silently ignored would release PRs the operator held, so the controller
/// makes no writes in that repo until it's fixed (as `queue.sh` refuses).
public struct CIQueueControlsStore: Sendable {
    public let directory: URL

    public init(devRoot: String) {
        directory = URL(fileURLWithPath: devRoot).appendingPathComponent(".claude/ci-queues")
    }

    public init(directory: URL) {
        self.directory = directory
    }

    public struct LoadError: LocalizedError, CustomStringConvertible, Equatable {
        public let description: String
        public var errorDescription: String? { description }
    }

    public static func isRepoSlug(_ repo: String) -> Bool {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
                && part.allSatisfy { $0.isLetter || $0.isNumber || "_.-".contains($0) }
        }
    }

    public func fileURL(repo: String) -> URL {
        directory.appendingPathComponent(repo.lowercased().replacingOccurrences(of: "/", with: "-") + ".json")
    }

    /// The repo's controls; nil when it has no queue file.
    public func load(repo: String) throws -> CIQueueControls? {
        let url = fileURL(repo: repo)
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            var controls = try JSONDecoder().decode(CIQueueControls.self, from: data)
            controls.repo = controls.repo.lowercased()
            return controls
        } catch {
            throw LoadError(description: "queue file \(url.path) must be {\"repo\": \"owner/name\", "
                + "\"order\": [PR numbers], \"hold\": [...], \"run\": [...], \"manual\": [...], "
                + "\"stopped\": true|false}")
        }
    }

    /// Read-modify-write one repo's file.
    public func update(repo: String, _ mutate: (inout CIQueueControls) -> Void) throws {
        let url = fileURL(repo: repo)
        var raw: [String: Any] = [:]
        if let data = try? Data(contentsOf: url) {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LoadError(description: "queue file \(url.path) is not a JSON object — fix or delete it")
            }
            raw = obj
        }
        var controls = try load(repo: repo) ?? CIQueueControls(repo: repo.lowercased())
        mutate(&controls)
        raw["repo"] = controls.repo
        raw["add"] = controls.add
        raw["order"] = controls.order
        raw["hold"] = controls.hold
        raw["run"] = controls.run
        raw["manual"] = controls.manual
        raw["stopped"] = controls.stopped
        raw["holder"] = controls.holder ?? NSNull()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Status

extension CIQueueController {
    /// `get-ci-queue` / `crow ci-queue status`. `repo` narrows it to one.
    public func statusJSON(repo filter: String? = nil) -> JSONValue {
        let filter = filter?.lowercased()
        var repos: [JSONValue] = []
        for repo in runtimes.keys.sorted() where filter == nil || filter == repo {
            guard let rt = runtimes[repo], rt.state != nil || rt.error != nil else { continue }
            repos.append(repoJSON(repo, rt))
        }
        let ignoredJSON: [JSONValue] = currentIgnored(filter: filter).map {
            .object(["url": .string($0.url), "reason": .string($0.reason)])
        }
        let enabled = enabledProvider()
        return .object([
            "enabled": .bool(enabled),
            "auto_merge_watcher_enabled": .bool(autoMergeWatcherEnabledProvider()),
            "respond_to_failed_checks": .bool(respondToFailedChecksProvider()),
            "repos": .array(repos),
            "ignored": .array(ignoredJSON),
            "decisions": .array(runtimes.keys.sorted()
                .filter { filter == nil || filter == $0 }
                .flatMap { repo in (runtimes[repo].map { Array($0.decisions.values) } ?? []).sorted { $0.id < $1.id } }
                .map(Self.decisionJSON)),
        ])
    }

    private func repoJSON(_ repo: String, _ rt: Runtime) -> JSONValue {
        let controls = (try? store.load(repo: repo)) ?? nil
        var o: [String: JSONValue] = [
            "repo": .string(repo),
            "stopped": .bool(controls?.stopped ?? false),
            "checked_at": rt.checkedAt.map { .string(Self.iso($0)) } ?? .null,
            "queue_file": .string(store.fileURL(repo: repo).path),
            "order": .array((controls?.order ?? []).map { .int($0) }),
            "events": .array(rt.events.suffix(10).reversed().map {
                .object(["at": .string(Self.iso($0.at)), "text": .string($0.text)])
            }),
            "decisions": .array(rt.decisions.values.sorted { $0.id < $1.id }.map(Self.decisionJSON)),
        ]
        if let error = rt.error { o["error"] = .string(error) }
        if let adv = rt.advancing {
            o["advancing"] = .object([
                "pr": .int(adv.pr), "phase": .string(adv.phase.rawValue), "since": .string(Self.iso(adv.since)),
            ])
        } else {
            o["advancing"] = .null
        }
        guard let state = rt.state else { return .object(o) }
        o["holder"] = state.holder.map { item in
            var h = Self.itemJSON(item)
            if case .object(var obj) = h {
                obj["reason"] = .string(state.holderReason ?? "")
                h = .object(obj)
            }
            return h
        } ?? .null
        o["next"] = state.next.map { .int($0.number) } ?? .null
        o["queue"] = .array(state.queue.map(Self.itemJSON))
        o["to_strip"] = .array(state.toStrip.map { .int($0) })
        o["held"] = .array(state.queue.filter(\.held).map { .int($0.number) })
        o["manual_merge"] = .array(state.manualMerge.map(Self.itemJSON))
        o["let_run"] = .array(state.letRun.map(Self.itemJSON))
        o["done"] = .array(state.done.map { .object(["number": .int($0.number), "state": .string($0.state)]) })
        o["unreadable"] = .array(state.unreadable.map {
            .object(["number": .int($0.tracked.number), "url": .string($0.tracked.url),
                     "error": .string($0.error ?? "")])
        })
        o["foreign_labeled"] = rt.foreign.map { list in
            .array(list.map {
                .object(["number": .int($0.number), "title": .string($0.title), "url": .string($0.url),
                         "author": $0.author.map { .string($0) } ?? .null])
            })
        } ?? .null
        return .object(o)
    }

    static func itemJSON(_ item: CIQueueItem) -> JSONValue {
        let pr = item.pr
        var run: JSONValue = .null
        if let r = pr.run {
            run = .object([
                "state": .string(r.state.rawValue),
                "url": r.url.map { .string($0) } ?? .null,
                "workflow": r.workflow.map { .string($0) } ?? .null,
                "created_at": r.createdAt.map { .string(iso($0)) } ?? .null,
                "completed_at": r.completedAt.map { .string(iso($0)) } ?? .null,
                "failed_checks": .array(r.failedChecks.map { .string($0) }),
            ])
        }
        return .object([
            "number": .int(pr.number),
            "title": .string(pr.title),
            "url": .string(pr.url),
            "ready": .bool(item.ready),
            "reasons": .array(item.reasons.map { .string($0) }),
            "held": .bool(item.held),
            "full_label": .bool(pr.fullLabel),
            "labeled_by": pr.labeledBy.map { .string($0) } ?? .null,
            "labeled_at": pr.labeledAt.map { .string(iso($0)) } ?? .null,
            "merge_state": pr.mergeState.map { .string($0) } ?? .null,
            "head": .string(pr.head),
            "run": run,
            "session": .object([
                "id": .string(item.session.id.uuidString),
                "name": .string(item.session.name),
                "status": .string(item.session.status),
                "merge_setting": item.session.mergeSetting.map { .string($0.rawValue) } ?? .null,
            ]),
        ])
    }

    static func decisionJSON(_ d: CIQueueDecision) -> JSONValue {
        .object([
            "id": .string(d.id),
            "kind": .string(d.kind.rawValue),
            "repo": .string(d.repo),
            "pr": .int(d.pr),
            "url": .string(d.url),
            "title": .string(d.title),
            "body": .string(d.body),
            "actions": .array(d.actions.map(\.json)),
        ])
    }

    nonisolated static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}
