import Foundation
import Testing
@testable import CrowCore

@Suite struct BackfillScannerTests {
    /// Build a temp dev root + a temp Claude projects dir, returning both paths.
    private func makeTree() throws -> (devRoot: String, projects: URL, cleanup: () -> Void) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("backfill-scan-\(UUID().uuidString)", isDirectory: true)
        let devRoot = base.appendingPathComponent("Dev2", isDirectory: true)
        let projects = base.appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(at: devRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        return (devRoot.path, projects, { try? FileManager.default.removeItem(at: base) })
    }

    private func writeTranscript(
        in projects: URL, slug: String, uid: String, cwd: String, branch: String
    ) throws {
        let dir = projects.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = """
        {"type":"mode","sessionId":"\(uid)"}
        {"type":"user","sessionId":"\(uid)","cwd":"\(cwd)","gitBranch":"\(branch)","timestamp":"2026-08-19T00:00:00Z"}
        """
        try body.write(to: dir.appendingPathComponent("\(uid).jsonl"), atomically: true, encoding: .utf8)
    }

    /// Write a Codex rollout — a first-line `session_meta` with cwd/id nested
    /// under `payload`, in the `<YYYY>/<MM>/<DD>` date tree Codex uses.
    private func writeCodexRollout(
        in codexSessions: URL, uid: String, cwd: String
    ) throws {
        let dir = codexSessions.appendingPathComponent("2026/08/19", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = """
        {"timestamp":"2026-08-19T00:00:00Z","type":"session_meta","payload":{"id":"\(uid)","cwd":"\(cwd)","git":{}}}
        {"timestamp":"2026-08-19T00:00:01Z","type":"event_msg","payload":{"type":"task_started"}}
        """
        try body.write(
            to: dir.appendingPathComponent("rollout-2026-08-19T00-00-00-\(uid).jsonl"),
            atomically: true, encoding: .utf8)
    }

    /// Write a Grok transcript — `<enc-cwd>/<session-uuid>/chat_history.jsonl`,
    /// where the directory name is the URL-encoded cwd — plus sibling files that
    /// must be ignored.
    private func writeGrokTranscript(
        in grokSessions: URL, uid: String, cwd: String
    ) throws {
        let sessionDir = grokSessions
            .appendingPathComponent(GrokSessionDir.encode(cwd), isDirectory: true)
            .appendingPathComponent(uid, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let body = """
        {"role":"system","content":"You are Grok"}
        {"role":"user","content":"hi"}
        """
        try body.write(
            to: sessionDir.appendingPathComponent("chat_history.jsonl"),
            atomically: true, encoding: .utf8)
        // Siblings the scanner must NOT pick up.
        try "{}".write(to: sessionDir.appendingPathComponent("events.jsonl"),
                       atomically: true, encoding: .utf8)
        try "{}".write(to: sessionDir.appendingPathComponent("hunk_records.jsonl"),
                       atomically: true, encoding: .utf8)
        try "{}".write(
            to: grokSessions.appendingPathComponent(GrokSessionDir.encode(cwd), isDirectory: true)
                .appendingPathComponent("prompt_history.jsonl"),
            atomically: true, encoding: .utf8)
    }

    @Test func reconstructsHighConfidenceSession() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }

        // A live clone so the repo → owner/repo resolves.
        let clone = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("RadiusMethod/crow", isDirectory: true)
        try FileManager.default.createDirectory(
            at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let cwd = "\(devRoot)/RadiusMethod/crow-1075-session-backfill"
        try writeTranscript(
            in: projects, slug: "slug1", uid: "UID-1", cwd: cwd,
            branch: "feature/crow-1075-session-backfill")

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects,
            gitRemote: { path in
                path.hasSuffix("/RadiusMethod/crow") ? "https://github.com/corveil/crow.git" : nil
            })

        let sessions = await scanner.scan(ledger: LogSyncLedger())
        #expect(sessions.count == 1)
        let s = try #require(sessions.first)
        #expect(s.claudeSessionUID == "UID-1")
        #expect(s.workspace == "RadiusMethod")
        #expect(s.worktreeName == "crow-1075-session-backfill")
        #expect(s.repoName == "crow")
        #expect(s.ownerRepo == "corveil/crow")
        #expect(s.host == "github.com")
        #expect(s.ticketNumber == 1075)
        #expect(s.confidence == .high)
        #expect(s.uploadStatus == .new)
    }

    @Test func orphanSessionOutsideDevRootIsLowConfidence() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        try writeTranscript(
            in: projects, slug: "slug2", uid: "UID-2",
            cwd: "/Users/j/Downloads/scratch", branch: "main")

        let scanner = BackfillScanner(devRoot: devRoot, projectsDir: projects, gitRemote: { _ in nil })
        let sessions = await scanner.scan(ledger: LogSyncLedger())
        let s = try #require(sessions.first { $0.claudeSessionUID == "UID-2" })
        #expect(s.workspace == nil)
        #expect(s.repoName == nil)
        #expect(s.confidence == .low)
    }

    @Test func ledgerStatusIsReconciled() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        try writeTranscript(
            in: projects, slug: "slug3", uid: "UID-3",
            cwd: "\(devRoot)/RadiusMethod/crow-9-x", branch: "feature/crow-9-x")

        var ledger = LogSyncLedger()
        ledger.record(
            key: LogSyncLedger.key(sessionUID: "UID-3", harness: .claude, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))

        let scanner = BackfillScanner(devRoot: devRoot, projectsDir: projects, gitRemote: { _ in nil })
        let sessions = await scanner.scan(ledger: ledger)
        let s = try #require(sessions.first { $0.claudeSessionUID == "UID-3" })
        #expect(s.uploadStatus == .uploaded)
    }

    @Test func reconstructsCodexHighConfidenceSession() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let codex = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("codex-sessions", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: codex) }

        // A live clone so the repo → owner/repo resolves.
        let clone = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("RadiusMethod/crow", isDirectory: true)
        try FileManager.default.createDirectory(
            at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let cwd = "\(devRoot)/RadiusMethod/crow-1089-wire-harness-log-collector"
        try writeCodexRollout(in: codex, uid: "CODEX-UID-1", cwd: cwd)

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, codexSessionsDir: codex,
            gitRemote: { path in
                path.hasSuffix("/RadiusMethod/crow") ? "https://github.com/corveil/crow.git" : nil
            })

        let sessions = await scanner.scan(ledger: LogSyncLedger())
        // Only the Codex rollout — the (empty) Claude projects dir contributes none.
        let s = try #require(sessions.first { $0.claudeSessionUID == "CODEX-UID-1" })
        #expect(s.harness == .codex)
        #expect(s.workspace == "RadiusMethod")
        #expect(s.worktreeName == "crow-1089-wire-harness-log-collector")
        #expect(s.repoName == "crow")
        #expect(s.ownerRepo == "corveil/crow")
        #expect(s.ticketNumber == 1089)
        #expect(s.confidence == .high)
    }

    @Test func codexLedgerStatusKeyedByCodexHarness() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let codex = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("codex-sessions2", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: codex) }
        try writeCodexRollout(in: codex, uid: "CODEX-UID-2", cwd: "\(devRoot)/RadiusMethod/crow-9-x")

        // A Claude ledger entry for the SAME uid must NOT mark the Codex row
        // uploaded — the harness slot distinguishes them.
        var ledger = LogSyncLedger()
        ledger.record(
            key: LogSyncLedger.key(sessionUID: "CODEX-UID-2", harness: .claude, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, codexSessionsDir: codex, gitRemote: { _ in nil })
        let s = try #require(await scanner.scan(ledger: ledger).first { $0.claudeSessionUID == "CODEX-UID-2" })
        #expect(s.uploadStatus == .new) // the Claude-harness entry does not apply

        // Now record it under the CODEX harness — it reconciles.
        var ledger2 = LogSyncLedger()
        ledger2.record(
            key: LogSyncLedger.key(sessionUID: "CODEX-UID-2", harness: .codex, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))
        let s2 = try #require(await scanner.scan(ledger: ledger2).first { $0.claudeSessionUID == "CODEX-UID-2" })
        #expect(s2.uploadStatus == .uploaded)
    }

    // MARK: Grok harness (CROW-1098)

    @Test func reconstructsGrokHighConfidenceSession() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let grok = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("grok-sessions", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: grok) }

        // A live clone so the repo → owner/repo resolves.
        let clone = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("RadiusMethod/crow", isDirectory: true)
        try FileManager.default.createDirectory(
            at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let cwd = "\(devRoot)/RadiusMethod/crow-1098-wire-grok-logs"
        try writeGrokTranscript(in: grok, uid: "GROK-UID-1", cwd: cwd)

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, grokSessionsDir: grok,
            gitRemote: { path in
                path.hasSuffix("/RadiusMethod/crow") ? "https://github.com/corveil/crow.git" : nil
            })

        let sessions = await scanner.scan(ledger: LogSyncLedger())
        // Only the one chat_history.jsonl — siblings and prompt_history are ignored.
        #expect(sessions.count == 1)
        let s = try #require(sessions.first { $0.claudeSessionUID == "GROK-UID-1" })
        #expect(s.harness == .grok)
        #expect(s.cwd == cwd) // recovered by decoding the directory name
        #expect(s.workspace == "RadiusMethod")
        #expect(s.worktreeName == "crow-1098-wire-grok-logs")
        #expect(s.repoName == "crow")
        #expect(s.ownerRepo == "corveil/crow")
        #expect(s.ticketNumber == 1098)
        #expect(s.confidence == .high)
    }

    @Test func grokLedgerStatusKeyedByGrokHarness() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let grok = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("grok-sessions2", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: grok) }
        try writeGrokTranscript(in: grok, uid: "GROK-UID-2", cwd: "\(devRoot)/RadiusMethod/crow-9-x")

        // A Claude ledger entry for the SAME uid must NOT mark the Grok row
        // uploaded — the harness slot distinguishes them.
        var ledger = LogSyncLedger()
        ledger.record(
            key: LogSyncLedger.key(sessionUID: "GROK-UID-2", harness: .claude, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, grokSessionsDir: grok, gitRemote: { _ in nil })
        let s = try #require(await scanner.scan(ledger: ledger).first { $0.claudeSessionUID == "GROK-UID-2" })
        #expect(s.uploadStatus == .new) // the Claude-harness entry does not apply

        // Now record it under the GROK harness — it reconciles.
        var ledger2 = LogSyncLedger()
        ledger2.record(
            key: LogSyncLedger.key(sessionUID: "GROK-UID-2", harness: .grok, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))
        let s2 = try #require(await scanner.scan(ledger: ledger2).first { $0.claudeSessionUID == "GROK-UID-2" })
        #expect(s2.uploadStatus == .uploaded)
    }

    // MARK: Cursor harness (CROW-1095)

    @Test func reconstructsCursorHighConfidenceSession() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let cursorChats = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("cursor-chats", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cursorChats) }

        // A live clone so the repo → owner/repo resolves.
        let clone = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("RadiusMethod/crow", isDirectory: true)
        try FileManager.default.createDirectory(
            at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)

        // The cwd lives in the sibling meta.json; the uid is the `<subId>` dir.
        let cwd = "\(devRoot)/RadiusMethod/crow-1095-wire-cursor-logs"
        _ = try CursorStoreFixture.write(
            dir: cursorChats.appendingPathComponent("chatA/SUBID-1", isDirectory: true),
            agentID: "SUBID-1", cwd: cwd, messages: [#"{"role":"user","content":"hi"}"#])

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, cursorChatsDir: cursorChats,
            gitRemote: { path in
                path.hasSuffix("/RadiusMethod/crow") ? "https://github.com/corveil/crow.git" : nil
            })

        let sessions = await scanner.scan(ledger: LogSyncLedger())
        // Only the Cursor chat — the (empty) Claude/Codex dirs contribute none.
        let s = try #require(sessions.first { $0.claudeSessionUID == "SUBID-1" })
        #expect(s.harness == .cursor)
        #expect(s.workspace == "RadiusMethod")
        #expect(s.worktreeName == "crow-1095-wire-cursor-logs")
        #expect(s.repoName == "crow")
        #expect(s.ownerRepo == "corveil/crow")
        #expect(s.ticketNumber == 1095)
        #expect(s.confidence == .high)
        // The scan is disk-only: the filePath points at the store.db, but cwd/uid
        // came from the dir name + meta.json, never from opening the database.
        #expect(s.filePath.hasSuffix("SUBID-1/store.db"))
    }

    @Test func cursorChatWithoutCwdIsDroppedToLowConfidence() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let cursorChats = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("cursor-chats-2", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cursorChats) }

        // No cwd in meta.json → unattributable → orphan (low), never misfiled.
        _ = try CursorStoreFixture.write(
            dir: cursorChats.appendingPathComponent("chatB/SUBID-2", isDirectory: true),
            agentID: "SUBID-2", cwd: nil, messages: [#"{"role":"user"}"#])

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, cursorChatsDir: cursorChats, gitRemote: { _ in nil })
        let s = try #require(await scanner.scan(ledger: LogSyncLedger())
            .first { $0.claudeSessionUID == "SUBID-2" })
        #expect(s.harness == .cursor)
        #expect(s.cwd == nil)
        #expect(s.workspace == nil)
        #expect(s.confidence == .low)
    }

    // MARK: OpenCode harness (CROW-1096)

#if canImport(SQLite3)
    /// Build an `opencode.db` with one session row (`directory` = cwd; `parentID`
    /// makes it a child) at `dbURL`.
    private func writeOpenCodeSession(
        at dbURL: URL, id: String, cwd: String, parentID: String? = nil
    ) throws {
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try OpenCodeDBFixture.write(at: dbURL.path, sessions: [(id: id, cwd: cwd, parentID: parentID)])
    }

    @Test func reconstructsOpenCodeHighConfidenceSession() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let dbURL = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("oc/opencode.db")
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        // A live clone so the repo → owner/repo resolves.
        let clone = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("RadiusMethod/crow", isDirectory: true)
        try FileManager.default.createDirectory(
            at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let cwd = "\(devRoot)/RadiusMethod/crow-1096-wire-opencode-logs"
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try OpenCodeDBFixture.write(at: dbURL.path, sessions: [
            (id: "ses_OC1", cwd: cwd, parentID: nil),
            // A child session in the same worktree must be excluded (belongs to a parent).
            (id: "ses_OCchild", cwd: cwd, parentID: "ses_OC1"),
        ])

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, openCodeDatabaseURLs: [dbURL],
            gitRemote: { path in
                path.hasSuffix("/RadiusMethod/crow") ? "https://github.com/corveil/crow.git" : nil
            })

        let sessions = await scanner.scan(ledger: LogSyncLedger())
        // Only the top-level session — the child is dropped.
        #expect(sessions.contains { $0.claudeSessionUID == "ses_OCchild" } == false)
        let s = try #require(sessions.first { $0.claudeSessionUID == "ses_OC1" })
        #expect(s.harness == .opencode)
        #expect(s.workspace == "RadiusMethod")
        #expect(s.worktreeName == "crow-1096-wire-opencode-logs")
        #expect(s.repoName == "crow")
        #expect(s.ownerRepo == "corveil/crow")
        #expect(s.ticketNumber == 1096)
        #expect(s.confidence == .high)
        // filePath is the shared database (every OpenCode row points at it).
        #expect(s.filePath == dbURL.path)
    }

    /// The user's database and Crow's are both listed, each row with its own file,
    /// and one that can't be read is said and costs only its own rows (crow#2038).
    @Test func scansEveryOpenCodeDatabaseAndReportsAnUnreadableOne() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let dir = URL(fileURLWithPath: devRoot).deletingLastPathComponent().appendingPathComponent("oc-two")
        defer { try? FileManager.default.removeItem(at: dir) }
        let user = dir.appendingPathComponent("opencode.db"), crow = dir.appendingPathComponent("crow.db")
        let odd = dir.appendingPathComponent("odd.db"), missing = dir.appendingPathComponent("missing.db")
        try writeOpenCodeSession(at: user, id: "ses_user", cwd: "\(devRoot)/RadiusMethod/crow-1-x")
        let cwd = "\(devRoot)/RadiusMethod/crow-2038-y"
        try OpenCodeDBFixture.writeV2(at: crow.path, sessions: [
            (id: "ses_crow", cwd: cwd, parentID: nil), (id: "ses_kid", cwd: cwd, parentID: "ses_crow"),
        ], updated: 9_000)
        try OpenCodeDBFixture.exec(odd.path, "CREATE TABLE something(id TEXT);")

        let problems = ProblemBox()
        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, openCodeDatabaseURLs: [odd, missing, user, crow],
            gitRemote: { _ in nil }, onStoreProblem: { problems.add($0) })
        let sessions = await scanner.scan(ledger: LogSyncLedger())
        #expect(Set(sessions.map(\.claudeSessionUID)) == ["ses_user", "ses_crow"])
        let row = try #require(sessions.first { $0.claudeSessionUID == "ses_crow" })
        #expect(row.filePath == crow.path && row.harness == .opencode)
        #expect(row.ticketNumber == 2038 && row.modifiedAt == 9)
        #expect(problems.all == [OpenCodeStoreProblem(path: odd.path, reason: .unknownLayout(tables: ["something"]))])
    }

    private final class ProblemBox: @unchecked Sendable {
        private let lock = NSLock()
        private var problems: [OpenCodeStoreProblem] = []
        func add(_ problem: OpenCodeStoreProblem) { lock.withLock { problems.append(problem) } }
        var all: [OpenCodeStoreProblem] { lock.withLock { problems } }
    }

    @Test func openCodeLedgerStatusKeyedByOpenCodeHarness() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let dbURL = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("oc2/opencode.db")
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
        try writeOpenCodeSession(at: dbURL, id: "ses_OC2", cwd: "\(devRoot)/RadiusMethod/crow-9-x")

        // A Codex ledger entry for the SAME uid must NOT mark the OpenCode row
        // uploaded — the harness slot distinguishes them.
        var ledger = LogSyncLedger()
        ledger.record(
            key: LogSyncLedger.key(sessionUID: "ses_OC2", harness: .codex, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, openCodeDatabaseURLs: [dbURL], gitRemote: { _ in nil })
        let s = try #require(await scanner.scan(ledger: ledger).first { $0.claudeSessionUID == "ses_OC2" })
        #expect(s.uploadStatus == .new) // the Codex-harness entry does not apply

        var ledger2 = LogSyncLedger()
        ledger2.record(
            key: LogSyncLedger.key(sessionUID: "ses_OC2", harness: .opencode, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))
        let s2 = try #require(await scanner.scan(ledger: ledger2).first { $0.claudeSessionUID == "ses_OC2" })
        #expect(s2.uploadStatus == .uploaded)
    }
#endif

    // MARK: - Antigravity (CROW-1107)

    /// Write an Antigravity durable transcript at
    /// `<brain>/<conv-id>/.system_generated/logs/transcript_full.jsonl`, plus the
    /// truncated sibling `transcript.jsonl` the scanner must ignore.
    private func writeAntigravityTranscript(in brainDir: URL, conversationID: String) throws {
        let logs = brainDir
            .appendingPathComponent(conversationID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try """
        {"step_index":0,"type":"user","source":"user","status":"ok","created_at":"2026-08-24T00:00:00Z"}
        {"step_index":1,"type":"model","source":"agent","status":"ok","created_at":"2026-08-24T00:00:01Z"}
        """.write(to: logs.appendingPathComponent("transcript_full.jsonl"),
                  atomically: true, encoding: .utf8)
        // The known-buggy truncated sibling — must NOT be picked up.
        try "{}".write(to: logs.appendingPathComponent("transcript.jsonl"),
                       atomically: true, encoding: .utf8)
    }

    @Test func reconstructsAntigravityViaRuntimeMap() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let brain = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("agy-brain", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: brain) }

        // A live clone so the repo → owner/repo resolves.
        let clone = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("RadiusMethod/crow", isDirectory: true)
        try FileManager.default.createDirectory(
            at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let cwd = "\(devRoot)/RadiusMethod/crow-1107-wire-antigravity-collector"
        try writeAntigravityTranscript(in: brain, conversationID: "CONV-1")

        // The runtime map supplies the cwd the transcript itself lacks.
        let map = AntigravityConversationMap(conversations: [
            "CONV-1": .init(worktreePath: cwd),
        ])
        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects,
            antigravityBrainDir: brain, antigravityMap: map,
            gitRemote: { path in
                path.hasSuffix("/RadiusMethod/crow") ? "https://github.com/corveil/crow.git" : nil
            })

        let sessions = await scanner.scan(ledger: LogSyncLedger())
        // Only the one transcript_full.jsonl — the truncated sibling is ignored.
        #expect(sessions.count == 1)
        let s = try #require(sessions.first { $0.claudeSessionUID == "CONV-1" })
        #expect(s.harness == .antigravity)
        #expect(s.cwd == cwd)             // recovered from the runtime map, not the file
        #expect(s.workspace == "RadiusMethod")
        #expect(s.worktreeName == "crow-1107-wire-antigravity-collector")
        #expect(s.repoName == "crow")
        #expect(s.ownerRepo == "corveil/crow")
        #expect(s.ticketNumber == 1107)
        #expect(s.confidence == .high)
    }

    @Test func antigravityWithNoMapEntryIsLowConfidenceOrphan() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let brain = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("agy-brain2", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: brain) }
        try writeAntigravityTranscript(in: brain, conversationID: "CONV-ORPHAN")

        // Empty map → the transcript's cwd stays unknown → orphan, never guessed.
        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, antigravityBrainDir: brain,
            gitRemote: { _ in nil })
        let s = try #require(
            await scanner.scan(ledger: LogSyncLedger()).first { $0.claudeSessionUID == "CONV-ORPHAN" })
        #expect(s.harness == .antigravity)
        #expect(s.cwd == nil)
        #expect(s.workspace == nil)
        #expect(s.repoName == nil)
        #expect(s.confidence == .low)
    }

    // MARK: Muse harness (CROW-1106)

    /// Write a Muse journal — `<YYYY>/<MM>/<DD>/<id>/session.jsonl`, whose line-1
    /// `runtime.session.metadata` record carries the cwd at
    /// `payload.record.workspace_root` — plus a nested `subagent/` child journal
    /// that the scanner must NOT pick up (a different session).
    private func writeMuseJournal(
        in museSessions: URL, uid: String, cwd: String, childUID: String? = nil
    ) throws {
        let sessionDir = museSessions
            .appendingPathComponent("2026/08/24", isDirectory: true)
            .appendingPathComponent(uid, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let body = """
        {"type":"runtime.session.metadata","payload":{"record":{"session_id":"\(uid)","workspace_root":"\(cwd)"}}}
        {"type":"runtime.event","payload":{"event":{"kind":"message"}}}
        """
        try body.write(
            to: sessionDir.appendingPathComponent("session.jsonl"),
            atomically: true, encoding: .utf8)
        // A nested subagent child session — skipped for v1 (its cwd is the parent's).
        if let childUID {
            let childDir = sessionDir
                .appendingPathComponent("subagent", isDirectory: true)
                .appendingPathComponent(childUID, isDirectory: true)
            try FileManager.default.createDirectory(at: childDir, withIntermediateDirectories: true)
            try body.write(
                to: childDir.appendingPathComponent("session.jsonl"),
                atomically: true, encoding: .utf8)
        }
    }

    @Test func reconstructsMuseHighConfidenceSession() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let muse = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("muse-sessions", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: muse) }

        // A live clone so the repo → owner/repo resolves.
        let clone = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("RadiusMethod/crow", isDirectory: true)
        try FileManager.default.createDirectory(
            at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let cwd = "\(devRoot)/RadiusMethod/crow-1106-wire-muse-collector"
        // Include a subagent child that must be excluded.
        try writeMuseJournal(in: muse, uid: "MUSE-UID-1", cwd: cwd, childUID: "CHILD-1")

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, museSessionsDir: muse,
            gitRemote: { path in
                path.hasSuffix("/RadiusMethod/crow") ? "https://github.com/corveil/crow.git" : nil
            })

        let sessions = await scanner.scan(ledger: LogSyncLedger())
        // Only the top-level session.jsonl — the subagent child is skipped.
        #expect(sessions.count == 1)
        let s = try #require(sessions.first { $0.claudeSessionUID == "MUSE-UID-1" })
        #expect(s.harness == .muse)
        #expect(s.cwd == cwd) // recovered from the line-1 metadata record
        #expect(s.workspace == "RadiusMethod")
        #expect(s.worktreeName == "crow-1106-wire-muse-collector")
        #expect(s.repoName == "crow")
        #expect(s.ownerRepo == "corveil/crow")
        #expect(s.ticketNumber == 1106)
        #expect(s.confidence == .high)
        // The subagent child never reconstructs as its own row.
        #expect(sessions.allSatisfy { $0.claudeSessionUID != "CHILD-1" })
    }

    @Test func museLedgerStatusKeyedByMuseHarness() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let muse = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("muse-sessions2", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: muse) }
        try writeMuseJournal(in: muse, uid: "MUSE-UID-2", cwd: "\(devRoot)/RadiusMethod/crow-9-x")

        // A Claude ledger entry for the SAME uid must NOT mark the Muse row
        // uploaded — the harness slot distinguishes them.
        var ledger = LogSyncLedger()
        ledger.record(
            key: LogSyncLedger.key(sessionUID: "MUSE-UID-2", harness: .claude, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, museSessionsDir: muse, gitRemote: { _ in nil })
        let s = try #require(await scanner.scan(ledger: ledger).first { $0.claudeSessionUID == "MUSE-UID-2" })
        #expect(s.uploadStatus == .new) // the Claude-harness entry does not apply

        // Now record it under the MUSE harness — it reconciles.
        var ledger2 = LogSyncLedger()
        ledger2.record(
            key: LogSyncLedger.key(sessionUID: "MUSE-UID-2", harness: .muse, kind: .sessionTranscript),
            entry: .init(status: .uploaded, sha256: "s", sizeBytes: 1, at: 1))
        let s2 = try #require(await scanner.scan(ledger: ledger2).first { $0.claudeSessionUID == "MUSE-UID-2" })
        #expect(s2.uploadStatus == .uploaded)
    }

    /// A Muse journal whose head carries no readable `workspace_root` reconstructs
    /// as a low-confidence orphan — never guessed, never a misattributed link (the
    /// unverified-key fail-safe, CROW-1106).
    @Test func museJournalWithoutWorkspaceRootIsLowConfidence() async throws {
        let (devRoot, projects, cleanup) = try makeTree()
        defer { cleanup() }
        let muse = URL(fileURLWithPath: devRoot)
            .deletingLastPathComponent().appendingPathComponent("muse-sessions3", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: muse) }

        let sessionDir = muse.appendingPathComponent("2026/08/24/MUSE-UID-3", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        // No workspace_root anywhere (e.g. the real Muse key differs from our guess).
        try "{\"type\":\"runtime.session.metadata\",\"payload\":{\"record\":{}}}\n"
            .write(to: sessionDir.appendingPathComponent("session.jsonl"),
                   atomically: true, encoding: .utf8)

        let scanner = BackfillScanner(
            devRoot: devRoot, projectsDir: projects, museSessionsDir: muse, gitRemote: { _ in nil })
        let s = try #require(await scanner.scan(ledger: LogSyncLedger()).first { $0.claudeSessionUID == "MUSE-UID-3" })
        #expect(s.harness == .muse)
        #expect(s.cwd == nil)
        #expect(s.workspace == nil)
        #expect(s.repoName == nil)
        #expect(s.confidence == .low) // attributed but unlinked — never guessed
    }

    @Test func summaryCountsByTier() {
        let sessions = [
            BackfillSession(claudeSessionUID: "a", filePath: "", slug: "", confidence: .high, uploadStatus: .uploaded),
            BackfillSession(claudeSessionUID: "b", filePath: "", slug: "", confidence: .high, uploadStatus: .new),
            BackfillSession(claudeSessionUID: "c", filePath: "", slug: "", confidence: .medium, uploadStatus: .new),
            BackfillSession(claudeSessionUID: "d", filePath: "", slug: "", confidence: .low, uploadStatus: .new),
        ]
        let sum = BackfillSummary(sessions: sessions)
        #expect(sum.total == 4)
        #expect(sum.uploaded == 1)
        #expect(sum.linkable == 2)
        #expect(sum.repoOnly == 1)
        #expect(sum.orphan == 1)
    }
}
