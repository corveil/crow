import CrowCore
import Foundation

/// The body of the live-state push to Corveil (crow#1825): every opted-in
/// session's state, and the decision pages and reviews that wait on this user.
///
/// It reads the RPCs MCP reads, through the same ``MCPInvoke``, and maps them
/// the way the MCP tools do, so the fleet view and `list_stuck_sessions` can't
/// disagree:
///
/// - `list-sessions` gives each session's status, activity, attention and,
///   for an SDK session, `pending_request`, `doing_now` and `working_since`;
/// - `list-sessions-live` gives the PR link, the checks and the auto-merge and
///   auto-rebase verdicts, which ``MCPToolCatalog/stuckReasons(row:live:idleMinutes:now:)``
///   reads, as `list_stuck_sessions` does;
/// - `get-agent-snapshot` (limit 1, as the Inbox reads it) gives a waiting SDK
///   session's open request in full: the question and its options, or the tool
///   call an approval would allow;
/// - `page-list` and `list-reviews` give the two extra sections.
///
/// Which sessions a destination gets is the caller's ``Scope``: crowd sends
/// each Corveil destination only its own workspaces' sessions. Every string
/// goes through ``ActivityScrubber`` (gateway keys, the destinations' keys,
/// the worktree and home paths), and the result is fitted to Corveil's caps by
/// ``fit(_:maxBytes:maxSessions:)``, which drops the content fields first.
public enum FleetSnapshot {

    // MARK: - Corveil's limits

    // What Corveil keeps of each field (T12 of the epic). It truncates longer
    // text itself; crowd cuts first so a body stays small.
    static let maxNameChars = 200
    static let maxSlugChars = 64
    static let maxRepoChars = 200
    static let maxWorkspaceChars = 128
    static let maxStuckReasons = 8
    static let maxTitleChars = 2_000
    static let maxOptions = 12
    static let maxOptionChars = 200
    static let maxGrantToolChars = 128
    static let maxGrantTargetChars = 1_000
    static let maxDoingNowChars = 1_000
    /// At most this many pages and reviews: sections Corveil doesn't store yet,
    /// kept small.
    public static let maxPages = 100
    public static let maxReviews = 200
    static let maxPageTitleChars = 200
    static let maxReviewTitleChars = 300

    /// How long a session must have waited before it also counts as
    /// `idle_too_long`: `list_stuck_sessions`' default.
    public static let idleMinutes = 60

    /// The activities Corveil accepts. Its fleet view lists them in this order.
    public static let activities = ["needs_approval", "waiting_input", "working", "idle", "done"]

    /// The request kinds that ask for an answer rather than an approval.
    static let inputKinds: Set<String> = ["user_input", "mcp_elicitation"]

    /// Conversation content: what Corveil shows only to people granted it,
    /// and what ``fit(_:maxBytes:maxSessions:)`` drops first.
    /// A pending request's `kind` is metadata and stays.
    public static let contentFields = ["doing_now", "pending_request.title", "pending_request.options", "pending_request.grants"]

    // MARK: - Reading

    /// What one pass read. One read serves every destination.
    public struct Source: Sendable, Equatable {
        /// `list-sessions`' rows.
        public var sessions: [[String: JSONValue]]
        /// `list-sessions-live`'s rows, keyed by upper-case session id.
        public var live: [String: JSONValue]
        /// `get-agent-snapshot`'s answer for each waiting SDK session, by
        /// session id. A session whose read failed is missing: it is sent
        /// with its request's kind only.
        public var snapshots: [String: [String: JSONValue]]
        /// `page-list`'s pages; nil when the read failed, so the section is
        /// left out rather than sent empty.
        public var pages: [[String: JSONValue]]?
        /// `list-reviews`' rows; nil when the read failed, or when crowd hasn't
        /// read the reviews since it started (`loaded` isn't true).
        public var reviews: [[String: JSONValue]]?

        public init(
            sessions: [[String: JSONValue]], live: [String: JSONValue] = [:],
            snapshots: [String: [String: JSONValue]] = [:],
            pages: [[String: JSONValue]]? = nil, reviews: [[String: JSONValue]]? = nil
        ) {
            self.sessions = sessions
            self.live = live
            self.snapshots = snapshots
            self.pages = pages
            self.reviews = reviews
        }
    }

    /// Read everything a snapshot needs. `list-sessions` and
    /// `list-sessions-live` must answer: a snapshot without them would read as
    /// every session ended, so the pass throws instead. The rest is best
    /// effort. `wantsContent` picks the rows whose open request is read in
    /// full (crowd passes the opted-in ones); only a waiting SDK session's is.
    public static func read(
        _ invoke: @escaping MCPInvoke,
        wantsContent: @Sendable ([String: JSONValue]) -> Bool = { _ in true }
    ) async throws -> Source {
        // The live rows first: they say whether a PR's status was read. If the
        // first board poll lands between the two calls, the PR still counts as
        // unread, rather than as read with reasons from before the poll.
        let live = (try await invoke("list-sessions-live", [:]))["sessions"]?.objectValue ?? [:]
        let sessions = (try await invoke("list-sessions", [:])["sessions"]?.arrayValue ?? []).compactMap(\.objectValue)

        var snapshots: [String: [String: JSONValue]] = [:]
        for row in sessions where readsPendingContent(row) && wantsContent(row) {
            guard let id = row["id"]?.stringValue else { continue }
            if let snapshot = try? await invoke("get-agent-snapshot", ["session_id": .string(id), "limit": .int(1)]) {
                snapshots[id] = snapshot
            }
        }
        let pages = (try? await invoke("page-list", [:]))?["pages"]?.arrayValue.map { $0.compactMap(\.objectValue) }
        // Just after a start the list is empty because nothing has read it yet.
        // Corveil takes an empty list as every review done (crow#1928).
        let reviewsReply = try? await invoke("list-reviews", [:])
        let reviews = reviewsReply?["loaded"]?.boolValue == true
            ? reviewsReply?["reviews"]?.arrayValue.map { $0.compactMap(\.objectValue) } : nil
        return Source(sessions: sessions, live: live, snapshots: snapshots, pages: pages, reviews: reviews)
    }

    /// Whether a row's open request is worth reading in full: an SDK session
    /// that is still open, names a request, and waits on it now (`attention`
    /// is set only while a runner can take the answer, so a request whose
    /// agent exited is stale, as on its sidebar pill).
    static func readsPendingContent(_ row: [String: JSONValue]) -> Bool {
        row["agent_runtime"]?.stringValue == "sdk" && !isFinished(row)
            && row["pending_request"]?.objectValue != nil && isWaitingOnRequest(row)
    }

    /// `attention` names what the agent waits on right now.
    static func isWaitingOnRequest(_ row: [String: JSONValue]) -> Bool {
        !(row["attention"]?.stringValue ?? "").isEmpty
    }

    // MARK: - Building

    /// Which of the read rows one destination gets, and what to scrub.
    public struct Scope: Sendable, Equatable {
        /// The destination's workspaces, as configured.
        public var workspaces: [String]
        /// Each session's workspace by session id, as log sync resolves it.
        /// A session with none, or another one, is never sent.
        public var sessionWorkspaces: [String: String]
        /// Each review's workspace by repo slug (`owner/repo`), from the
        /// workspaces' repo lists.
        public var reviewWorkspaces: [String: String]
        /// The keys to redact wherever they appear: every destination's.
        public var secrets: [String]
        /// This machine's home directory, read as `~`.
        public var homeDirectory: String?

        public init(
            workspaces: [String], sessionWorkspaces: [String: String],
            reviewWorkspaces: [String: String] = [:], secrets: [String] = [], homeDirectory: String? = nil
        ) {
            self.workspaces = workspaces
            self.sessionWorkspaces = sessionWorkspaces
            self.reviewWorkspaces = reviewWorkspaces
            self.secrets = secrets
            self.homeDirectory = homeDirectory
        }

        func includes(workspace: String?) -> Bool {
            guard let workspace else { return false }
            let lower = workspace.lowercased()
            return workspaces.contains { $0.lowercased() == lower }
        }
    }

    /// One destination's body: `{sessions, pages, reviews}`. `pages` and
    /// `reviews` are left out when their read failed, and `reviews` also until
    /// crowd has read them since it started: Corveil keeps the last list of a
    /// section that is left out, and takes an empty one as final. It ignores
    /// the sections it doesn't store yet.
    public static func build(_ source: Source, scope: Scope, now: Date) -> [String: JSONValue] {
        var sessions: [JSONValue] = []
        var sentIDs: Set<String> = []
        for row in source.sessions {
            guard let id = row["id"]?.stringValue,
                  let workspace = scope.sessionWorkspaces[id], scope.includes(workspace: workspace)
            else { continue }
            sentIDs.insert(id.uppercased())
            let scrubber = ActivityScrubber(
                localPath: nil, secrets: scope.secrets, worktreePath: row["worktree_path"]?.stringValue,
                homeDirectory: scope.homeDirectory)
            let object = session(
                row, live: source.live[id.uppercased()]?.objectValue ?? source.live[id]?.objectValue ?? [:],
                snapshot: source.snapshots[id], workspace: workspace, now: now)
            sessions.append(scrubber.clean(.object(object)))
        }

        let scrubber = ActivityScrubber(localPath: nil, secrets: scope.secrets, homeDirectory: scope.homeDirectory)
        var body: [String: JSONValue] = ["sessions": .array(sessions)]
        if let pages = source.pages {
            body["pages"] = scrubber.clean(.array(Self.pages(pages, sentIDs: sentIDs)))
        }
        if let reviews = source.reviews {
            body["reviews"] = scrubber.clean(.array(Self.reviews(reviews, scope: scope)))
        }
        return body
    }

    /// One session as Corveil takes it. Fields with no value are left out.
    /// `stuck_reasons` is there even when empty, which tells Corveil nothing is
    /// stuck, and is left out while the PR is unread, so Corveil keeps the
    /// reasons it has (crow#1928).
    static func session(
        _ row: [String: JSONValue], live: [String: JSONValue], snapshot: [String: JSONValue]?,
        workspace: String, now: Date
    ) -> [String: JSONValue] {
        let activity = activity(row)
        var out: [String: JSONValue] = [
            "session_uid": .string(row["id"]?.stringValue ?? ""),
            "activity": .string(activity),
            "workspace": .string(cap(workspace, maxWorkspaceChars)),
        ]
        if isFinished(row) || !isPRUnread(row, live: live) {
            out["stuck_reasons"] = .array(stuckReasons(row, live: live, now: now).map(JSONValue.string))
        }
        func text(_ key: String, _ field: String, _ limit: Int) {
            if let value = row[field]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                out[key] = .string(cap(value, limit))
            }
        }
        text("name", "name", maxNameChars)
        text("kind", "kind", maxSlugChars)
        text("status", "status", maxSlugChars)
        text("agent_kind", "agent_kind", maxSlugChars)
        text("ticket_url", "ticket_url", 2_000)
        text("repo", "repo", maxRepoChars)
        text("parent_session_uid", "parent_session_id", 128)
        if let pr = prURL(row, live: live) { out["pr_url"] = .string(pr) }
        if let since = workingSince(row, activity: activity) { out["working_since"] = .string(since) }
        if let last = lastActivity(row) { out["last_activity_at"] = .string(last) }
        if let pending = pendingRequest(row, activity: activity, snapshot: snapshot) {
            out["pending_request"] = .object(pending)
        }
        if let doing = row["doing_now"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !doing.isEmpty {
            out["doing_now"] = .string(cap(doing, maxDoingNowChars))
        }
        return out
    }

    // MARK: - Fields

    static func isFinished(_ row: [String: JSONValue]) -> Bool {
        let status = row["status"]?.stringValue
        return status == "completed" || status == "archived"
    }

    /// The session's activity in Corveil's terms:
    ///
    /// - `done`: completed or archived;
    /// - `needs_approval` / `waiting_input`: the agent waits on a person
    ///   (`activity` is `waiting`, or `attention` names what it waits on). An
    ///   SDK session's open request decides which: a question or a form is
    ///   input, anything else an approval. Without one, `permission_prompt`
    ///   is an approval and anything else (a question, an idle prompt, a
    ///   failed run, a usage limit) is input;
    /// - `working`: a turn or background work runs;
    /// - `idle`: anything else, a finished turn included.
    static func activity(_ row: [String: JSONValue]) -> String {
        if isFinished(row) { return "done" }
        let attention = row["attention"]?.stringValue ?? ""
        let hook = row["activity"]?.stringValue
        if hook == "waiting" || !attention.isEmpty {
            if let kind = row["pending_request"]?.objectValue?["kind"]?.stringValue, !kind.isEmpty, !attention.isEmpty {
                return inputKinds.contains(kind) ? "waiting_input" : "needs_approval"
            }
            return attention == "permission_prompt" ? "needs_approval" : "waiting_input"
        }
        return hook == "working" ? "working" : "idle"
    }

    /// `list_stuck_sessions`' reasons for the row, as slugs. A finished
    /// session is never stuck.
    static func stuckReasons(_ row: [String: JSONValue], live: [String: JSONValue], now: Date) -> [String] {
        guard !isFinished(row) else { return [] }
        var seen: Set<String> = []
        return MCPToolCatalog.stuckReasons(row: row, live: live, idleMinutes: idleMinutes, now: now)
            .compactMap { $0["reason"]?.stringValue }
            .filter { seen.insert($0).inserted }
            .prefix(maxStuckReasons)
            .map { $0 }
    }

    /// Whether the session links a PR whose status crowd hasn't read since it
    /// started. The checks, the auto-merge verdict and an approved PR's ask all
    /// come from the board poll that reads the status, so none is known yet.
    static func isPRUnread(_ row: [String: JSONValue], live: [String: JSONValue]) -> Bool {
        prURL(row, live: live) != nil && live["pr"]?.objectValue?["has_pr"]?.boolValue != true
    }

    /// The session's PR: `list-sessions-live`'s PR link, else the row's first
    /// `pr` link.
    static func prURL(_ row: [String: JSONValue], live: [String: JSONValue]) -> String? {
        if let url = live["pr_link"]?.objectValue?["url"]?.stringValue, !url.isEmpty { return url }
        return (row["links"]?.arrayValue ?? []).compactMap(\.objectValue)
            .first { $0["type"]?.stringValue == "pr" }?["url"]?.stringValue
    }

    /// When the current stretch of work began, while the session works: an SDK
    /// session's `working_since`, else (a terminal session) its last prompt,
    /// which is what started the turn.
    static func workingSince(_ row: [String: JSONValue], activity: String) -> String? {
        guard activity == "working" else { return nil }
        return timestamp(row["working_since"]) ?? timestamp(row["last_prompt_at"])
    }

    /// The latest moment the row records the agent or the operator doing
    /// something: the last prompt, the start of work, the end of the last
    /// run, the start of a wait, or the open request.
    static func lastActivity(_ row: [String: JSONValue]) -> String? {
        let candidates: [JSONValue?] = [
            row["last_prompt_at"], row["working_since"], row["latest_run_completed_at"], row["attention_since"],
            row["pending_request"]?.objectValue?["since"],
        ]
        return candidates.compactMap { date($0) }.max().map(format)
    }

    // MARK: - The pending request

    /// What the session waits on, while it waits: `{kind}` always (metadata),
    /// plus the request's `title`, `options` and `grants` (content) when its
    /// SDK snapshot was read. A terminal session's permission prompt names no
    /// tool, so it is sent as a `permission` with nothing else; its idle
    /// prompt asks nothing, so it has none.
    static func pendingRequest(
        _ row: [String: JSONValue], activity: String, snapshot: [String: JSONValue]?
    ) -> [String: JSONValue]? {
        guard activity == "needs_approval" || activity == "waiting_input", isWaitingOnRequest(row) else { return nil }
        let summary = row["pending_request"]?.objectValue
        guard let kind = summary?["kind"]?.stringValue, !kind.isEmpty else {
            // A terminal agent's permission prompt.
            return row["attention"]?.stringValue == "permission_prompt" ? ["kind": .string("permission")] : nil
        }
        var out: [String: JSONValue] = ["kind": .string(cap(kind, maxSlugChars))]
        guard let snapshot, let request = openRequest(snapshot, id: summary?["id"]?.stringValue) else { return out }
        let item = requestItem(snapshot, itemID: request["item_id"]?.stringValue)
        if let title = title(request, item: item) { out["title"] = .string(cap(title, maxTitleChars)) }
        let options = Self.options(request)
        if !options.isEmpty { out["options"] = .array(options) }
        if let grants = grants(request, item: item) { out["grants"] = .object(grants) }
        return out
    }

    /// The open request the status row names, else the first open one.
    static func openRequest(_ snapshot: [String: JSONValue], id: String?) -> [String: JSONValue]? {
        let open = (snapshot["open_requests"]?.arrayValue ?? []).compactMap(\.objectValue)
        return open.first { id != nil && $0["request_id"]?.stringValue == id } ?? open.first
    }

    /// The request's tool call, from the page's items or the calls carried
    /// for open requests.
    static func requestItem(_ snapshot: [String: JSONValue], itemID: String?) -> [String: JSONValue]? {
        guard let itemID else { return nil }
        let projections = (snapshot["items"]?.arrayValue ?? []) + (snapshot["request_items"]?.arrayValue ?? [])
        return projections.compactMap { $0.objectValue?["item"]?.objectValue }
            .first { $0["item_id"]?.stringValue == itemID }
    }

    /// A question's text (the first, when it asks several), or an approval's
    /// reason: Claude's own, else the command's description, else a plan's
    /// first line.
    static func title(_ request: [String: JSONValue], item: [String: JSONValue]?) -> String? {
        if let question = firstQuestion(request) {
            return nonEmpty(question["question"]?.stringValue) ?? nonEmpty(question["header"]?.stringValue)
        }
        let isPlan = toolName(request, item: item).map(AgentRuntimeRequest.planTools.contains) == true
        let input = item?["input"]?.objectValue ?? [:]
        // Grok Build's reason is the whole plan.
        let ownPlan = isPlan ? input["plan"]?.stringValue : nil
        if let reason = nonEmpty(request["reason"]?.stringValue), !isPlan || ownPlan != nil { return reason }
        if let description = nonEmpty(input["description"]?.stringValue) { return description }
        if isPlan, let plan = ownPlan ?? request["reason"]?.stringValue {
            return plan.split(whereSeparator: \.isNewline).lazy
                .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#").union(.whitespaces)) }
                .first { !$0.isEmpty }
        }
        return nil
    }

    /// A question's options, the recommended one marked. Claude Code marks it
    /// by ending its label with "(Recommended)"; the mark moves to
    /// `recommended` and leaves the label.
    static func options(_ request: [String: JSONValue]) -> [JSONValue] {
        guard let question = firstQuestion(request) else { return [] }
        let suffix = "(recommended)"
        return (question["options"]?.arrayValue ?? []).compactMap(\.objectValue).prefix(maxOptions).compactMap { option in
            guard var label = nonEmpty(option["label"]?.stringValue) else { return nil }
            var recommended = false
            if label.lowercased().hasSuffix(suffix) {
                recommended = true
                label = String(label.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            }
            guard !label.isEmpty else { return nil }
            return .object(["label": .string(cap(label, maxOptionChars)), "recommended": .bool(recommended)])
        }
    }

    /// What approving would allow: the tool and what it acts on (the
    /// command, the file, the pattern, the URL), as the Inbox's approval card
    /// summarizes it. Nil for a question.
    static func grants(_ request: [String: JSONValue], item: [String: JSONValue]?) -> [String: JSONValue]? {
        guard firstQuestion(request) == nil, request["kind"]?.stringValue.map(inputKinds.contains) != true else { return nil }
        let tool = toolName(request, item: item)
        let input = item?["input"]?.objectValue ?? [:]
        let target: String?
        switch tool {
        case "Bash": target = input["command"]?.stringValue
        case "Edit", "MultiEdit", "Write", "Read": target = input["file_path"]?.stringValue
        case "NotebookEdit": target = input["notebook_path"]?.stringValue
        case "Grep", "Glob": target = input["pattern"]?.stringValue
        case "WebFetch": target = input["url"]?.stringValue
        case "WebSearch": target = input["query"]?.stringValue
        default: target = nil
        }
        var out: [String: JSONValue] = [:]
        if let tool = nonEmpty(tool) { out["tool"] = .string(cap(tool, maxGrantToolChars)) }
        if let target = nonEmpty(target) ?? nonEmpty(request["blocked_path"]?.stringValue) {
            out["target"] = .string(cap(target, maxGrantTargetChars))
        }
        return out.isEmpty ? nil : out
    }

    static func firstQuestion(_ request: [String: JSONValue]) -> [String: JSONValue]? {
        request["questions"]?.arrayValue?.first?.objectValue
    }

    static func toolName(_ request: [String: JSONValue], item: [String: JSONValue]?) -> String? {
        nonEmpty(request["tool_name"]?.stringValue) ?? nonEmpty(item?["tool_name"]?.stringValue)
    }

    // MARK: - Pages and reviews

    /// Each decision page a sent session registered: its title, URL and how
    /// many of its items wait. A page no sent session registered (the primary
    /// Manager's, another workspace's) stays home.
    static func pages(_ rows: [[String: JSONValue]], sentIDs: Set<String>) -> [JSONValue] {
        rows.filter { row in
            guard let session = row["session"]?.stringValue else { return false }
            return sentIDs.contains(session.uppercased())
        }.prefix(maxPages).compactMap { row in
            guard let url = nonEmpty(row["url"]?.stringValue) else { return nil }
            var out: [String: JSONValue] = ["url": .string(url), "waiting": .int(row["waiting"]?.intValue ?? 0)]
            if let title = nonEmpty(row["title"]?.stringValue) { out["title"] = .string(cap(title, maxPageTitleChars)) }
            return .object(out)
        }
    }

    /// The PRs that wait on this user's review (the board's In review and
    /// Not approved yet groups) in a repo one of the destination's workspaces
    /// works on: URL, title, repo, and when the review was requested if the
    /// board knows.
    static func reviews(_ rows: [[String: JSONValue]], scope: Scope) -> [JSONValue] {
        rows.filter { row in
            guard let group = row["group"]?.stringValue.flatMap(ReviewGroup.init(rawValue:)),
                  group.announcesAsNewRequest,
                  let repo = row["repo"]?.stringValue
            else { return false }
            return scope.includes(workspace: scope.reviewWorkspaces[repo])
        }.prefix(maxReviews).compactMap { row in
            guard let url = nonEmpty(row["url"]?.stringValue) else { return nil }
            var out: [String: JSONValue] = ["url": .string(url)]
            if let title = nonEmpty(row["title"]?.stringValue) { out["title"] = .string(cap(title, maxReviewTitleChars)) }
            if let repo = nonEmpty(row["repo"]?.stringValue) { out["repo"] = .string(cap(repo, maxRepoChars)) }
            if let requested = timestamp(row["requested_at"]) { out["requested_at"] = .string(requested) }
            return .object(out)
        }
    }

    // MARK: - Fitting Corveil's caps

    /// A body fitted to Corveil's caps, encoded as it is sent.
    public struct Fitted: Sendable, Equatable {
        public var body: [String: JSONValue]
        public var data: Data
        /// How many sessions the snapshot carries.
        public var sessionCount: Int
        /// The content fields were dropped to fit.
        public var droppedContent: Bool
        /// The pages and reviews sections were dropped to fit.
        public var droppedSections: Bool
        /// Sessions left out: over the session cap, or still too large once
        /// everything else was dropped. Corveil reads them as ended.
        public var droppedSessions: Int
    }

    /// Fit `body` to Corveil's caps:
    ///
    /// 1. over `maxSessions`, the sessions that need a person least are left
    ///    out (`done`, then `idle`, then `working`; the latest first within one);
    /// 2. over `maxBytes`, every session's content fields go;
    /// 3. then the `pages` and `reviews` sections;
    /// 4. then sessions, least needed first, until it fits.
    public static func fit(
        _ body: [String: JSONValue], maxBytes: Int = FleetPush.maxBodyBytes, maxSessions: Int = FleetPush.maxSessions
    ) -> Fitted {
        var body = body
        var sessions = (body["sessions"]?.arrayValue ?? [])
        let total = sessions.count
        // The order to drop in: lowest need first, and the later of two
        // equals first, so the list's own order is kept for what stays.
        func dropOrder(_ list: [JSONValue]) -> [Int] {
            list.indices.sorted { a, b in
                let ra = rank(list[a]), rb = rank(list[b])
                return ra != rb ? ra > rb : a > b
            }
        }
        if sessions.count > maxSessions {
            let drop = Set(dropOrder(sessions).prefix(sessions.count - maxSessions))
            sessions = sessions.indices.filter { !drop.contains($0) }.map { sessions[$0] }
        }
        body["sessions"] = .array(sessions)
        var fitted = Fitted(
            body: body, data: encode(body), sessionCount: sessions.count, droppedContent: false,
            droppedSections: false, droppedSessions: total - sessions.count)
        guard fitted.data.count > maxBytes else { return fitted }

        sessions = sessions.map(withoutContent)
        body["sessions"] = .array(sessions)
        fitted.droppedContent = true
        fitted.body = body
        fitted.data = encode(body)
        guard fitted.data.count > maxBytes else { return fitted }

        if body["pages"] != nil || body["reviews"] != nil {
            body["pages"] = nil
            body["reviews"] = nil
            fitted.droppedSections = true
            fitted.body = body
            fitted.data = encode(body)
        }
        while fitted.data.count > maxBytes, !sessions.isEmpty {
            // Drop about as many as the overflow is worth, at least one.
            let average = max(1, fitted.data.count / max(1, sessions.count))
            let count = min(sessions.count, max(1, (fitted.data.count - maxBytes) / average + 1))
            let drop = Set(dropOrder(sessions).prefix(count))
            sessions = sessions.indices.filter { !drop.contains($0) }.map { sessions[$0] }
            body["sessions"] = .array(sessions)
            fitted.body = body
            fitted.data = encode(body)
        }
        fitted.sessionCount = sessions.count
        fitted.droppedSessions = total - sessions.count
        return fitted
    }

    /// How much a session needs a person: lower is more.
    static func rank(_ session: JSONValue) -> Int {
        let activity = session.objectValue?["activity"]?.stringValue ?? "idle"
        return activities.firstIndex(of: activity) ?? activities.count
    }

    /// A session without its content fields: `doing_now`, and the pending
    /// request's title, options and grants. The request's kind stays.
    static func withoutContent(_ session: JSONValue) -> JSONValue {
        guard var object = session.objectValue else { return session }
        object["doing_now"] = nil
        if let kind = object["pending_request"]?.objectValue?["kind"] {
            object["pending_request"] = .object(["kind": kind])
        }
        return .object(object)
    }

    /// The body as it goes on the wire: keys sorted, so two passes with the
    /// same state send the same bytes, and a change shows as a difference.
    public static func encode(_ body: [String: JSONValue]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(JSONValue.object(body))) ?? Data("{\"sessions\":[]}".utf8)
    }

    // MARK: - Helpers

    static func cap(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) : text
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// An ISO-8601 time, with or without fractional seconds.
    static func date(_ value: JSONValue?) -> Date? {
        guard let text = value?.stringValue, !text.isEmpty else { return nil }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    /// An RFC 3339 time in UTC, whole seconds.
    static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func timestamp(_ value: JSONValue?) -> String? {
        date(value).map(format)
    }
}
