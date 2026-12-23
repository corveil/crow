import Foundation
@testable import CrowCodex

/// A scratch Codex `sessions` tree of synthetic rollouts (CROW-1542). Nothing
/// here is copied from a real `~/.codex`: each rollout is one hand-built
/// `session_meta` line plus an optional second line, written under
/// `<tmp>/sessions/YYYY/MM/DD/rollout-<ts>-<id>.jsonl` with a chosen mtime.
final class CodexRolloutFixture {
    let root: URL
    var sessionsDir: String { root.appendingPathComponent("sessions").path }
    var archivedDir: String { root.appendingPathComponent("archived_sessions").path }

    init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-codex-rollouts-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Codex's subagent `source` shapes (`SessionSource` in codex-rs).
    enum Source {
        case cli
        case subagentReview                 // {"subagent":"review"}
        case subagentThreadSpawn(parent: String)
        case internalGuardian               // {"internal":"guardian"}

        var json: Any {
            switch self {
            case .cli: return "cli"
            case .subagentReview: return ["subagent": "review"]
            case .subagentThreadSpawn(let parent):
                return ["subagent": ["thread_spawn": ["parent_thread_id": parent, "depth": 1]]]
            case .internalGuardian: return ["internal": "guardian"]
            }
        }
    }

    /// Write one rollout and return its thread id.
    @discardableResult
    func write(
        id: String = UUID().uuidString.lowercased(),
        cwd: String?,
        provider: String? = "openai",
        source: Source = .cli,
        threadSource: String? = "user",
        sessionID: String? = nil,
        parentThreadID: String? = nil,
        created: Date,
        modified: Date? = nil,
        revertedRolloutID: String? = nil
    ) -> String {
        var payload: [String: Any] = [
            "id": id,
            "session_id": sessionID ?? id,
            "timestamp": Self.iso.string(from: created),
            "originator": "codex_cli_rs",
            "cli_version": "0.166.0",
            "source": source.json,
            "base_instructions": ["text": String(repeating: "x", count: 30_000)],
        ]
        if let cwd { payload["cwd"] = cwd }
        if let provider { payload["model_provider"] = provider }
        if let threadSource { payload["thread_source"] = threadSource }
        if let parentThreadID { payload["parent_thread_id"] = parentThreadID }
        let meta: [String: Any] = ["timestamp": Self.iso.string(from: created), "type": "session_meta", "payload": payload]
        var data = try! JSONSerialization.data(withJSONObject: meta)
        data.append(contentsOf: Array("\n{\"type\":\"event_msg\",\"payload\":{}}\n".utf8))

        let c = Calendar.current.dateComponents([.year, .month, .day], from: created)
        let day = root.appendingPathComponent("sessions")
            .appendingPathComponent(String(format: "%04d", c.year!))
            .appendingPathComponent(String(format: "%02d", c.month!))
            .appendingPathComponent(String(format: "%02d", c.day!))
        try! FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let stamp = Self.fileStamp.string(from: created)
        // A reverted thread's file appends `_<rolloutId>` (codex-rs
        // `RolloutFileName`); `payload.id` stays the thread id.
        let ids = revertedRolloutID.map { "\(id)_\($0)" } ?? id
        let file = day.appendingPathComponent("rollout-\(stamp)-\(ids).jsonl")
        try! data.write(to: file)
        try! FileManager.default.setAttributes(
            [.modificationDate: modified ?? created], ofItemAtPath: file.path)
        return id
    }

    /// Archive thread `id` as Codex 0.171.0 does (probed for crow#1874): its
    /// rollout moves out of the date tree into one flat `archived_sessions`.
    func archive(_ id: String) {
        guard let path = CodexRollout.path(conversationID: id, sessionsDir: sessionsDir) else { return }
        try? FileManager.default.createDirectory(atPath: archivedDir, withIntermediateDirectories: true)
        try! FileManager.default.moveItem(
            atPath: path, toPath: (archivedDir as NSString).appendingPathComponent((path as NSString).lastPathComponent))
    }

    private static var iso: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    private static var fileStamp: DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return f
    }
}
