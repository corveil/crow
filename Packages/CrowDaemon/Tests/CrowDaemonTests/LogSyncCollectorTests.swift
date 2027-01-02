import Foundation
import Testing
import CrowCore
import CrowPersistence
@testable import CrowDaemon
#if canImport(SQLite3)
import SQLite3
#endif

@Suite struct LogSyncCollectorTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("logsync-collector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: Reference resolution (op:// vs plaintext)

    @Test func resolvesPlaintextRefLiterally() {
        #expect(LogSyncCollector.resolveRef("sk-citadel-abc", resolveSecret: { _ in nil }) == "sk-citadel-abc")
    }

    @Test func resolvesOpReference() {
        let key = LogSyncCollector.resolveRef("op://vault/corveil/key") { $0 == "op://vault/corveil/key" ? "RESOLVED" : nil }
        #expect(key == "RESOLVED")
    }

    @Test func blankOrUnresolvableRefIsNil() {
        #expect(LogSyncCollector.resolveRef("   ", resolveSecret: { _ in nil }) == nil)
        #expect(LogSyncCollector.resolveRef("op://missing", resolveSecret: { _ in nil }) == nil)
    }

    // MARK: Upload destination + credential come ONLY from the gateway (CROW-1070)

    /// An opted-in Corveil-upload workspace. The upload destination and the
    /// credential come only from the workspace's own **local-only** `gateway`;
    /// no browser-writable field on `WorkspaceInfo` can supply or redirect them.
    private func corveilWorkspace(gateway: WorkspaceGateway?) -> WorkspaceInfo {
        WorkspaceInfo(name: "Corveil", uploadSessionLogs: true, gateway: gateway)
    }

    @Test func resolvedUploadComesFromTheGateway() {
        let gw = WorkspaceGateway(
            baseURL: "https://corveil.io",
            customHeaders: ["x-citadel-api-key": "Bearer sk-real"])
        let upload = LogSyncCollector.resolvedUpload(
            for: corveilWorkspace(gateway: gw), resolveSecret: { _ in nil })
        #expect(upload?.baseURL == "https://corveil.io")
        #expect(upload?.apiKey == "sk-real") // Bearer stripped for the uploader to re-wrap
    }

    @Test func noGatewayResolvesToNil() {
        // THE security invariant: the local-only gateway is the sole source of an
        // upload destination. With no gateway to reuse, `resolvedUpload` is nil and
        // nothing uploads — a browser-writable workspace field alone can never
        // supply a credential-bearing destination.
        #expect(LogSyncCollector.resolvedUpload(
            for: corveilWorkspace(gateway: nil), resolveSecret: { _ in nil }) == nil)
    }

    @Test func emptyGatewayOrMissingKeyResolvesToNil() {
        // An empty gateway has nothing to reuse.
        #expect(LogSyncCollector.resolvedUpload(
            for: corveilWorkspace(gateway: WorkspaceGateway(baseURL: "", customHeaders: [:])),
            resolveSecret: { _ in nil }) == nil)
        // A gateway with a base URL but no recognizable Corveil key can't authenticate.
        let noKey = WorkspaceGateway(baseURL: "https://corveil.io", customHeaders: ["X-Other": "v"])
        #expect(LogSyncCollector.resolvedUpload(
            for: corveilWorkspace(gateway: noKey), resolveSecret: { _ in nil }) == nil)
    }

    // MARK: Gateway credential reuse (CROW-1066)

    @Test func stripBearerRemovesSchemeCaseInsensitively() {
        #expect(LogSyncCollector.stripBearer("Bearer sk-1") == "sk-1")
        #expect(LogSyncCollector.stripBearer("bearer sk-2") == "sk-2")
        #expect(LogSyncCollector.stripBearer("  Bearer   sk-3 ") == "sk-3")
        // No scheme — returned trimmed but otherwise untouched.
        #expect(LogSyncCollector.stripBearer("sk-4") == "sk-4")
        // "bearerish" is not the scheme (no space) — left alone.
        #expect(LogSyncCollector.stripBearer("bearerish") == "bearerish")
    }

    @Test func corveilAPIKeyFromCitadelHeaderStripsBearer() {
        let gw = WorkspaceGateway(
            baseURL: "https://gw.example",
            customHeaders: ["x-citadel-api-key": "Bearer sk-citadel-abc"])
        #expect(LogSyncCollector.corveilAPIKey(from: gw, resolveSecret: { _ in nil }) == "sk-citadel-abc")
    }

    @Test func corveilAPIKeyResolvesOpReferenceHeader() {
        let gw = WorkspaceGateway(
            baseURL: "https://gw.example",
            customHeaders: ["X-Citadel-Api-Key": "op://Vault/Citadel/key"])
        let key = LogSyncCollector.corveilAPIKey(from: gw) { $0 == "op://Vault/Citadel/key" ? "Bearer sk-resolved" : nil }
        #expect(key == "sk-resolved") // header name matched case-insensitively; op resolved; Bearer stripped
    }

    @Test func corveilAPIKeyPrefersCitadelOverGenericHeaders() {
        let gw = WorkspaceGateway(
            baseURL: "https://gw.example",
            customHeaders: ["authorization": "Bearer generic", "x-citadel-api-key": "Bearer citadel"])
        #expect(LogSyncCollector.corveilAPIKey(from: gw, resolveSecret: { _ in nil }) == "citadel")
    }

    @Test func corveilAPIKeyFallsBackToAuthorizationHeader() {
        let gw = WorkspaceGateway(
            baseURL: "https://gw.example",
            customHeaders: ["Authorization": "Bearer sk-auth"])
        #expect(LogSyncCollector.corveilAPIKey(from: gw, resolveSecret: { _ in nil }) == "sk-auth")
    }

    @Test func corveilAPIKeyNilWhenNoKnownHeader() {
        let gw = WorkspaceGateway(
            baseURL: "https://gw.example",
            customHeaders: ["X-Some-Other": "value"])
        #expect(LogSyncCollector.corveilAPIKey(from: gw, resolveSecret: { _ in nil }) == nil)
        // Unresolvable op:// reference in the credential header ⇒ nil, not a broken key.
        let gw2 = WorkspaceGateway(
            baseURL: "https://gw.example",
            customHeaders: ["x-citadel-api-key": "op://missing"])
        #expect(LogSyncCollector.corveilAPIKey(from: gw2, resolveSecret: { _ in nil }) == nil)
    }

    // MARK: File resolution

    @Test func resolveFilesForDirectorySortsByMtimeAndFiltersExtension() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.jsonl")
        let b = dir.appendingPathComponent("b.jsonl")
        let other = dir.appendingPathComponent("notes.txt")
        try "1".write(to: a, atomically: true, encoding: .utf8)
        try "2".write(to: b, atomically: true, encoding: .utf8)
        try "x".write(to: other, atomically: true, encoding: .utf8)
        // Make `a` older than `b`.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: a.path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2000)], ofItemAtPath: b.path)

        let source = AgentLogSource.directory(dir.path, format: .jsonl, fileExtension: "jsonl")
        let files = LogSyncCollector.resolveFiles(source)
        #expect(files.map(\.lastPathComponent) == ["a.jsonl", "b.jsonl"]) // oldest first, .txt excluded
    }

    @Test func resolveFilesForSpecificFile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("x.jsonl")
        try "1".write(to: f, atomically: true, encoding: .utf8)
        #expect(LogSyncCollector.resolveFiles(.file(f.path, format: .jsonl)).count == 1)
        // A directory passed as a .file source resolves to nothing.
        #expect(LogSyncCollector.resolveFiles(.file(dir.path, format: .jsonl)).isEmpty)
        // A missing file resolves to nothing.
        #expect(LogSyncCollector.resolveFiles(.file(dir.appendingPathComponent("nope").path, format: .jsonl)).isEmpty)
    }

    @Test func agentSessionIDOnlyForSingleFile() {
        let one = [URL(fileURLWithPath: "/x/834fd01d.jsonl")]
        #expect(LogSyncCollector.agentSessionID(from: one) == "834fd01d")
        let many = [URL(fileURLWithPath: "/x/a.jsonl"), URL(fileURLWithPath: "/x/b.jsonl")]
        #expect(LogSyncCollector.agentSessionID(from: many) == nil)
        #expect(LogSyncCollector.agentSessionID(from: []) == nil)
    }

    // MARK: cwd-filtered resolution (CROW-1089 — Codex global store)

    /// A recursive, cwd-filtered directory source (the Codex shape) keeps only the
    /// rollouts whose recorded `cwd` matches the worktree, across the date tree.
    @Test func resolveFilesAppliesCwdFilterRecursively() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let day = dir.appendingPathComponent("2026/08/19", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)

        func rollout(_ name: String, cwd: String?) throws -> URL {
            let url = day.appendingPathComponent(name)
            let head = cwd.map {
                "{\"type\":\"session_meta\",\"payload\":{\"id\":\"x\",\"cwd\":\"\($0)\"}}\n"
            } ?? "{\"type\":\"session_meta\",\"payload\":{\"id\":\"x\"}}\n"
            try head.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        let mine = try rollout("rollout-mine.jsonl", cwd: "/dev/ws/repo-1089")
        _ = try rollout("rollout-other.jsonl", cwd: "/dev/ws/repo-999")
        _ = try rollout("rollout-nocwd.jsonl", cwd: nil) // unattributable → dropped
        // A non-rollout `.jsonl` with a matching cwd must still be excluded by the
        // `rollout-` name prefix — keeps the live path in lockstep with backfill
        // (CROW-1089), even if Codex ever drops other jsonl beside its rollouts.
        _ = try rollout("history.jsonl", cwd: "/dev/ws/repo-1089")

        let source = AgentLogSource.directory(
            dir.path, format: .logDir, fileExtension: "jsonl",
            fileNamePrefix: "rollout-", recursive: true, cwdFilter: "/dev/ws/repo-1089")
        let files = LogSyncCollector.resolveFiles(source)
        #expect(files.map(\.lastPathComponent) == [mine.lastPathComponent])
    }

    @Test func applyingCwdFilterDropsUnattributableAndNoOpsWhenNil() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.jsonl")
        try "{\"cwd\":\"/dev/ws/repo-1\"}\n".write(to: a, atomically: true, encoding: .utf8)
        let b = dir.appendingPathComponent("b.jsonl")
        try "{\"type\":\"x\"}\n".write(to: b, atomically: true, encoding: .utf8) // no cwd

        // nil filter is a no-op (Claude path): both survive.
        #expect(LogSyncCollector.applyingCwdFilter([a, b], nil).count == 2)
        // A concrete filter keeps only the match; the cwd-less file is dropped.
        let kept = LogSyncCollector.applyingCwdFilter([a, b], "/dev/ws/repo-1")
        #expect(kept.map(\.lastPathComponent) == ["a.jsonl"])
        // A blank filter matches nothing (never "match everything").
        #expect(LogSyncCollector.applyingCwdFilter([a, b], "   ").isEmpty)
    }

    // MARK: cwd-filtered resolution — Cursor sqlite store (CROW-1095)

    /// A Cursor `.sqlite` source reads the cwd from the **sibling `meta.json`**
    /// (via `CursorStore.recordedCwd`), not the transcript head, so the filter and
    /// `resolveFiles` both keep only the store.db whose chat ran in this worktree,
    /// and the `-wal`/`-shm` siblings never leak in.
    @Test func resolveFilesSqliteKeepsCwdMatchingStoreDBs() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        func chat(_ name: String, cwd: String?) throws -> URL {
            let sub = dir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let db = sub.appendingPathComponent("store.db")
            try Data("x".utf8).write(to: db)
            // Siblings that must be excluded by the `db` extension filter.
            try Data("w".utf8).write(to: sub.appendingPathComponent("store.db-wal"))
            try Data("s".utf8).write(to: sub.appendingPathComponent("store.db-shm"))
            if let cwd {
                try #"{"cwd":"\#(cwd)"}"#.write(
                    to: sub.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
            }
            return db
        }
        let mine = try chat("chatA/s1", cwd: "/dev/ws/repo-1095")
        _ = try chat("chatB/s2", cwd: "/dev/ws/repo-999")   // other worktree
        _ = try chat("chatC/s3", cwd: nil)                  // no cwd → unattributable

        let source = AgentLogSource.directory(
            dir.path, format: .sqlite, fileExtension: "db",
            recursive: true, cwdFilter: "/dev/ws/repo-1095")
        // Exactly the one matching store.db — the -wal/-shm siblings, the other
        // worktree's chat, and the unattributable chat are all excluded. Compare by
        // suffix so the enumerator's `/private/var` symlink resolution doesn't
        // spuriously differ from `mine`'s `/var` path.
        let resolved = LogSyncCollector.resolveFiles(source)
        #expect(resolved.count == 1)
        #expect(resolved.first?.lastPathComponent == "store.db")
        #expect(resolved.first?.path.hasSuffix("chatA/s1/store.db") == true)
        #expect(mine.lastPathComponent == "store.db")

        // recordedCwd dispatches on format: `.sqlite` → sibling meta.json.
        #expect(LogSyncCollector.recordedCwd(of: mine, format: .sqlite) == "/dev/ws/repo-1095")
        let noMeta = dir.appendingPathComponent("chatC/s3/store.db")
        #expect(LogSyncCollector.recordedCwd(of: noMeta, format: .sqlite) == nil)
    }

    /// `agentSessionID` for a single Cursor store is the parent `<subId>` dir (the
    /// chat's agentId), since the file stem "store" identifies nothing.
    @Test func agentSessionIDForCursorStoreIsParentDir() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("chatA/SUBID-9", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let db = sub.appendingPathComponent("store.db")
        try Data("x".utf8).write(to: db)
        #expect(LogSyncCollector.agentSessionID(from: [db]) == "SUBID-9")
    }

    /// The quiet-period `newestModification` must see a SQLite `-wal`/`-shm`
    /// sibling's mtime, so a Cursor chat still committing to its WAL (while the
    /// main `store.db` mtime is stale) is not read as quiescent and uploaded
    /// partial (CROW-1095). A non-SQLite file with no siblings is unaffected.
    @Test func newestModificationIncludesWalShmSiblings() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("store.db")
        try Data("x".utf8).write(to: db)
        let wal = dir.appendingPathComponent("store.db-wal")
        try Data("w".utf8).write(to: wal)

        // store.db is old; the WAL is fresh (an active commit).
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: db.path)
        let walTime = Date(timeIntervalSince1970: 9000)
        try FileManager.default.setAttributes(
            [.modificationDate: walTime], ofItemAtPath: wal.path)

        // The newest reflects the WAL, not the stale main file.
        #expect(LogSyncCollector.newestModification([db]) == walTime)

        // A plain file with no WAL/SHM siblings is just its own mtime.
        let plain = dir.appendingPathComponent("a.jsonl")
        try Data("j".utf8).write(to: plain)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: plain.path)
        #expect(LogSyncCollector.newestModification([plain]) == Date(timeIntervalSince1970: 1000))
    }
    // MARK: OpenCode SQLite store (CROW-1096)

    /// An `.openCodeStore` source is the single `opencode.db` file; it resolves to
    /// that file (existence check), and cwd attribution happens by row inside
    /// `OpenCodeStore`, not by dropping files. The `cwdFilter` is carried but not
    /// applied at the file level.
    @Test func resolveFilesReturnsTheOpenCodeDatabaseFile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("opencode.db")
        try Data([0x1, 0x2]).write(to: db)
        let source = AgentLogSource(
            path: db.path, selector: .file, format: .openCodeStore, cwdFilter: "/w/r-1")
        #expect(LogSyncCollector.resolveFiles(source).map(\.lastPathComponent) == ["opencode.db"])
        // A missing database resolves to nothing.
        let missing = AgentLogSource(
            path: dir.appendingPathComponent("nope.db").path, selector: .file,
            format: .openCodeStore, cwdFilter: "/w/r-1")
        #expect(LogSyncCollector.resolveFiles(missing).isEmpty)
    }

#if canImport(SQLite3)
    /// End-to-end of the OpenCode read path the collector uses: build a real
    /// `opencode.db`, then normalize by cwd exactly as `sweep` does — only the
    /// top-level, cwd-matching session's rows appear.
    @Test func openCodeNormalizeByCwdSelectsTopLevelMatches() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("opencode.db")
        try OpenCodeDBFixture.write(
            at: db.path,
            sessions: [
                (id: "ses_mine", cwd: "/w/repo-1096", parentID: nil),
                (id: "ses_other", cwd: "/w/repo-999", parentID: nil),
                (id: "ses_kid", cwd: "/w/repo-1096", parentID: "ses_mine"),
            ],
            messages: [
                (id: "msg_a", sessionID: "ses_mine", created: 1, data: #"{"role":"user"}"#),
                (id: "msg_b", sessionID: "ses_other", created: 1, data: #"{"role":"user"}"#),
                (id: "msg_c", sessionID: "ses_kid", created: 1, data: #"{"role":"user"}"#),
            ])

        let t = try #require(OpenCodeStore.normalizeSessions(
            databaseFiles: [db], cwd: "/w/repo-1096", maxBytes: 1 << 20).value)
        let text = String(data: t.data, encoding: .utf8)!
        #expect(text.contains("ses_mine"))
        #expect(!text.contains("ses_other")) // different cwd
        #expect(!text.contains("ses_kid"))   // child excluded
    }

    /// A sweep over real databases, end to end (crow#2038): what each session's
    /// worktree has in the user's database and in Crow's, and what a database that
    /// can't be read does to it.
    @Test @MainActor func sweepReadsBothOpenCodeDatabasesAndSaysWhyOneCannotBeRead() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let devRoot = root.path
        let gateway = WorkspaceGateway(
            baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": "sk-test"])
        try ConfigStore.saveConfig(
            AppConfig(workspaces: [WorkspaceInfo(name: "Corveil", uploadSessionLogs: true, gateway: gateway)],
                      logSync: LogSyncConfig(quietPeriodMinutes: 30, maxUploadBytes: 1 << 20)),
            devRoot: devRoot)

        let appState = AppState()
        func work(_ name: String, agent: AgentKind = .openCode) -> (session: Session, cwd: String) {
            let session = Session(name: name, status: .active, agentKind: agent)
            appState.sessions.append(session)
            let path = root.appendingPathComponent("Corveil/\(name)").path
            appState.worktrees[session.id] = [SessionWorktree(
                sessionID: session.id, repoName: "repo", repoPath: path,
                worktreePath: path, branch: "b", isPrimary: true)]
            return (session, path)
        }
        let terminal = work("terminal"), sdk = work("sdk"), busy = work("busy"), never = work("never")
        let claude = work("claude", agent: .claudeCode)

        let user = root.appendingPathComponent("opencode.db"), crow = root.appendingPathComponent("crow.db")
        try OpenCodeDBFixture.write(at: user.path, sessions: [(id: "ses_terminal", cwd: terminal.cwd, parentID: nil)])
        try OpenCodeDBFixture.writeV2(at: crow.path, sessions: [
            (id: "ses_sdk", cwd: sdk.cwd, parentID: nil), (id: "ses_busy", cwd: busy.cwd, parentID: nil),
        ])
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        // Mid-turn: a tool call written a minute ago.
        try OpenCodeDBFixture.exec(crow.path, """
        UPDATE session_part SET time_updated = \(Int(now.timeIntervalSince1970 - 60) * 1000) WHERE session_id = 'ses_busy';
        """)

        func sweep(_ databases: [URL]) async -> [String] {
            let lines = LockedLines()
            let collector = LogSyncCollector(
                devRoot: devRoot, uploader: TranscriptUploader(transport: StatusTransport(status: 201)),
                resolveSecret: { _ in nil }, now: { now },
                logSources: { kind, worktree in
                    kind != .openCode ? [] : databases.map {
                        AgentLogSource(path: $0.path, selector: .file, format: .openCodeStore, cwdFilter: worktree)
                    }
                },
                harnessKinds: { [.claudeCode, .openCode] },
                log: LogSyncLog(sink: { lines.append($0) }), skipBoard: LogSyncSkipBoard())
            await collector.sweep(appState: appState)
            return lines.snapshot()
        }
        func about(_ session: Session, _ lines: [String]) -> [String] {
            lines.filter { $0.contains(session.id.uuidString) }
        }

        // Locked: everything waits, because what it holds isn't known. Logged once.
        var holder: OpaquePointer?
        #expect(sqlite3_open(crow.path, &holder) == SQLITE_OK)
        #expect(sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        let locked = await sweep([user, crow])
        #expect(sqlite3_close(holder) == SQLITE_OK)
        #expect(!locked.contains { $0.hasPrefix("uploaded") }, "\(locked)")
        #expect(locked.filter { $0.hasPrefix("log-sync: OpenCode database") }.count == 1)
        #expect(about(terminal.session, locked).first?.contains("is locked by another process") == true)
        #expect(!about(claude.session, locked).contains { $0.contains("locked") })

        // Can't be opened for now: waits the same way.
        if getuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: crow.path)
            let closed = await sweep([user, crow])
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: crow.path)
            #expect(!closed.contains { $0.hasPrefix("uploaded") }, "\(closed)")
            #expect(about(terminal.session, closed).first?.contains("can't be opened or read for now") == true)
        }

        // Unknown tables: said once, and the other database's session still ships.
        let odd = root.appendingPathComponent("odd.db")
        try OpenCodeDBFixture.exec(odd.path, "CREATE TABLE something(id TEXT);")
        let unknown = await sweep([odd, user])
        #expect(unknown.filter { $0.contains("has neither OpenCode 1's session tables nor OpenCode 2's: it has something") }
            .filter { $0.hasPrefix("log-sync: OpenCode database") }.count == 1)
        #expect(about(terminal.session, unknown).contains { $0.hasPrefix("uploaded") })
        #expect(about(sdk.session, unknown).first?.contains("has neither") == true)

        // A healthy WAL database whose side files are gone is read like any other.
        try OpenCodeDBFixture.exec(crow.path, "PRAGMA journal_mode = WAL;")
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: crow.path + suffix) }

        // Both readable: Crow's session ships, the one mid-turn waits quietly, and a
        // worktree with no OpenCode session says that, not "normalized to nothing".
        let both = await sweep([user, crow])
        #expect(about(sdk.session, both).contains { $0.hasPrefix("uploaded") && $0.contains("(opencode") })
        #expect(about(busy.session, both).isEmpty)
        #expect(about(never.session, both).count == 1)
        #expect(about(never.session, both).first?.contains("no opencode transcript under") == true)
        #expect(!about(claude.session, both).contains { $0.contains("opencode") })
        #expect(about(terminal.session, both).isEmpty)  // already uploaded
    }
#endif

    // MARK: Muse shape — session-prefix + subagent exclusion + cwd filter (CROW-1106)

    /// The Muse source (recursive, `session`-prefixed, `subagent`-excluded,
    /// cwd-filtered) keeps only the top-level `session.jsonl` whose recorded
    /// `workspace_root` matches — dropping the nested subagent child (a different
    /// session) and a non-matching sibling.
    @Test func resolveFilesForMuseExcludesSubagentAndFiltersByWorkspaceRoot() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let want = "/dev/ws/crow-1106"

        func journal(_ relPath: String, workspaceRoot: String?) throws -> URL {
            let url = dir.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let head = workspaceRoot.map {
                "{\"type\":\"runtime.session.metadata\",\"payload\":{\"record\":{\"workspace_root\":\"\($0)\"}}}\n"
            } ?? "{\"type\":\"runtime.session.metadata\",\"payload\":{\"record\":{}}}\n"
            try head.write(to: url, atomically: true, encoding: .utf8)
            return url
        }

        _ = try journal("2026/08/24/ID-1/session.jsonl", workspaceRoot: want)
        // Nested subagent child — matching cwd, but excluded by path component.
        _ = try journal("2026/08/24/ID-1/subagent/CHILD/session.jsonl", workspaceRoot: want)
        // A different worktree's session — dropped by the cwd filter.
        _ = try journal("2026/08/24/ID-2/session.jsonl", workspaceRoot: "/dev/ws/other")

        let source = AgentLogSource.directory(
            dir.path, format: .logDir, fileExtension: "jsonl",
            fileNamePrefix: "session", recursive: true,
            excludePathComponents: ["subagent"], cwdFilter: want)
        let files = LogSyncCollector.resolveFiles(source)
        // Only the top-level, cwd-matching journal — asserted by path suffix so the
        // macOS `/var` → `/private/var` symlink doesn't fail a raw-URL compare.
        #expect(files.count == 1)
        let got = files.first?.path ?? ""
        #expect(got.hasSuffix("/ID-1/session.jsonl"), "got: \(got)")
        #expect(!got.contains("subagent")) // child session excluded
        #expect(!got.contains("ID-2"))     // non-matching cwd dropped
    }

    // MARK: Result → ledger mapping

    // MARK: Manager conversations (CROW-1382)

    /// Each conversation a Manager ran ships separately, so the collector walks
    /// the history — and the current id too, for a Manager whose last hook
    /// predates the history field.
    @Test func managerConversationsIncludeLegacyCurrentID() {
        var session = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode)
        session.recordHarnessConversationID("conv-a")
        session.recordHarnessConversationID("conv-b")
        #expect(LogSyncCollector.managerConversations(session).map(\.id) == ["conv-a", "conv-b"])

        let legacy = Session(
            name: "Manager 3", kind: .manager, agentKind: .codex, harnessConversationID: "old")
        #expect(LogSyncCollector.managerConversations(legacy)
            == [HarnessConversationRef(agentKind: .codex, id: "old")])
    }

    @Test func ledgerEntryMapping() {
        #expect(LogSyncCollector.ledgerEntry(for: .created, sha: "s", size: 1, at: 0).status == .uploaded)
        #expect(LogSyncCollector.ledgerEntry(for: .alreadyExists, sha: "s", size: 1, at: 0).status == .uploaded)

        let big = LogSyncCollector.ledgerEntry(for: .tooLarge, sha: "s", size: 1, at: 0)
        #expect(big.status == .skippedPermanent)
        #expect(big.reason == "too_large")

        let bad = LogSyncCollector.ledgerEntry(for: .rejected(status: 404), sha: "s", size: 1, at: 0)
        #expect(bad.status == .skippedPermanent)
        #expect(bad.reason == "rejected_404")

        #expect(LogSyncCollector.ledgerEntry(for: .transient, sha: "s", size: 1, at: 0).status == .failedTransient)
    }

    // MARK: Skip reasons are logged once (CROW-1395)

    /// Every way a session can fail to reach Corveil is logged once, with what
    /// was looked at, and a second sweep repeats none of it. The two quiet
    /// exits — a workspace with uploads off and a transcript still inside the
    /// quiet period — say nothing.
    @Test @MainActor func everySkipIsLoggedOnceWithItsReason() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let devRoot = root.path
        let logsDir = root.appendingPathComponent("harness-logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)

        let gateway = WorkspaceGateway(
            baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": "sk-test"])
        let corveil = WorkspaceInfo(name: "Corveil", uploadSessionLogs: true, gateway: gateway)
        let off = WorkspaceInfo(name: "Off", uploadSessionLogs: false, gateway: gateway)
        try ConfigStore.saveConfig(
            AppConfig(workspaces: [corveil, off],
                      logSync: LogSyncConfig(quietPeriodMinutes: 30, maxUploadBytes: 64)),
            devRoot: devRoot)

        let sweepTime = Date(timeIntervalSince1970: 2_000_000_000)
        let appState = AppState()
        var sourcesByWorktree: [String: [AgentLogSource]] = [:]

        /// A work session whose primary worktree is `folder/name` under the dev
        /// root (or `worktreePath` verbatim), optionally backed by a log dir.
        func work(
            _ name: String, folder: String = "Corveil", worktreePath: String? = nil,
            agent: AgentKind = .claudeCode, status: SessionStatus = .completed,
            logLines: [String]? = nil, logMTime: Date? = nil
        ) throws -> Session {
            let session = Session(name: name, status: status, agentKind: agent)
            appState.sessions.append(session)
            let path = worktreePath ?? root.appendingPathComponent("\(folder)/\(name)").path
            appState.worktrees[session.id] = [SessionWorktree(
                sessionID: session.id, repoName: "repo", repoPath: path,
                worktreePath: path, branch: "b", isPrimary: true)]
            let dir = logsDir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let logLines {
                let file = dir.appendingPathComponent("conv.jsonl")
                try logLines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes(
                    [.modificationDate: logMTime ?? sweepTime.addingTimeInterval(-86_400)],
                    ofItemAtPath: file.path)
            }
            sourcesByWorktree[path] = [.directory(dir.path, format: .jsonl, fileExtension: "jsonl")]
            return session
        }

        let noWorktree = Session(name: "no-worktree")
        appState.sessions.append(noWorktree)
        let outsideRoot = try work("outside-root", worktreePath: "/elsewhere/outside-root")
        let unknownFolder = try work("unknown-folder", folder: "Unknown")
        let optedOut = try work("opted-out", folder: "Off", logLines: ["{}"])
        let noAgent = try work("no-agent", agent: .codex)
        let noSources = try work("no-sources", agent: .cursor)
        let noTranscript = try work("no-transcript")
        let emptyTranscript = try work("empty-transcript", logLines: [""])
        // Enough lines that even gzipped they're over the 64-byte cap (CROW-1394).
        let truncated = try work("truncated", logLines: (0..<400).map { "{\"n\":\($0)}" })
        let quiet = try work("quiet", status: .active, logLines: ["{}"], logMTime: sweepTime)

        func manager(_ name: String, tag: UUID?, cwd: String?, conversation: String? = nil) -> Session {
            var session = Session(name: name, kind: .manager, agentKind: .claudeCode, workspaceID: tag)
            if let conversation { session.recordHarnessConversationID(conversation) }
            appState.sessions.append(session)
            if let cwd {
                appState.terminals[session.id] = [SessionTerminal(
                    sessionID: session.id, cwd: cwd, command: "claude", isManaged: true)]
            }
            return session
        }
        let managerGone = manager("mgr-gone", tag: UUID(), cwd: devRoot)
        // No agent terminal (a Manager on the SDK runtime): looked for in its
        // identity directory, where its runner works (crow#1754), not skipped.
        let managerNoPane = manager("mgr-no-pane", tag: corveil.id, cwd: nil, conversation: "conv-sdk")
        let managerNoConv = manager("mgr-no-conv", tag: corveil.id, cwd: devRoot)
        let managerNoFile = manager("mgr-no-file", tag: corveil.id, cwd: devRoot, conversation: "conv-404")
        let managerOff = manager("mgr-off", tag: off.id, cwd: devRoot, conversation: "conv-off")

        let sources = sourcesByWorktree
        let lines = LockedLines()
        let skipBoard = LogSyncSkipBoard()
        let collector = LogSyncCollector(
            devRoot: devRoot,
            uploader: TranscriptUploader(transport: StatusTransport(status: 201)),
            resolveSecret: { _ in nil },
            now: { sweepTime },
            logSources: { kind, worktree in
                switch kind {
                case .codex: return nil   // no registered agent
                case .cursor: return []   // agent, but no transcript source wired
                default: return sources[worktree] ?? []
                }
            },
            // Not the shared registry: other suites register agents in it.
            harnessKinds: { [.claudeCode] },
            locateConversation: { _, _, _ in nil },
            log: LogSyncLog(sink: { lines.append($0) }),
            skipBoard: skipBoard)

        await collector.sweep(appState: appState)
        let first = lines.snapshot()
        await collector.sweep(appState: appState)
        #expect(lines.snapshot() == first, "a second sweep must not repeat a line")

        func skipLines(_ session: Session) -> [String] {
            first.filter { $0.hasPrefix("log-sync: session \(session.id.uuidString) ") }
        }
        func expectOne(_ session: Session, _ needle: String) {
            let got = skipLines(session)
            #expect(got.count == 1, "\(session.name): \(got)")
            #expect(got.first?.contains(needle) == true, "\(session.name): \(got)")
            #expect(got.first?.contains("\"\(session.name)\"") == true)
        }

        expectOne(noWorktree, "has no worktree; skipping")
        expectOne(outsideRoot, "worktree /elsewhere/outside-root is not under the dev root")
        expectOne(unknownFolder, "no configured workspace \"Unknown\"")
        expectOne(noAgent, "no registered agent for codex")
        expectOne(noSources, "cursor has no on-disk transcript source wired")
        expectOne(noTranscript, "no claude-code transcript under ")
        #expect(skipLines(noTranscript).first?.contains("harness-logs/no-transcript") == true)
        expectOne(emptyTranscript, "transcript normalized to nothing")
        expectOne(managerGone, "which is no longer configured")
        expectOne(managerNoPane,
                  "no claude-code transcript file for conversation conv-sdk (cwd \(LogSyncCollector.displayPath(devRoot))/.crow/managers/\(managerNoPane.id.uuidString))")
        #expect(skipLines(managerNoPane).first?.contains("no agent terminal") == false)
        expectOne(managerNoConv, "no harness conversation ID recorded")
        expectOne(managerNoFile, "no claude-code transcript file for conversation conv-404")

        // Truncated at the cap: still uploaded, logged once with both sizes.
        expectOne(truncated, "truncated at the 64-byte cap")
        let onDisk = try FileManager.default.attributesOfItem(
            atPath: logsDir.appendingPathComponent("truncated/conv.jsonl").path)[.size] as? Int
        #expect(skipLines(truncated).first?.contains("(\(onDisk ?? -1) bytes on disk, ") == true)
        #expect(skipLines(truncated).first?.contains("skipping") == false)
        #expect(first.contains { $0.hasPrefix("uploaded transcript for session \(truncated.id.uuidString)") })

        // Quiet on purpose: uploads off, and a transcript still being written.
        #expect(skipLines(optedOut).isEmpty)
        #expect(skipLines(managerOff).isEmpty)
        #expect(skipLines(quiet).isEmpty)

        // CROW-1423: every logged skip is also a structured note the sidebar
        // shows, restated on each sweep (the second sweep re-recorded them);
        // a truncated-but-uploaded transcript and a quiet one are not skips.
        #expect(skipBoard.notes(for: noWorktree.id).map(\.reason) == ["no-worktree"])
        #expect(skipBoard.notes(for: noTranscript.id).first?.detail.contains("no claude-code transcript") == true)
        #expect(skipBoard.notes(for: managerNoFile.id).first?.scope == "conv-404")
        #expect(skipBoard.notes(for: truncated.id).isEmpty)
        #expect(skipBoard.notes(for: quiet.id).isEmpty)
        #expect(skipBoard.notes(for: optedOut.id).isEmpty)
    }
    // MARK: Upload on delete + every harness (CROW-1394)

    /// Records every upload request; optionally stalls before answering.
    final class RecordingTransport: TranscriptUploadTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        let status: Int
        let delay: Duration?

        init(status: Int = 201, delay: Duration? = nil) {
            self.status = status
            self.delay = delay
        }

        var requests: [URLRequest] { lock.withLock { _requests } }

        /// The `harness` query item of each request, in order.
        var harnesses: [String] {
            requests.compactMap { req in
                URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "harness" })?.value
            }
        }

        func perform(_ request: URLRequest) async throws -> Int {
            lock.withLock { _requests.append(request) }
            if let delay { try await Task.sleep(for: delay) }
            return status
        }
    }

    /// A dev root holding one opted-in workspace with a gateway, plus fake
    /// Claude and Codex log roots the injected harness list points at.
    struct Fixture {
        let root: URL
        let devRoot: String
        let workspace: WorkspaceInfo
        let claudeRoot: URL
        let codexRoot: URL

        init(gatewayKey: String = "Bearer sk-test", machineKey: String? = nil) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("logsync-1394-\(UUID().uuidString)", isDirectory: true)
            devRoot = root.appendingPathComponent("dev").path
            claudeRoot = root.appendingPathComponent("claude", isDirectory: true)
            codexRoot = root.appendingPathComponent("codex", isDirectory: true)
            for dir in [URL(fileURLWithPath: devRoot), claudeRoot, codexRoot] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            workspace = WorkspaceInfo(
                name: "Corveil", uploadSessionLogs: true,
                gateway: WorkspaceGateway(
                    baseURL: "https://corveil.example",
                    customHeaders: ["x-citadel-api-key": gatewayKey], machineKey: machineKey))
        }

        var worktreePath: String { devRoot + "/Corveil/crow-1394-thing" }

        /// Claude partitions by worktree, like the real agent's slug directory.
        func claudeDir(_ worktreePath: String) -> URL {
            claudeRoot.appendingPathComponent(AgentLogSource.posixPathSlug(worktreePath), isDirectory: true)
        }

        func writeClaudeLog(name: String = "c1") throws {
            let dir = claudeDir(worktreePath)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "{\"type\":\"user\",\"h\":\"claude\"}\n".write(
                to: dir.appendingPathComponent("\(name).jsonl"), atomically: true, encoding: .utf8)
        }

        func writeCodexLog() throws {
            try "{\"type\":\"session_meta\",\"h\":\"codex\"}\n".write(
                to: codexRoot.appendingPathComponent("rollout-x.jsonl"), atomically: true, encoding: .utf8)
        }

        func collector(
            transport: RecordingTransport, timeout: Duration = .seconds(10),
            managerTranscript: String? = nil,
            extraLogDirs: [AgentKind: URL] = [:],
            devRootConfigured: Bool = true,
            locateConversation: (@Sendable (AgentKind, String, String) -> (path: String, format: AgentLogFormat)?)? = nil,
            log: LogSyncLog = LogSyncLog(sink: { _ in })
        ) -> LogSyncCollector {
            let config = AppConfig(workspaces: [workspace])
            let claudeRoot = claudeRoot, codexRoot = codexRoot
            return LogSyncCollector(
                devRoot: devRoot,
                devRootConfigured: devRootConfigured,
                uploader: TranscriptUploader(transport: transport),
                resolveSecret: { _ in nil },
                logSources: { kind, wt in
                    switch kind {
                    case .claudeCode:
                        return [.directory(
                            claudeRoot.appendingPathComponent(AgentLogSource.posixPathSlug(wt)).path,
                            format: .jsonl, fileExtension: "jsonl")]
                    case .codex:
                        return [.directory(codexRoot.path, format: .logDir, fileExtension: "jsonl")]
                    default:
                        return extraLogDirs[kind].map {
                            [.directory($0.path, format: .jsonl, fileExtension: "jsonl")]
                        }
                    }
                },
                harnessKinds: { [.claudeCode, .codex] + extraLogDirs.keys.sorted { $0.rawValue < $1.rawValue } },
                locateConversation: locateConversation ?? { _, _, _ in managerTranscript.map { ($0, .jsonl) } },
                loadConfig: { _ in config },
                log: log,
                deleteUploadTimeout: timeout)
        }

        func ledger() async -> LogSyncLedger {
            await LogSyncLedgerStore.shared(devRoot: devRoot).snapshot()
        }

        /// `agentTerminal: false` is a Manager on the SDK runtime: no pane.
        @MainActor
        func appState(with session: Session, agentTerminal: Bool = true) -> AppState {
            let state = AppState()
            state.sessions = [session]
            if session.isManager {
                guard agentTerminal else { return state }
                state.terminals[session.id] = [SessionTerminal(
                    sessionID: session.id, name: "Manager",
                    cwd: devRoot + "/.crow/managers/\(session.id.uuidString)", command: "claude")]
            } else {
                state.worktrees[session.id] = [SessionWorktree(
                    sessionID: session.id, repoName: "crow", repoPath: devRoot + "/Corveil/crow",
                    worktreePath: worktreePath, branch: "feature/x")]
            }
            return state
        }
    }

    private func taggedManager(_ fixture: Fixture, id: UUID = UUID()) -> Session {
        var session = Session(
            id: id, name: "Manager 2", kind: .manager, agentKind: .claudeCode,
            workspaceID: fixture.workspace.id)
        _ = session.recordHarnessConversationID("conv-a")
        return session
    }

    /// A Manager deleted inside its quiet period: the tick waits for the
    /// transcript to go quiet, the delete does not. A second run finds it in
    /// the ledger and uploads nothing.
    @Test @MainActor func deletingTaggedManagerUploadsUnshippedConversations() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let transcript = f.root.appendingPathComponent("conv-a.jsonl")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, managerTranscript: transcript.path)
        let session = taggedManager(f)
        let state = f.appState(with: session)

        await collector.sweep(appState: state)
        #expect(transport.requests.isEmpty) // written just now ⇒ inside the quiet period

        await collector.uploadBeforeDelete(sessionID: session.id, appState: state)
        #expect(transport.requests.count == 1)
        #expect(transport.requests.first?.url?.path == "/api/crow-sessions/conv-a/artifacts")
        let key = LogSyncLedger.key(sessionUID: "conv-a", harness: .claude, kind: .sessionTranscript)
        #expect(await f.ledger().entries[key]?.status == .uploaded)

        await collector.uploadBeforeDelete(sessionID: session.id, appState: state)
        #expect(transport.requests.count == 1)
    }

    // MARK: Managers on the SDK runtime (crow#1754)

    /// Where Claude itself keeps a conversation: `<projects>/<slug(cwd)>/<id>.jsonl`.
    /// The locator below finds it only under the exact cwd it is handed (no
    /// any-project fallback), so a hit proves which folder the collector used.
    private func claudeTranscript(_ f: Fixture, cwd: String, id: String) -> URL {
        f.claudeDir(cwd).appendingPathComponent("\(id).jsonl")
    }

    private func slugLocator(_ f: Fixture, seen: LockedLines) -> @Sendable (AgentKind, String, String) -> (path: String, format: AgentLogFormat)? {
        let claudeRoot = f.claudeRoot
        return { _, id, cwd in
            seen.append(cwd)
            let path = claudeRoot.appendingPathComponent(AgentLogSource.posixPathSlug(cwd))
                .appendingPathComponent("\(id).jsonl").path
            return FileManager.default.fileExists(atPath: path) ? (path, .jsonl) : nil
        }
    }

    /// An SDK Manager has no agent terminal. Its transcript sits under the
    /// slug of its identity directory, where its runner works, and a sweep
    /// ships it once it has gone quiet.
    @Test @MainActor func sdkManagerWithoutTerminalUploadsFromIdentityDirInSweep() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = taggedManager(f)
        let identity = f.devRoot + "/.crow/managers/\(session.id.uuidString)"
        let transcript = claudeTranscript(f, cwd: identity, id: "conv-a")
        try FileManager.default.createDirectory(
            at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try idleTranscript(lastTurnAgo: 3 * 3600, at: transcript)
        let seen = LockedLines()
        let transport = RecordingTransport()
        let skipBoard = LogSyncSkipBoard()
        let collector = LogSyncCollector(
            devRoot: f.devRoot,
            uploader: TranscriptUploader(transport: transport),
            resolveSecret: { _ in nil },
            locateConversation: slugLocator(f, seen: seen),
            loadConfig: { [workspace = f.workspace] _ in AppConfig(workspaces: [workspace]) },
            log: LogSyncLog(sink: { _ in }),
            skipBoard: skipBoard)

        await collector.sweep(appState: f.appState(with: session, agentTerminal: false))

        #expect(seen.snapshot() == [identity])
        #expect(transport.requests.count == 1)
        #expect(transport.requests.first?.url?.path == "/api/crow-sessions/conv-a/artifacts")
        #expect(skipBoard.notes(for: session.id).isEmpty)
        let key = LogSyncLedger.key(sessionUID: "conv-a", harness: .claude, kind: .sessionTranscript)
        #expect(await f.ledger().entries[key]?.status == .uploaded)
    }

    /// Deleting an SDK Manager ships its conversation from the identity
    /// directory with no quiet period, even one written just now.
    @Test @MainActor func deletingSdkManagerWithoutTerminalUploadsFromIdentityDir() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = taggedManager(f)
        let identity = f.devRoot + "/.crow/managers/\(session.id.uuidString)"
        let transcript = claudeTranscript(f, cwd: identity, id: "conv-a")
        try FileManager.default.createDirectory(
            at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let seen = LockedLines()
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, locateConversation: slugLocator(f, seen: seen))
        let state = f.appState(with: session, agentTerminal: false)

        await collector.sweep(appState: state)
        #expect(transport.requests.isEmpty) // written just now ⇒ inside the quiet period

        await collector.uploadBeforeDelete(sessionID: session.id, appState: state)
        #expect(Set(seen.snapshot()) == [identity])
        #expect(transport.requests.count == 1)
        #expect(transport.requests.first?.url?.path == "/api/crow-sessions/conv-a/artifacts")
    }

    /// A Manager with an agent pane keeps that pane's folder, even when it is
    /// not its identity directory.
    @Test @MainActor func managerWithTerminalKeepsItsPaneCwd() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = taggedManager(f)
        let state = f.appState(with: session, agentTerminal: false)
        let pane = f.root.appendingPathComponent("elsewhere").path
        state.terminals[session.id] = [SessionTerminal(
            sessionID: session.id, name: "Manager", cwd: pane, command: "claude")]
        let seen = LockedLines()
        let collector = f.collector(transport: RecordingTransport(), locateConversation: slugLocator(f, seen: seen))

        await collector.uploadBeforeDelete(sessionID: session.id, appState: state)

        #expect(seen.snapshot() == [pane])
    }

    /// No pane and no configured development root (crowd on its process-CWD
    /// fallback): nothing to resolve a folder from, so `no-cwd` is recorded.
    @Test @MainActor func managerWithoutTerminalOrConfiguredRootSkipsNoCwd() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = taggedManager(f)
        let seen = LockedLines()
        let transport = RecordingTransport()
        let skipBoard = LogSyncSkipBoard()
        let collector = LogSyncCollector(
            devRoot: f.devRoot, devRootConfigured: false,
            uploader: TranscriptUploader(transport: transport),
            resolveSecret: { _ in nil },
            locateConversation: slugLocator(f, seen: seen),
            loadConfig: { [workspace = f.workspace] _ in AppConfig(workspaces: [workspace]) },
            log: LogSyncLog(sink: { _ in }),
            skipBoard: skipBoard)

        await collector.sweep(appState: f.appState(with: session, agentTerminal: false))

        #expect(seen.snapshot().isEmpty)
        #expect(transport.requests.isEmpty)
        #expect(skipBoard.notes(for: session.id).map(\.reason) == ["no-cwd"])
    }

    // MARK: Quiescence keys on the newest timestamped entry (CROW-1449)

    /// A transcript whose last real turn is `turnAge` old, followed by the
    /// untimestamped metadata a live agent appends while idle, with a fresh
    /// mtime (the hourly touch).
    private func idleTranscript(lastTurnAgo turnAge: TimeInterval, at url: URL) throws {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ts = f.string(from: Date().addingTimeInterval(-turnAge))
        let lines = [
            #"{"type":"user","timestamp":"\#(ts)"}"#,
            #"{"type":"assistant","timestamp":"\#(ts)"}"#,
            #"{"type":"custom-title","customTitle":"Manager"}"#,
            #"{"type":"permission-mode","permissionMode":"auto"}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    /// The reported bug: a Manager idle for hours, its transcript touched just
    /// now, ships on the next tick.
    @Test @MainActor func managerIdleSinceLongAgoUploadsDespiteFreshMtime() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let transcript = f.root.appendingPathComponent("conv-a.jsonl")
        try idleTranscript(lastTurnAgo: 18 * 3600, at: transcript)
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, managerTranscript: transcript.path)

        await collector.sweep(appState: f.appState(with: taggedManager(f)))

        #expect(transport.requests.count == 1)
        #expect(transport.requests.first?.url?.path == "/api/crow-sessions/conv-a/artifacts")
    }

    /// A Manager whose last timestamped turn is inside the quiet period is
    /// still held.
    @Test @MainActor func managerWithRecentTurnIsHeld() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let transcript = f.root.appendingPathComponent("conv-a.jsonl")
        try idleTranscript(lastTurnAgo: 5 * 60, at: transcript)
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, managerTranscript: transcript.path)

        await collector.sweep(appState: f.appState(with: taggedManager(f)))

        #expect(transport.requests.isEmpty)
    }

    /// No timestamped line at all: the gate falls back to the mtime, so a
    /// freshly written file is held and an old one ships.
    @Test @MainActor func managerWithoutTimestampsFallsBackToMtime() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let transcript = f.root.appendingPathComponent("conv-a.jsonl")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, managerTranscript: transcript.path)
        let state = f.appState(with: taggedManager(f))

        await collector.sweep(appState: state)
        #expect(transport.requests.isEmpty)

        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * 3600)], ofItemAtPath: transcript.path)
        await collector.sweep(appState: state)
        #expect(transport.requests.count == 1)
    }

    /// The session gate uses the same signal: an active work session whose
    /// Claude transcript was touched just now but last turned hours ago ships.
    @Test @MainActor func activeWorkSessionKeysOnLastTimestampedEntry() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let dir = f.claudeDir(f.worktreePath)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try idleTranscript(lastTurnAgo: 3 * 3600, at: dir.appendingPathComponent("c1.jsonl"))
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport)
        let session = Session(name: "thing", status: .active, kind: .work, agentKind: .claudeCode)

        await collector.sweep(appState: f.appState(with: session))
        #expect(transport.requests.count == 1)

        // …and one whose last turn is recent is held.
        let g = try Fixture()
        defer { try? FileManager.default.removeItem(at: g.root) }
        let gDir = g.claudeDir(g.worktreePath)
        try FileManager.default.createDirectory(at: gDir, withIntermediateDirectories: true)
        try idleTranscript(lastTurnAgo: 60, at: gDir.appendingPathComponent("c1.jsonl"))
        let held = RecordingTransport()
        let other = Session(name: "thing", status: .active, kind: .work, agentKind: .claudeCode)
        await g.collector(transport: held).sweep(appState: g.appState(with: other))
        #expect(held.requests.isEmpty)
    }

    /// An active work session deleted before any tick reached it still ships,
    /// gzipped, with the ledger describing the body as sent.
    @Test @MainActor func deletingWorkSessionBeforeAnyCheckUploadsIt() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.writeClaudeLog()
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport)
        let session = Session(name: "thing", status: .active, kind: .work, agentKind: .claudeCode)
        let state = f.appState(with: session)

        await collector.uploadBeforeDelete(sessionID: session.id, appState: state)

        let request = try #require(transport.requests.first)
        #expect(transport.requests.count == 1)
        #expect(request.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        let body = try #require(request.httpBody)
        let key = LogSyncLedger.key(sessionUID: session.id.uuidString, harness: .claude, kind: .sessionTranscript)
        let entry = try #require(await f.ledger().entries[key])
        #expect(entry.status == .uploaded)
        #expect(entry.sizeBytes == body.count)
        #expect(entry.sha256 == LogSyncCollector.sha256Hex(body))
    }

    // MARK: Gateway keys are redacted before upload (CROW-1484)

    /// The session's own key (whatever its shape) and any Corveil-shaped key
    /// an agent printed are gone from the body as sent. Fake keys only.
    @Test @MainActor func uploadedTranscriptHasGatewayKeysRedacted() async throws {
        let ownKey = "gw-own-key-0123456789abcdef"
        let f = try Fixture(gatewayKey: "Bearer \(ownKey)")
        defer { try? FileManager.default.removeItem(at: f.root) }
        let dir = f.claudeDir(f.worktreePath)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"user","text":"env | grep ANTHROPIC"}"#,
            #"{"type":"tool_result","text":"ANTHROPIC_CUSTOM_HEADERS=x-citadel-api-key: \#(ownKey)\nX-Crow-Session: s"}"#,
            #"{"type":"tool_result","text":"config: sk-citadel-TESTTESTTESTOTHER"}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(
            to: dir.appendingPathComponent("c1.jsonl"), atomically: true, encoding: .utf8)
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport)
        let session = Session(name: "thing", status: .active, kind: .work, agentKind: .claudeCode)

        await collector.uploadBeforeDelete(sessionID: session.id, appState: f.appState(with: session))

        let request = try #require(transport.requests.first)
        // The upload itself still authenticates with the key…
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(ownKey)")
        // …but the transcript it carries no longer holds it.
        let sent = try #require(request.httpBody)
        let body = String(decoding: try #require(Gzip.decompress(sent)), as: UTF8.self)
        #expect(!body.contains(ownKey))
        #expect(!body.contains("sk-citadel-"))
        #expect(body.components(separatedBy: TranscriptRedactor.replacement).count - 1 == 2)
        #expect(body.contains("env | grep ANTHROPIC"))
        #expect(body.split(separator: "\n").count == 3)
    }

    /// ADR 0057: the upload never carries the machine key, as its credential or
    /// in the transcript: by shape, and by value when it is stored in an odd form.
    @Test(arguments: ["crv_machine_" + String(repeating: "0f", count: 24), "odd-hand-edited-value"])
    @MainActor func uploadedTranscriptHasTheMachineKeyRedacted(_ machineKey: String) async throws {
        let f = try Fixture(gatewayKey: "Bearer sk-citadel-TESTTESTTEST", machineKey: machineKey)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let dir = f.claudeDir(f.worktreePath)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (#"{"type":"tool_result","text":"machineKey: \#(machineKey)"}"# + "\n").write(
            to: dir.appendingPathComponent("c1.jsonl"), atomically: true, encoding: .utf8)
        let transport = RecordingTransport()
        let session = Session(name: "thing", status: .active, kind: .work, agentKind: .claudeCode)
        await f.collector(transport: transport).uploadBeforeDelete(sessionID: session.id, appState: f.appState(with: session))

        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-citadel-TESTTESTTEST")
        let sent = try #require(request.httpBody)
        let body = String(decoding: try #require(Gzip.decompress(sent)), as: UTF8.self)
        #expect(!body.contains(machineKey))
        #expect(body.contains("machineKey: \(TranscriptRedactor.replacement)"))
    }

    /// Same rule on the per-conversation path a Manager uploads through.
    @Test @MainActor func managerConversationUploadHasGatewayKeysRedacted() async throws {
        let ownKey = "sk-citadel-TESTTESTTESTMANAGER"
        let f = try Fixture(gatewayKey: ownKey)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let transcript = f.root.appendingPathComponent("conv-a.jsonl")
        try #"{"type":"tool_result","text":"\#(ownKey)"}"#.appending("\n")
            .write(to: transcript, atomically: true, encoding: .utf8)
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, managerTranscript: transcript.path)
        let session = taggedManager(f)

        await collector.uploadBeforeDelete(sessionID: session.id, appState: f.appState(with: session))

        let request = try #require(transport.requests.first)
        let sent = try #require(request.httpBody)
        let body = String(decoding: try #require(Gzip.decompress(sent)), as: UTF8.self)
        #expect(!body.contains("TESTTESTTESTMANAGER"))
        #expect(body.contains(TranscriptRedactor.replacement))
    }

    /// A stalled upload can't hold the delete: the call returns at the
    /// deadline and the slot is recorded `failedTransient` for backfill.
    @Test @MainActor func timedOutUploadBeforeDeleteRecordsFailedTransient() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.writeClaudeLog()
        let transport = RecordingTransport(delay: .seconds(60))
        let collector = f.collector(transport: transport, timeout: .milliseconds(300))
        let session = Session(name: "thing", kind: .work, agentKind: .claudeCode)
        let state = f.appState(with: session)

        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await collector.uploadBeforeDelete(sessionID: session.id, appState: state)
        }
        #expect(elapsed < .seconds(10))
        let key = LogSyncLedger.key(sessionUID: session.id.uuidString, harness: .claude, kind: .sessionTranscript)
        #expect(await f.ledger().entries[key]?.status == .failedTransient)
    }

    @Test @MainActor func failedUploadBeforeDeleteRecordsFailedTransient() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.writeClaudeLog()
        let collector = f.collector(transport: RecordingTransport(status: 503))
        let session = Session(name: "thing", kind: .work, agentKind: .claudeCode)

        await collector.uploadBeforeDelete(sessionID: session.id, appState: f.appState(with: session))

        let key = LogSyncLedger.key(sessionUID: session.id.uuidString, harness: .claude, kind: .sessionTranscript)
        #expect(await f.ledger().entries[key]?.status == .failedTransient)
    }

    /// Handed from Codex to Claude in one terminal: the label still says
    /// Codex, but the Claude transcript is what's on disk, and it ships as Claude.
    @Test @MainActor func codexLabelledSessionWithClaudeLogsUploadsAsClaude() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.writeClaudeLog()
        let transport = RecordingTransport()
        let session = Session(name: "thing", status: .completed, kind: .work, agentKind: .codex)

        await f.collector(transport: transport).sweep(appState: f.appState(with: session))

        #expect(transport.harnesses == ["claude"])
        let items = URLComponents(url: try #require(transport.requests.first?.url), resolvingAgainstBaseURL: false)?.queryItems
        #expect(items?.first(where: { $0.name == "agent_kind" })?.value == "claude-code")
    }

    // MARK: Lineage hints (crow#1820)

    private func query(_ request: URLRequest?) throws -> [String: String] {
        let items = URLComponents(url: try #require(request?.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    /// A work session's upload names itself and its parent, next to the hints it
    /// always sent.
    @Test @MainActor func workSessionUploadCarriesLineage() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.writeClaudeLog()
        let transport = RecordingTransport()
        let parent = UUID()
        let session = Session(
            name: "thing", status: .completed, kind: .work, agentKind: .claudeCode, parentSessionID: parent)

        await f.collector(transport: transport).sweep(appState: f.appState(with: session))

        let items = try query(transport.requests.first)
        #expect(items["crow_session_id"] == session.id.uuidString)
        #expect(items["parent_session_id"] == parent.uuidString)
        #expect(items["name"] == "thing")
        #expect(items["status"] == "completed")
        #expect(items["agent_kind"] == "claude-code")
        #expect(items["repo"] == "crow")
    }

    /// A Manager uploads under its conversation's id; `crow_session_id` ties
    /// the conversation back to the Manager, and a parentless Manager sends no
    /// `parent_session_id`.
    @Test @MainActor func managerConversationUploadNamesItsManager() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let transcript = f.root.appendingPathComponent("conv-a.jsonl")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, managerTranscript: transcript.path)
        let session = taggedManager(f)

        await collector.uploadBeforeDelete(sessionID: session.id, appState: f.appState(with: session))

        let request = try #require(transport.requests.first)
        #expect(request.url?.path == "/api/crow-sessions/conv-a/artifacts")
        let items = try query(request)
        #expect(items["crow_session_id"] == session.id.uuidString)
        #expect(items["parent_session_id"] == nil)
        #expect(items["agent_session_id"] == "conv-a")
    }

    /// `claude` is no registered kind; the session still ships.
    @Test @MainActor func claudeLabelledSessionUploads() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.writeClaudeLog()
        let transport = RecordingTransport()
        let session = Session(
            name: "thing", status: .completed, kind: .work, agentKind: AgentKind(rawValue: "claude"))

        await f.collector(transport: transport).sweep(appState: f.appState(with: session))

        #expect(transport.harnesses == ["claude"])
    }

    @Test @MainActor func sessionWithCodexAndClaudeLogsUploadsOneArtifactPerHarness() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.writeClaudeLog()
        try f.writeCodexLog()
        let transport = RecordingTransport()
        let session = Session(name: "thing", status: .completed, kind: .work, agentKind: .codex)
        let state = f.appState(with: session)
        let collector = f.collector(transport: transport)

        await collector.sweep(appState: state)
        #expect(transport.harnesses.sorted() == ["claude", "codex"])
        let ledger = await f.ledger()
        for harness in [LogSyncHarness.claude, .codex] {
            let key = LogSyncLedger.key(sessionUID: session.id.uuidString, harness: harness, kind: .sessionTranscript)
            #expect(ledger.entries[key]?.status == .uploaded)
        }

        // Both are in the ledger now; neither a tick nor a delete repeats them.
        await collector.sweep(appState: state)
        await collector.uploadBeforeDelete(sessionID: session.id, appState: state)
        #expect(transport.requests.count == 2)
    }

    /// Grok and Muse both go out as harness `unknown`, so the server holds one
    /// of them per session. The second must be skipped — not recorded as
    /// uploaded off a 409 — and logged once.
    @Test @MainActor func wireCollidingHarnessesUploadOnceAndSkipTheRest() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var dirs: [AgentKind: URL] = [:]
        for kind in [AgentKind.grok, .muse] {
            let dir = f.root.appendingPathComponent(kind.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "{\"h\":\"\(kind.rawValue)\"}\n".write(
                to: dir.appendingPathComponent("s.jsonl"), atomically: true, encoding: .utf8)
            dirs[kind] = dir
        }
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, extraLogDirs: dirs)
        let session = Session(name: "thing", status: .completed, kind: .work, agentKind: .grok)
        let state = f.appState(with: session)

        await collector.sweep(appState: state)
        await collector.sweep(appState: state)

        #expect(transport.harnesses == ["unknown"])
        let ledger = await f.ledger()
        let key = { (h: LogSyncHarness) in
            LogSyncLedger.key(sessionUID: session.id.uuidString, harness: h, kind: .sessionTranscript)
        }
        #expect(ledger.entries[key(.grok)]?.status == .uploaded) // the label goes first
        #expect(ledger.entries[key(.muse)] == nil)               // never marked uploaded
    }

    /// The primary Manager never ships — not on a tick, not on a delete, even
    /// with a (hand-edited) workspace tag and a transcript on disk.
    @Test @MainActor func primaryManagerIsNeverUploaded() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let transcript = f.root.appendingPathComponent("conv-a.jsonl")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: transcript.path)
        let transport = RecordingTransport()
        let collector = f.collector(transport: transport, managerTranscript: transcript.path)
        let state = f.appState(with: taggedManager(f, id: AppState.managerSessionID))

        await collector.sweep(appState: state)
        await collector.uploadBeforeDelete(sessionID: AppState.managerSessionID, appState: state)

        #expect(transport.requests.isEmpty)
    }
}

/// Collects the collector's log lines across concurrent sweeps.
private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

/// Answers every upload with a fixed HTTP status.
private struct StatusTransport: TranscriptUploadTransport {
    let status: Int
    func perform(_ request: URLRequest) async throws -> Int { status }
}
