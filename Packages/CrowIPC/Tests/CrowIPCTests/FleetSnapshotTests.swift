import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// The live-state push's body (crow#1825): `FleetSnapshot`.
@Suite("Fleet snapshot")
struct FleetSnapshotTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let workID = "11111111-1111-1111-1111-111111111111"
    static let otherID = "22222222-2222-2222-2222-222222222222"
    static let managerID = "33333333-3333-3333-3333-333333333333"
    static let home = "/Users/alice"
    static let worktree = "/Users/alice/Dev/Acme/acme-api-12-fix"

    private func iso(_ minutesAgo: Int) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(minutesAgo) * 60))
    }

    private func isoFractional(_ minutesAgo: Int) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: now.addingTimeInterval(-Double(minutesAgo) * 60))
    }

    private func scope(
        _ workspaces: [String] = ["Acme"], sessions: [String: String]? = nil,
        reviews: [String: String] = [:], secrets: [String] = []
    ) -> FleetSnapshot.Scope {
        FleetSnapshot.Scope(
            workspaces: workspaces,
            sessionWorkspaces: sessions ?? [Self.workID: "Acme", Self.otherID: "Other", Self.managerID: "Acme"],
            reviewWorkspaces: reviews, secrets: secrets, homeDirectory: Self.home)
    }

    private func sessions(_ body: [String: JSONValue]) -> [[String: JSONValue]] {
        (body["sessions"]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    private func session(_ body: [String: JSONValue], _ id: String) -> [String: JSONValue]? {
        sessions(body).first { $0["session_uid"]?.stringValue == id }
    }

    /// An SDK work session at work: every field `list-sessions` and
    /// `list-sessions-live` carry for it.
    private func workingRow() -> [String: JSONValue] {
        [
            "id": .string(Self.workID), "name": .string("acme-api-12-fix"), "kind": .string("work"),
            "status": .string("active"), "agent_kind": .string("claude-code"), "agent_runtime": .string("sdk"),
            "activity": .string("working"), "ticket_url": .string("https://github.com/acme/api/issues/12"),
            "repo": .string("acme-api"), "worktree_path": .string(Self.worktree),
            "parent_session_id": .string(Self.managerID),
            "working_since": .string(isoFractional(4)), "last_prompt_at": .string(isoFractional(5)),
            "latest_run_completed_at": .string(iso(30)),
            "doing_now": .string("Editing Session.swift"),
            "pending_request": .null,
        ]
    }

    // MARK: - Field mapping

    @Test("A working session maps every field from list-sessions and list-sessions-live")
    func mapsFields() throws {
        let live: [String: JSONValue] = [Self.workID: .object([
            "pr_link": .object(["label": .string("PR #40"), "url": .string("https://github.com/acme/api/pull/40")]),
            "pr": .object(["has_pr": .bool(true), "checks": .string("passing")]),
        ])]
        let body = FleetSnapshot.build(
            .init(sessions: [workingRow()], live: live), scope: scope(), now: now)
        let s = try #require(session(body, Self.workID))
        #expect(s["name"] == .string("acme-api-12-fix"))
        #expect(s["kind"] == .string("work"))
        #expect(s["status"] == .string("active"))
        #expect(s["agent_kind"] == .string("claude-code"))
        #expect(s["activity"] == .string("working"))
        #expect(s["stuck_reasons"] == .array([]))
        #expect(s["ticket_url"] == .string("https://github.com/acme/api/issues/12"))
        #expect(s["pr_url"] == .string("https://github.com/acme/api/pull/40"))
        #expect(s["repo"] == .string("acme-api"))
        #expect(s["workspace"] == .string("Acme"))
        #expect(s["parent_session_uid"] == .string(Self.managerID))
        // RFC 3339, whole seconds, whatever the row's precision.
        #expect(s["working_since"] == .string(iso(4)))
        #expect(s["last_activity_at"] == .string(iso(4)))
        #expect(s["doing_now"] == .string("Editing Session.swift"))
        #expect(s["pending_request"] == nil)
        // Nothing local: the worktree path itself is never a field.
        #expect(s["worktree_path"] == nil)
    }

    @Test("The PR falls back to the row's pr link, and absent fields are left out")
    func prFallbackAndAbsentFields() throws {
        let row: [String: JSONValue] = [
            "id": .string(Self.workID), "name": .string("w"), "kind": .string("work"), "status": .string("active"),
            "activity": .string("idle"), "ticket_url": .null,
            "links": .array([
                .object(["type": .string("ticket"), "url": .string("https://x/issues/1")]),
                .object(["type": .string("pr"), "url": .string("https://x/pull/2")]),
            ]),
        ]
        let s = try #require(session(FleetSnapshot.build(.init(sessions: [row]), scope: scope(), now: now), Self.workID))
        #expect(s["pr_url"] == .string("https://x/pull/2"))
        #expect(s["ticket_url"] == nil)
        #expect(s["working_since"] == nil)
        #expect(s["last_activity_at"] == nil)
        #expect(s["activity"] == .string("idle"))
    }

    @Test("A terminal session at work reports its last prompt as when work began")
    func terminalWorkingSince() throws {
        let row: [String: JSONValue] = [
            "id": .string(Self.workID), "kind": .string("work"), "status": .string("active"),
            "agent_runtime": .string("terminal"), "activity": .string("working"), "last_prompt_at": .string(iso(7)),
        ]
        let s = try #require(session(FleetSnapshot.build(.init(sessions: [row]), scope: scope(), now: now), Self.workID))
        #expect(s["working_since"] == .string(iso(7)))
    }

    @Test(arguments: [
        // status, hook activity, attention, pending kind → activity
        ("completed", "working", nil, nil, "done"),
        ("archived", "idle", nil, nil, "done"),
        ("active", "working", nil, nil, "working"),
        ("active", "idle", nil, nil, "idle"),
        ("active", "done", nil, nil, "idle"),
        ("active", "waiting", "permission_prompt", nil, "needs_approval"),
        ("active", "waiting", "idle_prompt", nil, "waiting_input"),
        ("active", "waiting", nil, nil, "waiting_input"),
        ("active", "waiting", "question", "user_input", "waiting_input"),
        ("active", "waiting", "permission_prompt", "mcp_elicitation", "waiting_input"),
        ("active", "waiting", "permission_prompt", "command", "needs_approval"),
        ("inReview", "waiting", "permission_prompt", "file_change", "needs_approval"),
    ] as [(String, String, String?, String?, String)])
    func activity(status: String, hook: String, attention: String?, kind: String?, expected: String) {
        var row: [String: JSONValue] = ["status": .string(status), "activity": .string(hook)]
        if let attention { row["attention"] = .string(attention) }
        if let kind { row["pending_request"] = .object(["kind": .string(kind)]) }
        #expect(FleetSnapshot.activity(row) == expected)
    }

    // MARK: - Stuck reasons

    @Test("Stuck reasons are exactly list_stuck_sessions' for the same rows")
    func stuckReasonsMatchListStuckSessions() async throws {
        // MCP's tool reads the real clock, so this wait is anchored to it, not
        // to the fixture's `now`: 90 minutes, far from the 60-minute line.
        let clock = Date()
        let waitingSince = ISO8601DateFormatter().string(from: clock.addingTimeInterval(-90 * 60))
        let rows: [JSONValue] = [
            .object(["id": .string(Self.workID), "kind": .string("work"), "status": .string("active"),
                     "activity": .string("waiting"), "attention": .string("idle_prompt"),
                     "attention_since": .string(waitingSince)]),
            .object(["id": .string(Self.otherID), "kind": .string("work"), "status": .string("active"),
                     "activity": .string("idle")]),
            .object(["id": .string(Self.managerID), "kind": .string("manager"), "status": .string("active"),
                     "activity": .string("working")]),
        ]
        let live: [String: JSONValue] = [
            Self.workID: .object(["pr": .object(["has_pr": .bool(true), "checks": .string("failing"),
                                                 "failed_checks": .array([.string("CI")])])]),
            Self.otherID: .object([
                "auto_merge_state": .object(["phase": .string("blocked"), "message": .string("needs review")]),
                "auto_rebase_state": .object(["phase": .string("stalled")]),
            ]),
        ]
        let invoke: MCPInvoke = { method, _ in
            switch method {
            case "list-sessions": return ["sessions": .array(rows)]
            case "list-sessions-live": return ["sessions": .object(live)]
            default: return [:]
            }
        }
        let mcp = try await MCPToolCatalog.listStuckSessions.run(["include_managers": .bool(true)], invoke)
        var expected: [String: [String]] = [:]
        for row in mcp.objectValue?["sessions"]?.arrayValue ?? [] {
            let id = row.objectValue?["id"]?.stringValue ?? ""
            expected[id] = (row.objectValue?["reasons"]?.arrayValue ?? []).compactMap { $0.objectValue?["reason"]?.stringValue }
        }
        let source = try await FleetSnapshot.read(invoke)
        let body = FleetSnapshot.build(source, scope: scope(["Acme", "Other"]), now: clock)
        #expect(expected[Self.workID] == ["waiting_on_input", "idle_too_long", "checks_failing"])
        #expect(expected[Self.otherID] == ["auto_merge_stuck", "auto_rebase_stuck"])
        for s in sessions(body) {
            let id = s["session_uid"]?.stringValue ?? ""
            let reasons = (s["stuck_reasons"]?.arrayValue ?? []).compactMap(\.stringValue)
            #expect(reasons == (expected[id] ?? []), "session \(id)")
        }
    }

    @Test("A finished session is never stuck")
    func finishedIsNotStuck() throws {
        let row: [String: JSONValue] = [
            "id": .string(Self.workID), "status": .string("completed"), "activity": .string("waiting"),
            "attention": .string("idle_prompt"),
        ]
        let s = try #require(session(FleetSnapshot.build(.init(sessions: [row]), scope: scope(), now: now), Self.workID))
        #expect(s["stuck_reasons"] == .array([]))
        #expect(s["activity"] == .string("done"))
        #expect(s["pending_request"] == nil)
    }

    // MARK: - Before the first board poll (crow#1928)

    @Test("Stuck reasons are left out while they lack one that is unsettled, and only then")
    func stuckReasonsWaitForTheVerdicts() throws {
        let all: JSONValue = .array(
            ["auto_merge_stuck", "auto_rebase_stuck", "checks_failing", "waiting_on_input"].map(JSONValue.string))
        let merge: JSONValue = .array([.string("auto_merge_stuck")])
        let failing: JSONValue = .object(["has_pr": .bool(true), "checks": .string("failing")])
        let stuck: JSONValue = .object(["phase": .string("blocked")])
        func reasons(_ row: [String: JSONValue], _ live: [String: JSONValue]) throws -> JSONValue? {
            try #require(session(FleetSnapshot.build(
                .init(sessions: [row], live: [Self.workID: .object(live)]), scope: scope(), now: now),
                Self.workID))["stuck_reasons"]
        }
        // Left out even when another reason is known: a list without the
        // unsettled one would close it.
        var waiting = workingRow()
        waiting["activity"] = .string("waiting")
        #expect(try reasons(workingRow(), ["unsettled_reasons": all]) == nil)
        #expect(try reasons(waiting, ["unsettled_reasons": all]) == nil)
        #expect(try reasons(workingRow(), ["pr": failing, "unsettled_reasons": merge]) == nil)
        // The unsettled one is there already: nothing is missing.
        #expect(try reasons(workingRow(), ["auto_merge_state": stuck, "unsettled_reasons": merge]) == merge)
        // All settled: the list is final, empty or not.
        #expect(try reasons(workingRow(), ["pr": failing]) == .array([.string("checks_failing")]))
        #expect(try reasons(workingRow(), [:]) == .array([]))
        // Done: never stuck, whatever is unsettled.
        var done = workingRow()
        done["status"] = .string("completed")
        #expect(try reasons(done, ["unsettled_reasons": all]) == .array([]))
    }

    @Test("Reviews that crowd hasn't read yet are left out, not sent empty", arguments: [false, nil] as [Bool?])
    func unreadReviews(loaded: Bool?) async throws {
        let invoke: MCPInvoke = { method, _ in
            guard method == "list-reviews" else { return [:] }
            var reply: [String: JSONValue] = ["reviews": .array([]), "loading": .bool(false)]
            if let loaded { reply["loaded"] = .bool(loaded) }
            return reply
        }
        let source = try await FleetSnapshot.read(invoke)
        #expect(source.reviews == nil)
        #expect(FleetSnapshot.build(source, scope: scope(), now: now)["reviews"] == nil)
    }

    // MARK: - Scrubbing

    @Test("A gateway key, a destination key and local paths in doing_now come out redacted")
    func scrubsContent() throws {
        let key = "sk-citadel-" + "ABCDEFGH12345678"
        let destinationKey = "corveil-org-key-0123456789abcdef"
        var row = workingRow()
        row["doing_now"] = .string(
            "Running env KEY=\(key) TOKEN=\(destinationKey) in \(Self.worktree)/Sources and /Users/alice/notes/secret.txt")
        let body = FleetSnapshot.build(
            .init(sessions: [row]), scope: scope(secrets: [destinationKey]), now: now)
        let doing = try #require(session(body, Self.workID)?["doing_now"]?.stringValue)
        #expect(!doing.contains(key))
        #expect(!doing.contains(destinationKey))
        #expect(!doing.contains("/Users/alice"))
        #expect(doing.contains(TranscriptRedactor.replacement))
        #expect(doing.contains("<worktree>/Sources"))
        #expect(doing.contains("~/notes/secret.txt"))
        // And nowhere else in the body either.
        let text = String(decoding: FleetSnapshot.encode(body), as: UTF8.self)
        #expect(!text.contains(key))
        #expect(!text.contains(destinationKey))
        #expect(!text.contains("/Users/alice"))
    }

    @Test("A path is replaced only where it ends a component")
    func pathBoundary() {
        #expect(ActivityScrubber.replacingPath("/Users/al", with: "~", in: "/Users/al/x and /Users/alice/y")
            == "~/x and /Users/alice/y")
        #expect(ActivityScrubber.replacingPath("/Users/al/", with: "~", in: "cd /Users/al") == "cd ~")
        // Too short to replace safely.
        #expect(ActivityScrubber.replacingPath("/Users", with: "~", in: "/Users/al") == "/Users/al")
        // MCP's scrubber is unchanged: no home or worktree pass.
        #expect(ActivityScrubber(localPath: nil).clean("/Users/al/x") == "/Users/al/x")
    }

    // MARK: - The pending request

    private func question() -> [String: JSONValue] {
        [
            "open_requests": .array([.object([
                "request_id": .string("req-q"), "kind": .string("user_input"), "item_id": .string("item-q"),
                "questions": .array([.object([
                    "id": .string("q1"), "header": .string("Approach"),
                    "question": .string("Ship the fix behind a flag or directly?"),
                    "options": .array([
                        .object(["label": .string("Behind a flag (Recommended)"), "description": .string("safer")]),
                        .object(["label": .string("Directly"), "description": .null]),
                    ]),
                ])]),
            ])]),
            "items": .array([]), "request_items": .array([]),
        ]
    }

    private func approval() -> [String: JSONValue] {
        [
            "open_requests": .array([
                .object(["request_id": .string("req-old"), "kind": .string("file_read"), "item_id": .string("item-old"),
                         "tool_name": .string("Read")]),
                .object(["request_id": .string("req-cmd"), "kind": .string("command"), "item_id": .string("item-cmd"),
                         "tool_name": .string("Bash")]),
            ]),
            "items": .array([]),
            "request_items": .array([.object(["item": .object([
                "item_id": .string("item-cmd"), "tool_name": .string("Bash"),
                "input": .object(["command": .string("make build"), "description": .string("Build Crow")]),
            ])])]),
        ]
    }

    private func waitingRow(kind: String, id: String, attention: String) -> [String: JSONValue] {
        [
            "id": .string(Self.workID), "kind": .string("work"), "status": .string("active"),
            "agent_runtime": .string("sdk"), "activity": .string("waiting"), "attention": .string(attention),
            "attention_since": .string(iso(3)),
            "pending_request": .object(["id": .string(id), "kind": .string(kind), "since": .string(iso(2))]),
        ]
    }

    @Test("A question carries its text and options, the recommended one marked")
    func questionContent() throws {
        let row = waitingRow(kind: "user_input", id: "req-q", attention: "question")
        let body = FleetSnapshot.build(
            .init(sessions: [row], snapshots: [Self.workID: question()]), scope: scope(), now: now)
        let s = try #require(session(body, Self.workID))
        #expect(s["activity"] == .string("waiting_input"))
        #expect(s["last_activity_at"] == .string(iso(2)))
        let pending = try #require(s["pending_request"]?.objectValue)
        #expect(pending["kind"] == .string("user_input"))
        #expect(pending["title"] == .string("Ship the fix behind a flag or directly?"))
        #expect(pending["options"] == .array([
            .object(["label": .string("Behind a flag"), "recommended": .bool(true)]),
            .object(["label": .string("Directly"), "recommended": .bool(false)]),
        ]))
        #expect(pending["grants"] == nil)
    }

    @Test("An approval carries what approving grants: the tool and its target")
    func approvalContent() throws {
        let row = waitingRow(kind: "command", id: "req-cmd", attention: "permission_prompt")
        let body = FleetSnapshot.build(
            .init(sessions: [row], snapshots: [Self.workID: approval()]), scope: scope(), now: now)
        let pending = try #require(session(body, Self.workID)?["pending_request"]?.objectValue)
        #expect(pending["kind"] == .string("command"))
        #expect(pending["title"] == .string("Build Crow"))
        #expect(pending["grants"] == .object(["tool": .string("Bash"), "target": .string("make build")]))
        #expect(pending["options"] == nil)
    }

    @Test("A plan's title is its first line: Claude's from the call, Grok Build's from the request (crow#2042)")
    func planTitle() {
        let plan = "\n# Rename the flag\n\n1. Read it\n"
        #expect(FleetSnapshot.title(
            ["tool_name": .string("ExitPlanMode")], item: ["input": .object(["plan": .string(plan)])]) == "Rename the flag")
        #expect(FleetSnapshot.title(
            ["tool_name": .string("exit_plan_mode"), "reason": .string(plan)], item: nil) == "Rename the flag")
        #expect(FleetSnapshot.title(["tool_name": .string("exit_plan_mode")], item: nil) == nil, "a plan nobody wrote")
        #expect(FleetSnapshot.title(
            ["tool_name": .string("write"), "reason": .string("Write a.txt\nFile: a.txt")], item: nil) == "Write a.txt\nFile: a.txt",
            "any other request keeps its whole reason")
    }

    @Test("Without its snapshot a waiting session sends its request's kind only")
    func kindOnlyWithoutSnapshot() throws {
        let sdk = waitingRow(kind: "command", id: "req-cmd", attention: "permission_prompt")
        let terminalPermission: [String: JSONValue] = [
            "id": .string(Self.otherID), "status": .string("active"), "activity": .string("waiting"),
            "attention": .string("permission_prompt"),
        ]
        let terminalIdle: [String: JSONValue] = [
            "id": .string(Self.managerID), "status": .string("active"), "activity": .string("waiting"),
            "attention": .string("idle_prompt"),
        ]
        let body = FleetSnapshot.build(
            .init(sessions: [sdk, terminalPermission, terminalIdle]), scope: scope(["Acme", "Other"]), now: now)
        #expect(session(body, Self.workID)?["pending_request"] == .object(["kind": .string("command")]))
        #expect(session(body, Self.otherID)?["pending_request"] == .object(["kind": .string("permission")]))
        #expect(session(body, Self.managerID)?["pending_request"] == nil)
    }

    @Test("An exited agent's stale request is not sent")
    func staleRequest() throws {
        var row = waitingRow(kind: "command", id: "req-cmd", attention: "permission_prompt")
        row["activity"] = .string("idle")
        row["attention"] = nil
        #expect(!FleetSnapshot.readsPendingContent(row))
        let s = try #require(session(FleetSnapshot.build(.init(sessions: [row]), scope: scope(), now: now), Self.workID))
        #expect(s["activity"] == .string("idle"))
        #expect(s["pending_request"] == nil)
    }

    // MARK: - What a destination gets

    @Test("Only the destination's own workspaces' sessions, pages and reviews are sent")
    func scoping() throws {
        var other = workingRow()
        other["id"] = .string(Self.otherID)
        var unplaced = workingRow()
        unplaced["id"] = .string("44444444-4444-4444-4444-444444444444")
        let pages: [[String: JSONValue]] = [
            ["url": .string("https://claude.ai/a"), "title": .string("Triage"), "waiting": .int(3),
             "session": .string(Self.workID.lowercased())],
            ["url": .string("https://claude.ai/b"), "title": .string("Other"), "waiting": .int(1),
             "session": .string(Self.otherID)],
            ["url": .string("https://claude.ai/c"), "title": .string("Primary"), "waiting": .int(1), "session": .null],
        ]
        let reviews: [[String: JSONValue]] = [
            ["url": .string("https://github.com/acme/api/pull/1"), "title": .string("Fix"), "repo": .string("acme/api"),
             "group": .string("in_review"), "requested_at": .string(isoFractional(60))],
            ["url": .string("https://github.com/acme/api/pull/2"), "title": .string("Old"), "repo": .string("acme/api"),
             "group": .string("recently_completed")],
            ["url": .string("https://github.com/acme/api/pull/3"), "title": .string("Theirs"), "repo": .string("acme/api"),
             "group": .string("waiting_on_author")],
            ["url": .string("https://github.com/other/x/pull/4"), "title": .string("Elsewhere"),
             "repo": .string("other/x"), "group": .string("not_approved_yet")],
        ]
        let body = FleetSnapshot.build(
            .init(sessions: [workingRow(), other, unplaced], pages: pages, reviews: reviews),
            scope: scope(["acme"], reviews: ["acme/api": "Acme", "other/x": "Other"]), now: now)
        #expect(sessions(body).map { $0["session_uid"]?.stringValue } == [Self.workID])
        #expect(body["pages"] == .array([
            .object(["url": .string("https://claude.ai/a"), "title": .string("Triage"), "waiting": .int(3)]),
        ]))
        #expect(body["reviews"] == .array([
            .object(["url": .string("https://github.com/acme/api/pull/1"), "title": .string("Fix"),
                     "repo": .string("acme/api"), "requested_at": .string(iso(60))]),
        ]))
    }

    @Test("A section whose read failed is left out, not sent empty")
    func missingSections() {
        let body = FleetSnapshot.build(.init(sessions: []), scope: scope(), now: now)
        #expect(body == ["sessions": .array([])])
    }

    // MARK: - Fitting Corveil's caps

    private func bulky(_ index: Int, activity: String) -> JSONValue {
        .object([
            "session_uid": .string("s\(index)"), "activity": .string(activity),
            "doing_now": .string(String(repeating: "d", count: 900)),
            "pending_request": .object(["kind": .string("user_input"), "title": .string(String(repeating: "t", count: 1_500))]),
        ])
    }

    @Test("Under the caps, the body is sent as built")
    func fitsAsIs() {
        let body: [String: JSONValue] = ["sessions": .array([bulky(0, activity: "working")]), "pages": .array([])]
        let fitted = FleetSnapshot.fit(body)
        #expect(fitted.body == body)
        #expect(!fitted.droppedContent && !fitted.droppedSections && fitted.droppedSessions == 0)
        #expect(fitted.data == FleetSnapshot.encode(body))
    }

    @Test("Over the size cap, the content fields go first and the request's kind stays")
    func dropsContentFirst() throws {
        let list = (0..<40).map { bulky($0, activity: "waiting_input") }
        let body: [String: JSONValue] = ["sessions": .array(list), "pages": .array([]), "reviews": .array([])]
        let fitted = FleetSnapshot.fit(body, maxBytes: 20_000)
        #expect(fitted.droppedContent)
        #expect(!fitted.droppedSections)
        #expect(fitted.droppedSessions == 0)
        #expect(fitted.data.count <= 20_000)
        let first = try #require(fitted.body["sessions"]?.arrayValue?.first?.objectValue)
        #expect(first["doing_now"] == nil)
        #expect(first["pending_request"] == .object(["kind": .string("user_input")]))
    }

    @Test("Still over, the sections go, then the sessions that need a person least")
    func dropsSectionsThenSessions() {
        let list = (0..<40).map { bulky($0, activity: $0 == 39 ? "needs_approval" : "idle") }
        let body: [String: JSONValue] = ["sessions": .array(list), "pages": .array([.string(String(repeating: "p", count: 500))])]
        let fitted = FleetSnapshot.fit(body, maxBytes: 1_000)
        #expect(fitted.droppedContent && fitted.droppedSections)
        #expect(fitted.data.count <= 1_000)
        #expect(fitted.droppedSessions > 0)
        let kept = (fitted.body["sessions"]?.arrayValue ?? []).compactMap { $0.objectValue?["session_uid"]?.stringValue }
        #expect(kept.contains("s39"), "the session waiting on a person stays")
    }

    @Test("Over the session cap, waiting sessions stay and the list keeps its order")
    func sessionCap() {
        let list = (0..<6).map { bulky($0, activity: ["done", "needs_approval", "idle", "working", "waiting_input", "idle"][$0]) }
        let fitted = FleetSnapshot.fit(["sessions": .array(list)], maxSessions: 3)
        let kept = (fitted.body["sessions"]?.arrayValue ?? []).compactMap { $0.objectValue?["session_uid"]?.stringValue }
        #expect(kept == ["s1", "s3", "s4"])
        #expect(fitted.droppedSessions == 3)
        #expect(!fitted.droppedContent)
    }

    // MARK: - Reading

    @Test("Reading asks for a waiting SDK session's request in full, and only for the rows wanted")
    func readsContentForWaitingRows() async throws {
        let calls = CallLog()
        let rows: [JSONValue] = [
            .object(waitingRow(kind: "user_input", id: "req-q", attention: "question")),
            .object(["id": .string(Self.otherID), "agent_runtime": .string("sdk"), "status": .string("active"),
                     "activity": .string("waiting"), "attention": .string("question"),
                     "pending_request": .object(["kind": .string("user_input")])]),
            .object(["id": .string(Self.managerID), "agent_runtime": .string("sdk"), "status": .string("active"),
                     "activity": .string("working"), "pending_request": .null]),
        ]
        let snapshot = question()
        let invoke: MCPInvoke = { method, params in
            await calls.record(method, params["session_id"]?.stringValue)
            switch method {
            case "list-sessions": return ["sessions": .array(rows)]
            case "list-sessions-live": return ["sessions": .object([:])]
            case "get-agent-snapshot": return snapshot
            case "page-list": throw CallLog.Failure()
            case "list-reviews": return ["reviews": .array([]), "loaded": .bool(true)]
            default: return [:]
            }
        }
        let source = try await FleetSnapshot.read(invoke) { $0["id"]?.stringValue != Self.otherID }
        #expect(await calls.snapshots == [Self.workID])
        #expect(source.snapshots.keys.sorted() == [Self.workID])
        #expect(source.pages == nil)
        #expect(source.reviews == [])
    }

    @Test("A pass that can't read the sessions throws rather than send none")
    func readFailureThrows() async {
        let invoke: MCPInvoke = { method, _ in
            if method == "list-sessions" { throw CallLog.Failure() }
            return [:]
        }
        await #expect(throws: CallLog.Failure.self) { _ = try await FleetSnapshot.read(invoke) }
    }
}

private actor CallLog {
    struct Failure: Error {}
    var snapshots: [String] = []
    func record(_ method: String, _ session: String?) {
        if method == "get-agent-snapshot", let session { snapshots.append(session) }
    }
}
