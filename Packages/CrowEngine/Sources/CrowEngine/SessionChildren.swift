import CrowCore
import CrowIPC
import Foundation

/// A parent session's children on its `list-sessions` row, and what they
/// hold back (crow#1830).
///
/// A child is any session whose `parentSessionID` names the parent (crow#1820,
/// crow#1823): a ticketless child from `crow spawn-child`, or any other session
/// the parent's agent started. For every parent:
///
/// - the parent's `list-sessions` row carries `children` (``attach(to:appState:)``),
///   which the web sidebar row and session header draw as chips, and from which
///   an SDK parent whose own run ended draws **Waiting on N**;
/// - auto-complete on a parent's own PR or ticket waits while any child holds it (``holdsParent(_:)``), except on a review's verdict or a job's run
///   (``SessionCompletionController/decideSessionCompletions(candidateSessions:linksBySessionID:openIssueURLs:closedIssueURLs:prsByURL:prDataComplete:childrenByParentID:)``);
/// - `crow set-status <id> completed` says how many children are still live.
///
/// "Live" is ``ChildSpawn/isLive(_:)``. The hold and Waiting on N leave out
/// Managers (``holdsParent(_:)``), and the spawn cap counts only the live
/// children `spawn-child` started.
public enum SessionChildren {
    /// Every parent's children, oldest first, keyed by the parent's id. The
    /// primary Manager is no one's parent here, nor in the sidebar's
    /// nesting (crow#1984): most work starts there, and every session it ever set up
    /// would be its child.
    public static func byParent(_ sessions: [Session]) -> [UUID: [Session]] {
        var out: [UUID: [Session]] = [:]
        for session in sessions {
            guard let parent = session.parentSessionID, parent != AppState.managerSessionID,
                  parent != session.id else { continue }
            out[parent, default: []].append(session)
        }
        for key in out.keys {
            out[key]?.sort { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        }
        return out
    }

    /// Whether `child` keeps its parent from completing, and counts in its
    /// Waiting on N: any live child but a Manager. Nothing completes a Manager
    /// except the operator, so a session that handed work to one with
    /// `create-manager` or `todo explore` would stay open for good (crow#1986).
    public static func holdsParent(_ child: Session) -> Bool {
        ChildSpawn.isLive(child) && !child.isManager
    }

    /// How many of `parent`'s children are live, Managers included: what
    /// `crow set-status <id> completed` says it leaves running.
    public static func liveCount(of parent: UUID, in sessions: [Session]) -> Int {
        guard parent != AppState.managerSessionID else { return 0 }
        return sessions.filter { $0.parentSessionID == parent && $0.id != parent && ChildSpawn.isLive($0) }.count
    }

    // MARK: - The `children` field

    /// The kind of pill a session's row draws, read from its finished
    /// `list-sessions` row, or nil for none. The web's `sdkStatusPill` order
    /// for an SDK session (approval, question, working, exited, usage_limit,
    /// failed, waiting_children, completed), and its folded heading's order for
    /// a terminal one (`groupMemberPill`: exited, approval or question,
    /// usage_limit, working). A terminal Manager never draws one. A plan
    /// waiting for approval is `approval`: `plan` is a label the web
    /// chooses.
    ///
    /// `waiting_children` is **Waiting on N**: an SDK session whose own run
    /// ended while `liveChildren` of its own children hold it
    /// (``holdsParent(_:)``). An active
    /// session draws any of these; an In review or Paused SDK session draws
    /// Waiting on N alone, since its completion is held the same way.
    public static func pillKind(row: [String: JSONValue], liveChildren: Int = 0) -> String? {
        let status = row["status"]?.stringValue
        let active = status == SessionStatus.active.rawValue
        let activity = row["activity"]?.stringValue
        let usageLimited = isPresent(row["usage_limit"])
        let exited = row["agent_state"]?.stringValue == AgentReadinessState.exited.rawValue
        if row["agent_runtime"]?.stringValue == AgentRuntime.sdk.rawValue {
            let kind: String? = {
                if !exited, let pending = row["pending_request"]?.objectValue {
                    return pending["kind"]?.stringValue == "user_input" ? "question" : "approval"
                }
                if isWorking(row) { return "working" }
                if exited { return "exited" }
                if usageLimited { return "usage_limit" }
                if isPresent(row["last_error_class"]) && activity == "waiting" { return "failed" }
                if liveChildren > 0 { return waitingOnChildren }
                if row["unseen_completion"]?.boolValue == true { return "completed" }
                return nil
            }()
            if active { return kind }
            let held = status == SessionStatus.inReview.rawValue || status == SessionStatus.paused.rawValue
            return held && kind == waitingOnChildren ? kind : nil
        }
        guard active, row["kind"]?.stringValue != SessionKind.manager.rawValue else { return nil }
        if exited { return "exited" }
        if let attention = row["attention"]?.stringValue {
            return attention == "question" ? "question" : "approval"
        }
        if usageLimited { return "usage_limit" }
        if isWorking(row) { return "working" }
        return nil
    }

    /// Whether a row reads Working: the web's `workingNow`, which its Working
    /// pill and its Working section share (crow#1979). The agent runs a turn,
    /// or its background subagents or workflows do, and it waits on nothing.
    ///
    /// An SDK session whose turn ended keeps `activity: working` while a
    /// background command or Monitor runs on (crow#1696). That alone isn't
    /// working: a dev server never ends, and the reply is there to read. With
    /// no task left, crowd holds `working` for the turn that reads the last
    /// one's end, so that is.
    static func isWorking(_ row: [String: JSONValue]) -> Bool {
        let state = row["agent_state"]?.stringValue
        guard row["activity"]?.stringValue == "working",
              state != AgentReadinessState.exited.rawValue,
              !["attention", "pending_request", "usage_limit", "review_prompt_stop"].contains(where: { isPresent(row[$0]) })
        else { return false }
        let turnEnded = state == AgentReadinessState.idle.rawValue || state == AgentReadinessState.usageLimited.rawValue
        guard row["agent_runtime"]?.stringValue == AgentRuntime.sdk.rawValue, turnEnded else { return true }
        // A task another live one started (a subagent's command) is that one's.
        let tasks = (row["background_tasks"]?.arrayValue ?? []).compactMap(\.objectValue)
        let ids = Set(tasks.compactMap { $0["task_id"]?.stringValue })
        let own = tasks.filter { task in task["parent_task_id"]?.stringValue.map { !ids.contains($0) } ?? true }
        return own.isEmpty || own.contains { ["subagent", "workflow"].contains($0["kind"]?.stringValue) }
    }

    /// The pill kind for **Waiting on N**.
    public static let waitingOnChildren = "waiting_children"

    /// A child's `pr`: its primary `pr` link's `label` and `url`, and, once
    /// Crow has read the PR, the state its own sidebar badge draws: `state`
    /// (`open`, `merged` or `closed`), `checks`, `review`, `merge`,
    /// `ready_to_merge`, `has_blockers` and `failed_checks`, in the values
    /// `list-sessions-live`'s `pr` uses. Null with no `pr` link.
    public static func prJSON(link: SessionLink?, status: PRStatus?) -> JSONValue {
        guard let link else { return .null }
        var pr: [String: JSONValue] = [
            "label": .string(link.label),
            "url": .string(link.url),
        ]
        if let status {
            pr["state"] = .string(status.isMerged ? "merged" : (status.isOpen ? "open" : "closed"))
            pr["checks"] = .string(status.checksPass.rawValue)
            pr["review"] = .string(status.reviewStatus.rawValue)
            pr["merge"] = .string(status.mergeable.rawValue)
            pr["ready_to_merge"] = .bool(status.isReadyToMerge)
            pr["has_blockers"] = .bool(status.hasBlockers)
            pr["failed_checks"] = .array(status.failedCheckNames.map { .string($0) })
        } else {
            pr["state"] = .null
        }
        return .object(pr)
    }

    /// One `children` entry: `id`, `name`, `kind`, `status`, `pill`
    /// (``pillKind(row:liveChildren:)``, or null) and `pr`
    /// (``prJSON(link:status:)``). `liveChildren` counts the child's own
    /// children that hold it.
    public static func entry(
        child: Session, row: [String: JSONValue]?, liveChildren: Int = 0, pr: JSONValue
    ) -> JSONValue {
        .object([
            "id": .string(child.id.uuidString),
            "name": .string(child.name),
            "kind": .string(child.kind.rawValue),
            "status": .string(child.status.rawValue),
            "pill": (row.flatMap { pillKind(row: $0, liveChildren: liveChildren) }).map { .string($0) } ?? .null,
            "pr": pr,
        ])
    }

    /// Give each parent's finished `list-sessions` row its `children`, read
    /// from its children's own rows and their own children (so a child's
    /// `pill` is what its own row draws, Waiting on N included) and from the
    /// PR state its badge draws. A session with no children gets no key.
    @MainActor
    public static func attach(to rows: inout [[String: JSONValue]], appState: AppState) {
        let children = byParent(appState.sessions)
        guard !children.isEmpty else { return }
        let liveByParent = children.mapValues { $0.filter(holdsParent).count }
        var rowIndex: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            if let id = row["id"]?.stringValue { rowIndex[id] = index }
        }
        for (parent, kids) in children {
            guard let parentIndex = rowIndex[parent.uuidString] else { continue }
            rows[parentIndex]["children"] = .array(kids.map { child in
                let link = appState.links(for: child.id).first { $0.linkType == .pr }
                return entry(
                    child: child,
                    row: rowIndex[child.id.uuidString].map { rows[$0] },
                    liveChildren: liveByParent[child.id] ?? 0,
                    pr: prJSON(link: link, status: appState.prStatus[child.id]))
            })
        }
    }

    private static func isPresent(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        if case .null = value { return false }
        return true
    }
}
