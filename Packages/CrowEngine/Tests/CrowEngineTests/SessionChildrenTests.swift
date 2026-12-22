import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// crow#1830: a parent's children on its `list-sessions` row, and the rules
/// behind them (behind the `threads.children` trial flag).
@Suite("SessionChildren")
struct SessionChildrenTests {
    private let t0 = Date(timeIntervalSince1970: 1_797_000_000)

    // MARK: - Who is whose child

    @Test func childrenAreGroupedByParentOldestFirst() {
        let parent = Session(name: "parent", createdAt: t0)
        let other = Session(name: "other", createdAt: t0)
        let late = Session(name: "late", createdAt: t0.addingTimeInterval(60), parentSessionID: parent.id)
        let early = Session(name: "early", createdAt: t0.addingTimeInterval(10), parentSessionID: parent.id)
        let elsewhere = Session(name: "elsewhere", createdAt: t0, parentSessionID: other.id)
        let orphan = Session(name: "orphan", parentSessionID: UUID())
        let byParent = SessionChildren.byParent([parent, other, late, early, elsewhere, orphan])
        #expect(byParent[parent.id]?.map(\.name) == ["early", "late"])
        #expect(byParent[other.id]?.map(\.name) == ["elsewhere"])
        #expect(byParent[late.id] == nil)
    }

    @Test func thePrimaryManagerIsNoOnesParent() {
        // As in the group rules (crow#1826): every session it set up would be
        // its child.
        let child = Session(name: "work", parentSessionID: AppState.managerSessionID)
        #expect(SessionChildren.byParent([child]).isEmpty)
        #expect(SessionChildren.liveCount(of: AppState.managerSessionID, in: [child]) == 0)
    }

    @Test func liveCountSkipsCompletedAndArchivedChildren() {
        let parent = Session(name: "parent")
        let sessions = [
            parent,
            Session(name: "a", status: .active, parentSessionID: parent.id),
            Session(name: "p", status: .paused, parentSessionID: parent.id),
            Session(name: "r", status: .inReview, parentSessionID: parent.id),
            Session(name: "c", status: .completed, parentSessionID: parent.id),
            Session(name: "x", status: .archived, parentSessionID: parent.id),
        ]
        #expect(SessionChildren.liveCount(of: parent.id, in: sessions) == 3)
        #expect(SessionChildren.liveCount(of: UUID(), in: sessions) == 0)
    }

    @Test func flagGatesIt() throws {
        var config = AppConfig()
        #expect(!SessionChildren.isOn(config))
        #expect(!SessionChildren.isOn(nil))
        try ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config)
        #expect(SessionChildren.isOn(config))
    }

    // MARK: - pill

    private func sdkRow(_ fields: [String: JSONValue]) -> [String: JSONValue] {
        var row: [String: JSONValue] = [
            "status": .string("active"), "kind": .string("work"), "agent_runtime": .string("sdk"), "activity": .string("idle"),
            "agent_state": .string("idle"), "pending_request": .null, "usage_limit": .null,
            "last_error_class": .null, "unseen_completion": .bool(false), "parked_at": .null,
        ]
        row.merge(fields) { _, new in new }
        return row
    }

    private func terminalRow(_ fields: [String: JSONValue]) -> [String: JSONValue] {
        var row: [String: JSONValue] = [
            "status": .string("active"), "kind": .string("work"), "agent_runtime": .string("terminal"), "activity": .string("idle"),
            "agent_state": .string("idle"), "usage_limit": .null,
        ]
        row.merge(fields) { _, new in new }
        return row
    }

    @Test func sdkPillFollowsSdkStatusPillsOrder() {
        let approval: JSONValue = .object(["kind": .string("command"), "tool_name": .string("Bash")])
        let question: JSONValue = .object(["kind": .string("user_input"), "tool_name": .string("AskUserQuestion")])
        let limit: JSONValue = .object(["source": .string("runtime")])
        #expect(SessionChildren.pillKind(row: sdkRow(["pending_request": approval, "activity": .string("waiting")])) == "approval")
        #expect(SessionChildren.pillKind(row: sdkRow([
            "pending_request": .object(["kind": .string("plan"), "tool_name": .string("ExitPlanMode")])])) == "approval")
        #expect(SessionChildren.pillKind(row: sdkRow(["pending_request": question])) == "question")
        #expect(SessionChildren.pillKind(row: sdkRow(["activity": .string("working"), "agent_state": .string("working")])) == "working")
        #expect(SessionChildren.pillKind(row: sdkRow(["agent_state": .string("exited")])) == "exited")
        #expect(SessionChildren.pillKind(row: sdkRow(["usage_limit": limit])) == "usage_limit")
        #expect(SessionChildren.pillKind(row: sdkRow([
            "last_error_class": .string("provider_error"), "activity": .string("waiting")])) == "failed")
        #expect(SessionChildren.pillKind(row: sdkRow(["unseen_completion": .bool(true)])) == "completed")
        #expect(SessionChildren.pillKind(row: sdkRow([:])) == nil)

        // Precedence: a request over a run, a run over the red states.
        #expect(SessionChildren.pillKind(row: sdkRow(["pending_request": question, "activity": .string("working")])) == "question")
        #expect(SessionChildren.pillKind(row: sdkRow(["activity": .string("working"), "usage_limit": limit])) == "working")
        // An exited agent's request is stale, and it can't be working.
        #expect(SessionChildren.pillKind(row: sdkRow([
            "agent_state": .string("exited"), "pending_request": approval, "activity": .string("working")])) == "exited")
        // A parked runner reads idle, not exited (crow#1818).
        #expect(SessionChildren.pillKind(row: sdkRow([
            "agent_state": .string("exited"), "parked_at": .string("2026-12-20T10:00:00Z")])) == nil)
        // An interrupted run keeps its error class but reads idle.
        #expect(SessionChildren.pillKind(row: sdkRow(["last_error_class": .string("interrupted")])) == nil)
    }

    @Test func terminalPillFollowsTheGroupHeadingsOrder() {
        #expect(SessionChildren.pillKind(row: terminalRow(["attention": .string("permission_prompt")])) == "approval")
        #expect(SessionChildren.pillKind(row: terminalRow(["attention": .string("question")])) == "question")
        #expect(SessionChildren.pillKind(row: terminalRow(["activity": .string("working")])) == "working")
        #expect(SessionChildren.pillKind(row: terminalRow(["usage_limit": .object([:]), "activity": .string("working")]))
            == "usage_limit")
        #expect(SessionChildren.pillKind(row: terminalRow(["agent_state": .string("exited"), "attention": .string("question")])) == "exited")
        #expect(SessionChildren.pillKind(row: terminalRow(["activity": .string("done")])) == nil)
        #expect(SessionChildren.pillKind(row: terminalRow(["kind": .string("manager"), "activity": .string("working")])) == nil)
    }

    @Test func onlyAnActiveSessionDrawsAPill() {
        for status in ["paused", "inReview", "completed", "archived"] {
            #expect(SessionChildren.pillKind(row: sdkRow(["status": .string(status), "unseen_completion": .bool(true)])) == nil)
            #expect(SessionChildren.pillKind(row: terminalRow(["status": .string(status), "activity": .string("working")])) == nil)
        }
    }

    // MARK: - pr

    @Test func prCarriesTheStateItsBadgeDraws() {
        let id = UUID()
        let link = SessionLink(sessionID: id, label: "PR #12", url: "https://github.com/o/r/pull/12", linkType: .pr)
        #expect(SessionChildren.prJSON(link: nil, status: PRStatus()) == .null)
        #expect(SessionChildren.prJSON(link: link, status: nil) == .object([
            "label": .string("PR #12"), "url": .string("https://github.com/o/r/pull/12"), "state": .null,
        ]))
        let failing = PRStatus(checksPass: .failing, reviewStatus: .changesRequested, mergeable: .mergeable,
                               failedCheckNames: ["lint"])
        #expect(SessionChildren.prJSON(link: link, status: failing) == .object([
            "label": .string("PR #12"), "url": .string("https://github.com/o/r/pull/12"), "state": .string("open"),
            "checks": .string("failing"), "review": .string("changesRequested"), "merge": .string("mergeable"),
            "ready_to_merge": .bool(false), "has_blockers": .bool(true), "failed_checks": .array([.string("lint")]),
        ]))
        let merged = PRStatus(checksPass: .passing, reviewStatus: .approved, mergeable: .merged, isOpen: false)
        #expect(SessionChildren.prJSON(link: link, status: merged).objectValue?["state"] == .string("merged"))
        let closed = PRStatus(isOpen: false)
        #expect(SessionChildren.prJSON(link: link, status: closed).objectValue?["state"] == .string("closed"))
    }

    // MARK: - attach

    @Test @MainActor func attachGivesEachParentItsChildren() {
        let appState = AppState()
        let parent = Session(name: "parent", createdAt: t0)
        let withPR = Session(name: "with-pr", createdAt: t0.addingTimeInterval(1), parentSessionID: parent.id)
        let noPR = Session(name: "no-pr", status: .completed, createdAt: t0.addingTimeInterval(2),
                           parentSessionID: parent.id)
        let loner = Session(name: "loner", createdAt: t0)
        appState.sessions = [parent, withPR, noPR, loner]
        let url = "https://github.com/o/r/pull/12"
        appState.links[withPR.id] = [SessionLink(sessionID: withPR.id, label: "PR #12", url: url, linkType: .pr)]
        appState.prStatus[withPR.id] = PRStatus(checksPass: .passing, reviewStatus: .approved, mergeable: .mergeable)

        var rows: [[String: JSONValue]] = appState.sessions.map { session in
            ["id": .string(session.id.uuidString), "status": .string(session.status.rawValue), "kind": .string("work"),
             "agent_runtime": .string("sdk"), "activity": .string(session.id == withPR.id ? "working" : "idle"),
             "agent_state": .string(session.id == withPR.id ? "working" : "idle")]
        }
        SessionChildren.attach(to: &rows, appState: appState)

        let children = rows[0]["children"]?.arrayValue?.compactMap(\.objectValue) ?? []
        #expect(children.map { $0["name"]?.stringValue } == ["with-pr", "no-pr"])
        #expect(children[0]["id"] == .string(withPR.id.uuidString))
        #expect(children[0]["status"] == .string("active"))
        #expect(children[0]["pill"] == .string("working"))
        #expect(children[0]["pr"]?.objectValue?["label"] == .string("PR #12"))
        #expect(children[0]["pr"]?.objectValue?["url"] == .string(url))
        #expect(children[0]["pr"]?.objectValue?["state"] == .string("open"))
        #expect(children[0]["pr"]?.objectValue?["ready_to_merge"] == .bool(true))
        #expect(children[1]["status"] == .string("completed"))
        #expect(children[1]["pill"] == .null)
        #expect(children[1]["pr"] == .null)
        // No children, no key.
        for index in 1..<rows.count { #expect(rows[index]["children"] == nil) }
    }
}
