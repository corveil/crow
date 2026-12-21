import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
@testable import CrowEngine

/// The primary Manager's lock while deterministic dispatch is on (crow#1805):
/// the helper, the persisted dispatch log, and the CrowEngine refusal paths,
/// each with the flag on and off. Temporary dev roots and stores; delivery is
/// stubbed, so nothing reaches tmux (ADR 0012).
@Suite("Primary Manager lock (crow#1805)")
@MainActor
struct PrimaryManagerLockTests {

    private func devRoot(flag: Bool) throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1805-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var config = AppConfig()
        config.deterministicDispatch.enabled = flag
        try ConfigStore.saveConfig(config, devRoot: root.path)
        return root
    }

    private func config(flag: Bool) -> AppConfig {
        var config = AppConfig()
        config.deterministicDispatch.enabled = flag
        return config
    }

    // MARK: - The helper

    @Test func theLockReadsTheFlag() throws {
        let on = try devRoot(flag: true)
        let off = try devRoot(flag: false)
        defer {
            try? FileManager.default.removeItem(at: on)
            try? FileManager.default.removeItem(at: off)
        }
        #expect(PrimaryManagerLock.isOn(devRoot: on.path))
        #expect(!PrimaryManagerLock.isOn(devRoot: off.path))
        #expect(PrimaryManagerLock.applies(to: AppState.managerSessionID, devRoot: on.path))
        #expect(!PrimaryManagerLock.applies(to: AppState.managerSessionID, devRoot: off.path))
        // Only the primary is locked: an extra Manager or a work session isn't.
        #expect(!PrimaryManagerLock.applies(to: UUID(), devRoot: on.path))
        #expect(!PrimaryManagerLock.applies(to: nil, devRoot: on.path))
        // No config at all reads as off.
        #expect(!PrimaryManagerLock.isOn(devRoot: "/nonexistent-\(UUID().uuidString)"))
    }

    @Test func theRefusalNamesTheFlagAndHowToTurnItOff() {
        let message = PrimaryManagerLock.message("crow send to the primary Manager")
        #expect(message.hasPrefix("crow send to the primary Manager is refused"))
        #expect(message.contains("deterministicDispatch.enabled"))
        #expect(message.contains("crow automation set --deterministic-dispatch false"))
        #expect(message.contains("Settings → Experimental"))
    }

    @Test func refuseThrowsOnlyForTheLockedPrimary() {
        #expect(throws: RPCError.self) {
            try PrimaryManagerLock.refuse("x", sessionID: AppState.managerSessionID, locked: true)
        }
        #expect(throws: Never.self) {
            try PrimaryManagerLock.refuse("x", sessionID: AppState.managerSessionID, locked: false)
        }
        #expect(throws: Never.self) { try PrimaryManagerLock.refuse("x", sessionID: UUID(), locked: true) }
    }

    // MARK: - The dispatch log

    private func logDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1805-log-\(UUID().uuidString)")
    }

    private func outcome(_ url: String, ok: Bool, origin: DispatchOrigin = .board, explore: Bool = false,
                         extra: [String: JSONValue] = [:]) -> DispatchOutcome {
        var result: [String: JSONValue] = ok
            ? ["status": .string("ok"), "session_id": .string(UUID().uuidString)]
            : ["status": .string("error"), "step": .string("resolve_workspace"),
               "message": .string("No workspace claims\nacme/app")]
        result.merge(extra) { $1 }
        var outcome = DispatchOutcome(
            request: DispatchRequest(url: url, explore: explore, origin: origin), result: result)
        if ok { outcome.sessionName = "app-1-fix" }
        return outcome
    }

    @Test func anEntryCarriesWhatTheLockedViewShows() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let ok = outcome("https://github.com/a/b/issues/1", ok: true, origin: .auto, explore: true)
        let good = DispatchLogEntry(outcome: ok, at: at)
        #expect(good.status == "ok")
        #expect(good.origin == "crow:auto")
        #expect(good.explore)
        #expect(good.sessionID == ok.sessionID)
        #expect(good.sessionName == "app-1-fix")
        #expect(good.step == nil && good.message == nil)

        let fallback = UUID()
        var failed = outcome("https://github.com/a/b/issues/2", ok: false, origin: .scratch)
        failed.fallbackManager = DispatchFallbackManager(id: fallback, name: "crow #2 fallback")
        let bad = DispatchLogEntry(outcome: failed, at: at)
        #expect(bad.status == "error")
        #expect(bad.sessionID == nil)
        #expect(bad.step == "resolve_workspace")
        #expect(bad.message == "No workspace claims acme/app")
        #expect(bad.fallbackSessionID == fallback)
        #expect(bad.fallbackSessionName == "crow #2 fallback")
        #expect(bad.noFallbackReason == nil)

        var unplaced = outcome("https://github.com/a/b/issues/3", ok: false)
        unplaced.noFallbackReason = "no workspace claims a/b"
        let none = DispatchLogEntry(outcome: unplaced, at: at)
        #expect(none.fallbackSessionID == nil)
        #expect(none.noFallbackReason == "no workspace claims a/b")

        guard case .object(let json) = bad.json else { Issue.record("not an object"); return }
        #expect(json["url"] == .string("https://github.com/a/b/issues/2"))
        #expect(json["origin"] == .string("scratch"))
        #expect(json["at"] == .string("2027-01-15T08:00:00Z"))
        #expect(json["session_id"] == .null)
        #expect(json["fallback_session_id"] == .string(fallback.uuidString))
        #expect(json["fallback_session_name"] == .string("crow #2 fallback"))
        #expect(json["no_fallback_reason"] == .null)
    }

    @Test func theLogIsNewestFirstCappedAndSurvivesARestart() throws {
        let dir = logDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = DispatchLog(directory: dir, capacity: 3)
        for n in 1...5 {
            try log.record(DispatchLogEntry(
                outcome: outcome("https://github.com/a/b/issues/\(n)", ok: n % 2 == 0),
                at: Date(timeIntervalSince1970: TimeInterval(n))))
        }
        #expect(log.entries().map(\.url) == (3...5).reversed().map { "https://github.com/a/b/issues/\($0)" })

        // A new instance on the same directory (a crowd restart) reads the
        // same entries back.
        let reopened = DispatchLog(directory: dir, capacity: 3)
        #expect(reopened.entries() == log.entries())
        let mode = try FileManager.default.attributesOfItem(atPath: log.fileURL.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func theDefaultCapacityIs200() throws {
        let dir = logDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = DispatchLog(directory: dir)
        #expect(log.capacity == 200)
        for n in 0..<205 {
            try log.record(DispatchLogEntry(outcome: outcome("u\(n)", ok: true), at: Date()))
        }
        #expect(log.entries().count == 200)
        #expect(log.entries().first?.url == "u204")
    }

    @Test func aMissingOrCorruptFileIsAnEmptyLog() throws {
        let dir = logDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = DispatchLog(directory: dir)
        #expect(log.entries().isEmpty)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: log.fileURL)
        #expect(log.entries().isEmpty)
        try log.record(DispatchLogEntry(outcome: outcome("u", ok: true), at: Date()))
        #expect(log.entries().count == 1)
    }

    @Test func listAnswersWithEntriesTheFlagAndALimit() throws {
        let dir = logDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = DispatchLog(directory: dir)
        for n in 1...3 { try log.record(DispatchLogEntry(outcome: outcome("u\(n)", ok: true), at: Date())) }

        let all = try DispatchLogRPC.list([:], log: log, locked: true)
        #expect(all["entries"]?.arrayValue?.count == 3)
        #expect(all["locked"] == .bool(true))
        #expect(all["capacity"] == .int(200))
        #expect(all["flag"] == .string("deterministicDispatch.enabled"))

        let two = try DispatchLogRPC.list(["limit": .int(2)], log: log, locked: false)
        #expect(two["entries"]?.arrayValue?.compactMap { $0.objectValue?["url"]?.stringValue } == ["u3", "u2"])
        #expect(two["locked"] == .bool(false))

        #expect(throws: RPCError.self) { try DispatchLogRPC.list(["limit": .int(0)], log: log, locked: true) }
        #expect(throws: RPCError.self) { try DispatchLogRPC.list(["limit": .string("x")], log: log, locked: true) }
    }

    @Test func theDispatcherRecordsEachFinishedDispatch() async {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var outcomes: [DispatchOutcome] = []
        }
        let seen = Seen()
        let dispatcher = DeterministicDispatcher(io: .init(
            run: { request in
                request.url.hasSuffix("/1")
                    ? ["status": .string("ok"), "session_id": .string(UUID().uuidString)]
                    : ["status": .string("error"), "step": .string("fetch"), "message": .string("404")]
            },
            sessionName: { _ in "named" },
            notify: { _, _, _ in },
            log: { _ in },
            record: { outcome in seen.lock.withLock { seen.outcomes.append(outcome) } }))
        await dispatcher.start([
            DispatchRequest(url: "https://github.com/a/b/issues/1", origin: .board),
            DispatchRequest(url: "https://github.com/a/b/issues/2", origin: .mcp),
        ])
        await dispatcher.waitUntilIdle()
        let outcomes = seen.lock.withLock { seen.outcomes }
        #expect(outcomes.count == 2)
        let ok = outcomes.first { $0.ok }
        #expect(ok?.sessionName == "named")
        #expect(outcomes.first { !$0.ok }?.request.origin == .mcp)
    }

    // MARK: - `send` and `recreate-terminal`

    @MainActor final class Pane { var received: [String] = [] }

    private func terminalHandlers(
        root: URL, pane: Pane
    ) -> (handlers: [String: CommandRouter.Handler], appState: AppState, work: Session) {
        let appState = AppState()
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let service = SessionService(store: store, appState: appState)
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: .claudeCode)
        let work = Session(name: "w", kind: .work, agentKind: .claudeCode)
        appState.sessions = [primary, work]
        for session in [primary, work] {
            appState.terminals[session.id] = [
                SessionTerminal(sessionID: session.id, cwd: root.path, command: nil, isManaged: false),
            ]
        }
        let handlers = makeEngineTerminalHandlers(
            appState: appState, store: store, sessionService: service, telemetryPort: nil, devRoot: root.path,
            deliverText: { _, text in pane.received.append(text) })
        return (handlers, appState, work)
    }

    private func sendParams(_ appState: AppState, _ id: UUID, _ text: String) -> [String: JSONValue] {
        [
            "session_id": .string(id.uuidString),
            "terminal_id": .string(appState.terminals[id]![0].id.uuidString),
            "text": .string(text),
        ]
    }

    @Test func sendToTheLockedPrimaryIsRefused() async throws {
        let root = try devRoot(flag: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = Pane()
        let (handlers, appState, work) = terminalHandlers(root: root, pane: pane)
        let send = try #require(handlers["send"])

        await #expect {
            _ = try await send(sendParams(appState, AppState.managerSessionID, "hello\n"))
        } throws: { error in
            "\(error.localizedDescription)".contains("deterministicDispatch.enabled")
        }
        #expect(pane.received.isEmpty)

        // A work session still takes `crow send` with the flag on.
        _ = try await send(sendParams(appState, work.id, "hi\n"))
        #expect(pane.received == ["hi\n"])
    }

    @Test func sendToThePrimaryWorksWithTheFlagOff() async throws {
        let root = try devRoot(flag: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = Pane()
        let (handlers, appState, _) = terminalHandlers(root: root, pane: pane)
        let send = try #require(handlers["send"])
        let result = try await send(sendParams(appState, AppState.managerSessionID, "hello\n"))
        #expect(result["sent"] == .bool(true))
        #expect(pane.received == ["hello\n"])
    }

    @Test func mcpSendPromptToTheLockedPrimaryNamesTheFlag() async throws {
        let caller = MCPCaller(kind: .oauth, credentialID: UUID(), tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")
        for flag in [true, false] {
            let root = try devRoot(flag: flag)
            defer { try? FileManager.default.removeItem(at: root) }
            let pane = Pane()
            let (handlers, _, _) = terminalHandlers(root: root, pane: pane)
            let params: [String: JSONValue] = [
                "session_id": .string(AppState.managerSessionID.uuidString),
                "text": .string("hello"),
                MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "send_prompt").json,
            ]
            await #expect {
                _ = try await handlers["send"]!(params)
            } throws: { error in
                let text = "\(error.localizedDescription)"
                return flag ? text.contains("deterministicDispatch.enabled") : text.contains("can't target the primary Manager")
            }
            #expect(pane.received.isEmpty)
        }
    }

    @Test func recreatingTheLockedPrimaryTerminalIsRefused() async throws {
        let root = try devRoot(flag: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (handlers, appState, _) = terminalHandlers(root: root, pane: Pane())
        let params: [String: JSONValue] = [
            "session_id": .string(AppState.managerSessionID.uuidString),
            "terminal_id": .string(appState.terminals[AppState.managerSessionID]![0].id.uuidString),
        ]
        await #expect {
            _ = try await handlers["recreate-terminal"]!(params)
        } throws: { error in
            "\(error.localizedDescription)".contains("deterministicDispatch.enabled")
        }
        // Nothing was torn down.
        #expect(appState.terminals[AppState.managerSessionID]?.count == 1)
    }

    // MARK: - Manager jobs: save

    @Test func aJobCantBeSavedIntoTheLockedPrimary() throws {
        let ids: Set<UUID> = [AppState.managerSessionID, UUID()]
        #expect {
            _ = try JobRPC.resolveManagerTarget(
                AppState.managerSessionID.uuidString, managerSessionIDs: ids, config: config(flag: true))
        } throws: { error in
            guard case RPCError.invalidParams(let message) = error else { return false }
            return message.contains("deterministicDispatch.enabled")
        }
        // Flag off: the primary is a target as before.
        let off = try JobRPC.resolveManagerTarget(
            AppState.managerSessionID.uuidString, managerSessionIDs: ids, config: config(flag: false))
        #expect(off.target == .manager(sessionID: AppState.managerSessionID))
        // Flag on: an extra Manager is still a target.
        let extra = try #require(ids.first { $0 != AppState.managerSessionID })
        let other = try JobRPC.resolveManagerTarget(extra.uuidString, managerSessionIDs: ids, config: config(flag: true))
        #expect(other.target == .manager(sessionID: extra))
    }

    // MARK: - Scratch Explore / Ticket on an item linked to the primary

    private func scratchOpen(flag: Bool) async throws -> (result: Result<[String: JSONValue], Error>, typed: Int) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1805-scratch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = TodoRepository(store: JSONStore(directory: root.appendingPathComponent("store")))
        let appState = AppState()
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: .claudeCode)
        appState.sessions = [primary]
        appState.terminals[primary.id] = [
            SessionTerminal(sessionID: primary.id, name: "Manager", cwd: root.path, isManaged: true),
        ]
        var item = TodoItem(text: "look at the flaky test", workspace: "Corveil")
        item.links.append(TodoLink(type: .session, sessionID: primary.id, label: "Manager"))
        repo.save(item)
        final class Typed: @unchecked Sendable { var count = 0 }
        let typed = Typed()
        let effects = ScratchManagerOpen.Effects(
            createManager: { _, _, _, _ in UUID() },
            managerTerminal: { _ in nil },
            sendLine: { _, _ in typed.count += 1; return true })
        var config = self.config(flag: flag)
        config.workspaces = [WorkspaceInfo(name: "Corveil")]
        let frozen = config
        let briefPath = TodoRPC.explorePromptPath(sessionID: primary.id)
        let previous = FileManager.default.contents(atPath: briefPath)
        defer {
            if let previous { try? previous.write(to: URL(fileURLWithPath: briefPath)) }
            else { try? FileManager.default.removeItem(atPath: briefPath) }
        }
        do {
            let result = try await ScratchManagerOpen.open(
                mode: .explore, params: ["todo_id": .string(item.id.uuidString)], repo: repo,
                appState: appState, devRoot: root.path, config: { frozen }, effects: effects)
            return (.success(result), typed.count)
        } catch {
            return (.failure(error), typed.count)
        }
    }

    @Test func exploreOnAnItemLinkedToTheLockedPrimaryIsRefused() async throws {
        let locked = try await scratchOpen(flag: true)
        guard case .failure(let error) = locked.result else {
            Issue.record("expected a refusal")
            return
        }
        #expect("\(error.localizedDescription)".contains("deterministicDispatch.enabled"))
        #expect(locked.typed == 0)

        // Flag off: the pointer is typed into the primary as before.
        let open = try await scratchOpen(flag: false)
        if case .failure(let error) = open.result { Issue.record("unexpected: \(error)") }
        #expect(open.typed == 1)
    }
}
