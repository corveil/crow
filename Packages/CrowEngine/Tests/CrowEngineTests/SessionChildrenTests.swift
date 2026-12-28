import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// crow#1830: a parent's children on its `list-sessions` row, and the rules
/// behind them.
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

    // MARK: - pill

    private func sdkRow(_ fields: [String: JSONValue]) -> [String: JSONValue] {
        var row: [String: JSONValue] = [
            "status": .string("active"), "kind": .string("work"), "agent_runtime": .string("sdk"), "activity": .string("idle"),
            "agent_state": .string("idle"), "pending_request": .null, "usage_limit": .null,
            "last_error_class": .null, "unseen_completion": .bool(false),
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

        // Precedence: a request over a run, a run over a failed one. A usage
        // limit isn't Working, as in the web's Working section (crow#1979).
        #expect(SessionChildren.pillKind(row: sdkRow(["pending_request": question, "activity": .string("working")])) == "question")
        #expect(SessionChildren.pillKind(row: sdkRow([
            "activity": .string("working"), "last_error_class": .string("provider_error")])) == "working")
        #expect(SessionChildren.pillKind(row: sdkRow(["activity": .string("working"), "usage_limit": limit])) == "usage_limit")
        // An exited agent's request is stale, and it can't be working.
        #expect(SessionChildren.pillKind(row: sdkRow([
            "agent_state": .string("exited"), "pending_request": approval, "activity": .string("working")])) == "exited")
        // An interrupted run keeps its error class but reads idle.
        #expect(SessionChildren.pillKind(row: sdkRow(["last_error_class": .string("interrupted")])) == nil)
    }

    /// crow#1979: the pill and the web's Working section ask one question. An
    /// SDK turn that ended with only a command or Monitor running isn't it.
    @Test func backgroundCommandsAloneAreNotWorking() {
        func task(_ id: String, _ kind: String, parent: String? = nil) -> JSONValue {
            .object(["task_id": .string(id), "kind": .string(kind), "parent_task_id": parent.map { .string($0) } ?? .null])
        }
        func pill(_ tasks: [JSONValue], state: String = "idle") -> String? {
            SessionChildren.pillKind(row: sdkRow([
                "activity": .string("working"), "agent_state": .string(state), "background_tasks": .array(tasks)]))
        }
        #expect(pill([task("b", "shell")]) == nil)
        #expect(pill([task("m", "monitor")]) == nil)
        #expect(pill([task("b", "shell")], state: "working") == "working")
        #expect(pill([task("a", "subagent")]) == "working")
        #expect(pill([task("w", "workflow"), task("b", "shell")]) == "working")
        #expect(pill([task("a", "subagent"), task("b", "shell", parent: "a")]) == "working")
        // crowd holds `working` for the turn that reads the last task's end.
        #expect(pill([]) == "working")
    }

    @Test func terminalPillFollowsTheGroupHeadingsOrder() {
        #expect(SessionChildren.pillKind(row: terminalRow(["attention": .string("permission_prompt")])) == "approval")
        #expect(SessionChildren.pillKind(row: terminalRow(["attention": .string("question")])) == "question")
        #expect(SessionChildren.pillKind(row: terminalRow(["activity": .string("working")])) == "working")
        #expect(SessionChildren.pillKind(row: terminalRow(["usage_limit": .object([:]), "activity": .string("working")]))
            == "usage_limit")
        #expect(SessionChildren.pillKind(row: terminalRow(["agent_state": .string("exited"), "attention": .string("question")])) == "exited")
        #expect(SessionChildren.pillKind(row: terminalRow(["activity": .string("done")])) == nil)
        // An agent that only says it is at its prompt asks for nothing.
        #expect(SessionChildren.pillKind(row: terminalRow(["attention": .string("idle_prompt")])) == nil)
        #expect(SessionChildren.pillKind(row: terminalRow(["kind": .string("manager"), "activity": .string("working")])) == nil)
    }

    /// In review is about the PR (crow#1987): the agent's pill draws all the same.
    @Test func everyOpenSessionDrawsItsPill() {
        for status in ["active", "paused", "inReview"] {
            #expect(SessionChildren.pillKind(row: sdkRow(["status": .string(status), "unseen_completion": .bool(true)])) == "completed")
            #expect(SessionChildren.pillKind(row: terminalRow(["status": .string(status), "activity": .string("working")])) == "working")
        }
        for status in ["completed", "archived"] {
            #expect(SessionChildren.pillKind(row: sdkRow(["status": .string(status), "unseen_completion": .bool(true)])) == nil)
            #expect(SessionChildren.pillKind(row: terminalRow(["status": .string(status), "activity": .string("working")])) == nil)
        }
    }

    /// Waiting on N (review of crow#1830): an SDK session whose own run ended
    /// with a live child of its own, after the red states and before an
    /// unseen completion, as `sdkStatusPill` decides.
    @Test func anSdkSessionWithLiveChildrenWaitsOnThem() {
        let limit: JSONValue = .object(["source": .string("runtime")])
        #expect(SessionChildren.pillKind(row: sdkRow([:]), liveChildren: 2) == "waiting_children")
        #expect(SessionChildren.pillKind(row: sdkRow(["unseen_completion": .bool(true)]), liveChildren: 1)
            == "waiting_children")
        #expect(SessionChildren.pillKind(row: sdkRow(["unseen_completion": .bool(true)]), liveChildren: 0) == "completed")
        // Its own request, run and red states still win.
        #expect(SessionChildren.pillKind(row: sdkRow([
            "pending_request": .object(["kind": .string("user_input")])]), liveChildren: 1) == "question")
        #expect(SessionChildren.pillKind(row: sdkRow([
            "activity": .string("working"), "agent_state": .string("working")]), liveChildren: 1) == "working")
        #expect(SessionChildren.pillKind(row: sdkRow(["agent_state": .string("exited")]), liveChildren: 1) == "exited")
        #expect(SessionChildren.pillKind(row: sdkRow(["usage_limit": limit]), liveChildren: 1) == "usage_limit")
        #expect(SessionChildren.pillKind(row: sdkRow([
            "last_error_class": .string("provider_error"), "activity": .string("waiting")]), liveChildren: 1) == "failed")
        // A terminal session has no Waiting on N.
        #expect(SessionChildren.pillKind(row: terminalRow([:]), liveChildren: 1) == nil)
    }

    /// An In review SDK session is held for its children too (review of crow#1830).
    @Test func anSdkSessionInReviewWaitsOnItsChildren() {
        for status in ["inReview", "paused"] {
            #expect(SessionChildren.pillKind(row: sdkRow(["status": .string(status)]), liveChildren: 1) == "waiting_children")
            #expect(SessionChildren.pillKind(row: sdkRow([
                "status": .string(status), "activity": .string("working"), "agent_state": .string("working")]),
                liveChildren: 1) == "working")
            #expect(SessionChildren.pillKind(row: sdkRow(["status": .string(status)]), liveChildren: 0) == nil)
        }
        for status in ["completed", "archived"] {
            #expect(SessionChildren.pillKind(row: sdkRow(["status": .string(status)]), liveChildren: 1) == nil)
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

    /// A Manager a child handed work to is listed as its child, and isn't
    /// waited on (review of crow#1986).
    @Test @MainActor func aManagerChildIsListedButNotWaitedOn() {
        let appState = AppState()
        let parent = Session(name: "parent", createdAt: t0)
        let child = Session(name: "child", createdAt: t0.addingTimeInterval(1), parentSessionID: parent.id)
        let manager = Session(name: "handoff", kind: .manager, createdAt: t0.addingTimeInterval(2),
                              parentSessionID: child.id)
        appState.sessions = [parent, child, manager]
        var rows: [[String: JSONValue]] = appState.sessions.map { session in
            ["id": .string(session.id.uuidString), "status": .string("active"),
             "kind": .string(session.kind.rawValue), "agent_runtime": .string("sdk"),
             "activity": .string("idle"), "agent_state": .string("idle"),
             "unseen_completion": .bool(session.id == child.id)]
        }
        SessionChildren.attach(to: &rows, appState: appState)
        let inParent = rows[0]["children"]?.arrayValue?.first?.objectValue
        #expect(inParent?["kind"] == .string("work"))
        #expect(inParent?["pill"] == .string("completed"), "its own finish, not Waiting on 1")
        let inChild = rows[1]["children"]?.arrayValue?.first?.objectValue
        #expect(inChild?["name"] == .string("handoff"))
        #expect(inChild?["kind"] == .string("manager"))
        // Completing the child by hand still says the Manager runs on.
        #expect(SessionChildren.liveCount(of: child.id, in: appState.sessions) == 1)
    }

    /// A child that is itself waiting on a child of its own says so in its
    /// parent's `children`, as its own row does (review of crow#1830).
    @Test @MainActor func aChildWaitingOnItsOwnChildReadsWaitingOnN() {
        let appState = AppState()
        let parent = Session(name: "parent", createdAt: t0)
        let child = Session(name: "child", createdAt: t0.addingTimeInterval(1), parentSessionID: parent.id)
        let grandchild = Session(name: "grandchild", createdAt: t0.addingTimeInterval(2), parentSessionID: child.id)
        // The grandchild comes first, so the order rows are built in can't matter.
        appState.sessions = [grandchild, parent, child]

        var rows: [[String: JSONValue]] = appState.sessions.map { session in
            ["id": .string(session.id.uuidString), "status": .string("active"), "kind": .string("work"),
             "agent_runtime": .string("sdk"), "activity": .string(session.id == grandchild.id ? "working" : "idle"),
             "agent_state": .string(session.id == grandchild.id ? "working" : "idle"),
             "unseen_completion": .bool(session.id == child.id)]
        }
        SessionChildren.attach(to: &rows, appState: appState)
        let parentRow = rows.first { $0["id"] == .string(parent.id.uuidString) }
        let childRow = rows.first { $0["id"] == .string(child.id.uuidString) }
        let entry = parentRow?["children"]?.arrayValue?.first?.objectValue
        #expect(entry?["name"] == .string("child"))
        #expect(entry?["pill"] == .string("waiting_children"), "not completed: its child is still working")
        #expect(childRow?["children"]?.arrayValue?.first?.objectValue?["pill"] == .string("working"))

        // Once the grandchild completes, the child's unseen finish shows.
        var done = grandchild
        done.status = .completed
        appState.sessions = [done, parent, child]
        var after = rows.map { row in row.filter { $0.key != "children" } }
        SessionChildren.attach(to: &after, appState: appState)
        let again = after.first { $0["id"] == .string(parent.id.uuidString) }?["children"]?.arrayValue?.first?.objectValue
        #expect(again?["pill"] == .string("completed"))
    }
}
