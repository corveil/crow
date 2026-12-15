import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowIPC
@testable import CrowEngine

/// crow#1757: secondary links (`add-link --secondary` and auto-capture from an
/// SDK session's replies) live beside the primary ticket / PR links without
/// ever being read as one.
@Suite("Secondary links")
@MainActor
struct SecondaryLinkTests {
    private struct Harness {
        let router: CommandRouter
        let appState: AppState
        let store: JSONStore
        let sessionID: UUID
    }

    private func harness() throws -> Harness {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-secondary-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let session = Session(name: "secondary-links")
        appState.sessions.append(session)
        store.mutate { $0.sessions.append(session) }
        let ctx = EngineContext(
            appState: appState, store: store, sessionService: service, issueTracker: nil,
            telemetryPort: nil, devRoot: tmp.path, hostBridge: NoopHostBridge(),
            loadConfig: { nil }, applyConfig: { _ in nil })
        return Harness(router: makeEngineRouter(ctx), appState: appState, store: store, sessionID: session.id)
    }

    private func call(_ h: Harness, _ method: String, _ params: [String: JSONValue]) async -> JSONRPCResponse {
        var p = params
        p["session_id"] = .string(h.sessionID.uuidString)
        return await h.router.handle(request: JSONRPCRequest(id: 1, method: method, params: p))
    }

    private func addSecondary(_ h: Harness, _ url: String, label: String = "page") async -> JSONRPCResponse {
        await call(h, "add-link", ["label": .string(label), "url": .string(url), "type": .string("custom"),
                                   "role": .string("secondary")])
    }

    private func session(_ h: Harness) throws -> Session {
        try #require(h.appState.sessions.first(where: { $0.id == h.sessionID }))
    }

    // MARK: - add-link --secondary

    @Test("a secondary link is stored with its role and listed by list-links")
    func secondaryIsStoredAndListed() async throws {
        let h = try harness()
        let added = await addSecondary(h, "https://dash.example.com/run/7", label: "Results")
        #expect(added.error == nil)
        #expect(added.result?["skipped"] == .bool(false))
        let stored = try #require(h.store.data.links.first)
        #expect(stored.role == .secondary)
        #expect(stored.linkType == .custom)

        let listed = await call(h, "list-links", [:])
        let row = try #require(listed.result?["links"]?.arrayValue?.first?.objectValue)
        #expect(row["role"] == .string("secondary"))
        #expect(row["label"] == .string("Results"))
        #expect(row["pinned"] == nil)
    }

    @Test("list-links reports old links, stored without a role, as primary")
    func legacyLinkListsAsPrimary() async throws {
        let h = try harness()
        let legacy = SessionLink(sessionID: h.sessionID, label: "PR #1", url: "https://github.com/o/r/pull/1",
                                 linkType: .pr)
        h.appState.links[h.sessionID] = [legacy]
        let listed = await call(h, "list-links", [:])
        let row = try #require(listed.result?["links"]?.arrayValue?.first?.objectValue)
        #expect(row["role"] == .string("primary"))
    }

    @Test("a secondary link must be type custom")
    func secondaryMustBeCustom() async throws {
        let h = try harness()
        let response = await call(h, "add-link", [
            "label": .string("PR"), "url": .string("https://github.com/o/r/pull/2"),
            "type": .string("pr"), "role": .string("secondary"),
        ])
        #expect(response.error != nil)
        #expect(h.appState.allLinks(for: h.sessionID).isEmpty)
    }

    @Test("a secondary GitHub issue link never becomes the session's ticket")
    func secondaryIssueIsNotTheTicket() async throws {
        let h = try harness()
        _ = await addSecondary(h, "https://github.com/corveil/crow/issues/1757", label: "Epic")
        let s = try session(h)
        #expect(s.ticketURL == nil)
        #expect(s.provider == nil)
        #expect(h.appState.links(for: h.sessionID).isEmpty)
        #expect(s.effectiveTicketURL(from: h.appState.allLinks(for: h.sessionID)) == nil)
        #expect(s.status == .active)
    }

    @Test("a secondary GitHub PR link is never the session's PR, and doesn't block the real one")
    func secondaryPRIsNotThePR() async throws {
        let h = try harness()
        let url = "https://github.com/corveil/crow/pull/1800"
        _ = await addSecondary(h, url, label: "Someone's PR")
        #expect(!h.appState.links(for: h.sessionID).contains { $0.linkType == .pr })
        #expect(h.appState.producedPR(for: try session(h)) == nil)

        // The session registers its own PR at the same URL: it is added as
        // primary, and takes the secondary link's place.
        let pr = await call(h, "add-link", ["label": .string("PR #1800"), "url": .string(url), "type": .string("pr")])
        #expect(pr.result?["skipped"] == .bool(false))
        let all = h.appState.allLinks(for: h.sessionID)
        #expect(all.count == 1)
        #expect(all.first?.linkType == .pr)
        #expect(all.first?.isSecondary == false)
        #expect(h.store.data.links.count == 1)
        #expect(h.store.data.links.first?.linkType == .pr)
    }

    @Test("a secondary link for a URL the session already has is skipped")
    func secondaryDuplicateIsSkipped() async throws {
        let h = try harness()
        _ = await call(h, "add-link", ["label": .string("PR #3"), "url": .string("https://github.com/o/r/pull/3"),
                                       "type": .string("pr")])
        let dupOfPrimary = await addSecondary(h, "https://github.com/o/r/pull/3/")
        #expect(dupOfPrimary.result?["skipped"] == .bool(true))
        _ = await addSecondary(h, "https://dash.example.com/")
        let again = await addSecondary(h, "https://dash.example.com")
        #expect(again.result?["skipped"] == .bool(true))
        #expect(h.appState.allLinks(for: h.sessionID).count == 2)
    }

    // MARK: - edit-link / remove-link

    @Test("pin and hide a secondary link; neither applies to a primary one")
    func pinAndHide() async throws {
        let h = try harness()
        let added = await addSecondary(h, "https://dash.example.com/")
        let id = try #require(added.result?["link_id"]?.stringValue)
        let pinned = await call(h, "edit-link", ["link_id": .string(id), "pinned": .bool(true)])
        #expect(pinned.result?["updated"] == .int(1))
        #expect(h.store.data.links.first?.isPinned == true)
        _ = await call(h, "edit-link", ["link_id": .string(id), "hidden": .bool(true)])
        #expect(h.appState.visibleSecondaryLinks(for: h.sessionID).isEmpty)
        #expect(h.appState.allLinks(for: h.sessionID).first?.isHidden == true)

        let pr = await call(h, "add-link", ["label": .string("PR"), "url": .string("https://github.com/o/r/pull/4"),
                                            "type": .string("pr")])
        let prID = try #require(pr.result?["link_id"]?.stringValue)
        let refused = await call(h, "edit-link", ["link_id": .string(prID), "pinned": .bool(true)])
        #expect(refused.error != nil)
        let retype = await call(h, "edit-link", ["link_id": .string(id), "type": .string("pr")])
        #expect(retype.error != nil)
    }

    @Test("remove-link removes a secondary link")
    func removeSecondary() async throws {
        let h = try harness()
        _ = await addSecondary(h, "https://dash.example.com/")
        let removed = await call(h, "remove-link", ["url": .string("https://dash.example.com/")])
        #expect(removed.result?["removed"] == .int(1))
        #expect(h.store.data.links.isEmpty)
    }

    // MARK: - Capture from an SDK session

    private func event(_ h: Harness, _ item: AgentRuntimeItem) -> AgentRuntimeEvent {
        AgentRuntimeEvent(sessionID: h.sessionID, at: "2026-12-15T00:00:00Z", body: .itemUpserted(item))
    }

    @Test("only completed assistant messages are read, never tool output")
    func assistantTextsOnly() throws {
        let h = try harness()
        let events = [
            event(h, AgentRuntimeItem(itemID: "a", turnID: "t", kind: .assistantMessage, status: .completed,
                                      text: "https://dash.example.com/")),
            event(h, AgentRuntimeItem(itemID: "b", turnID: "t", kind: .assistantMessage, status: .running,
                                      text: "https://streaming.example.com/")),
            event(h, AgentRuntimeItem(itemID: "c", turnID: "t", kind: .toolCall, status: .completed,
                                      toolName: "Bash", outputText: "https://api.github.com/repos/o/r\n")),
            event(h, AgentRuntimeItem(itemID: "d", turnID: "t", kind: .userMessage, status: .completed,
                                      text: "https://operator.example.com/")),
            event(h, AgentRuntimeItem(itemID: "e", turnID: "t", parentItemID: "task", kind: .assistantMessage,
                                      status: .completed, text: "[report](https://sub.example.com/)")),
        ]
        #expect(SecondaryLinkCaptureService.assistantTexts(in: events) == [
            "https://dash.example.com/", "[report](https://sub.example.com/)",
        ])
    }

    @Test("a posted URL and a markdown link each add one secondary link, once")
    func captureAddsEachURLOnce() throws {
        let h = try harness()
        let first = SecondaryLinkCaptureService.capture(
            texts: ["Done:\nhttps://dash.example.com/results\n", "See [the plan](https://claude.ai/artifact/p1)."],
            sessionID: h.sessionID, appState: h.appState, store: h.store)
        #expect(first.map(\.url) == ["https://dash.example.com/results", "https://claude.ai/artifact/p1"])
        #expect(first.map(\.label) == ["dash.example.com/results", "the plan"])
        let again = SecondaryLinkCaptureService.capture(
            texts: ["Again: [results](https://dash.example.com/results)"],
            sessionID: h.sessionID, appState: h.appState, store: h.store)
        #expect(again.isEmpty)
        let none = SecondaryLinkCaptureService.capture(
            texts: ["```\ncurl https://api.example.com/x\n```"],
            sessionID: h.sessionID, appState: h.appState, store: h.store)
        #expect(none.isEmpty)
        #expect(h.store.data.links.count == 2)
        #expect(h.store.data.links.allSatisfy { $0.isSecondary && $0.linkType == .custom })
        // The primary view stays empty: status, ticket and PR don't move.
        #expect(h.appState.links(for: h.sessionID).isEmpty)
        #expect(try session(h).ticketURL == nil)
    }

    @Test("capture keeps the cap, dropping the oldest unpinned link")
    func captureKeepsTheCap() throws {
        let h = try harness()
        let texts = (0..<SessionLinkCapture.maxSecondaryLinks).map { "https://e.example.com/\($0)" }
        SecondaryLinkCaptureService.capture(texts: texts, sessionID: h.sessionID, appState: h.appState, store: h.store)
        #expect(h.store.data.links.count == SessionLinkCapture.maxSecondaryLinks)
        SecondaryLinkCaptureService.capture(
            texts: ["https://e.example.com/new"], sessionID: h.sessionID, appState: h.appState, store: h.store)
        #expect(h.store.data.links.count == SessionLinkCapture.maxSecondaryLinks)
        #expect(!h.store.data.links.contains { $0.url == "https://e.example.com/0" })
        #expect(h.store.data.links.last?.url == "https://e.example.com/new")
        #expect(h.appState.allLinks(for: h.sessionID).map(\.id) == h.store.data.links.map(\.id))
    }

    @Test("a session crowd no longer has captures nothing")
    func unknownSessionCapturesNothing() throws {
        let h = try harness()
        let added = SecondaryLinkCaptureService.capture(
            texts: ["https://dash.example.com/"], sessionID: UUID(), appState: h.appState, store: h.store)
        #expect(added.isEmpty)
        #expect(h.store.data.links.isEmpty)
    }
}
