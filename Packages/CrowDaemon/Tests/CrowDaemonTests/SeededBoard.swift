import CrowCore
import Foundation

/// A repeatable random generator (SplitMix64), so a failing seed can be rerun.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &self) < percent }

    mutating func maybe<T>(_ percent: Int, _ value: (inout SeededRandom) -> T) -> T? {
        chance(percent) ? value(&self) : nil
    }

    mutating func pick<T>(_ values: [T]) -> T { values[Int.random(in: 0..<values.count, using: &self)] }

    mutating func uuid() -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { bytes[i] = UInt8.random(in: 0...255, using: &self) }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    /// Days in the past, so nothing in a reply depends on the time of the run.
    /// Whole seconds, milliseconds or finer.
    mutating func date() -> Date {
        let second = Double(1_700_000_000 + Int.random(in: 0..<20_000_000, using: &self))
        switch Int.random(in: 0..<4, using: &self) {
        case 0: return Date(timeIntervalSince1970: second)
        case 1: return Date(timeIntervalSince1970: second + 0.9996)
        default: return Date(timeIntervalSince1970: second + Double.random(in: 0..<1, using: &self))
        }
    }

    /// A runtime timestamp: fractional, whole, or one the parser can't read.
    mutating func timestamp() -> String {
        pick([
            "2025-11-0\(Int.random(in: 1...9, using: &self))T10:20:30.\(Int.random(in: 100...999, using: &self))Z",
            "2025-11-0\(Int.random(in: 1...9, using: &self))T10:20:30Z", "2025-11-04T10:20:30+02:00",
            "2025-11-04T10:20:30.123456Z", "not a date", "",
        ])
    }
}

/// Random but repeatable board state for the `list-sessions` / `list-tickets`
/// joins: duplicate issue URLs, several sessions on one ticket, Jira keys that
/// compete with exact URLs, tickets known only from a link, reviews, archived
/// and child sessions, and dates of every shape.
@MainActor
enum SeededBoard {
    /// A small pool, so URLs collide. The Jira forms name the same few keys in
    /// ways that match by key but not by URL, and some name no valid key.
    static let urls: [String] = [
        "https://github.com/acme/api/issues/1", "https://github.com/acme/api/issues/2",
        "https://github.com/acme/api/issues/3", "https://github.com/acme/API/issues/3",
        "https://github.com/acme/api/issues/4", "https://github.com/acme/api/pull/5",
        "https://gitlab.com/acme/web/-/issues/6",
        "https://acme.atlassian.net/browse/PROJ-1", "https://acme.atlassian.net/browse/PROJ-1?focusedId=9",
        "https://acme.atlassian.net/browse/PROJ-01", "https://other.atlassian.net/browse/PROJ-1#top", "PROJ-1",
        "https://acme.atlassian.net/browse/PROJ-2", "PROJ-2", "https://acme.atlassian.net/browse/proj-2",
        "https://acme.atlassian.net/browse/OPS-7/", "OPS-7", "",
    ]

    static func fill(_ appState: AppState, seed: UInt64) {
        var rng = SeededRandom(seed)
        appState.assignedIssues = (0..<Int.random(in: 0...24, using: &rng)).map { issue($0, &rng) }
        appState.reviewRequests = (0..<5).map { index in
            ReviewRequest(
                id: "review-\(index)", prNumber: index, title: "PR \(index)",
                url: "https://github.com/acme/api/pull/\(index % 4)", repo: "acme/api", author: "jane",
                headBranch: "h", baseBranch: "main", requestedAt: rng.date(), labels: labels(&rng))
        }
        if rng.chance(30) { appState.excludeTicketRepos = ["acme/web"] }
        appState.runtimeStatusPublishing = rng.chance(50)

        var sessions: [Session] = []
        if rng.chance(70) {
            sessions.append(Session(
                id: AppState.managerSessionID, name: "Manager", kind: .manager, createdAt: rng.date()))
        }
        for index in 0..<Int.random(in: 0...30, using: &rng) {
            sessions.append(session(index, others: sessions, &rng))
        }
        appState.sessions = sessions
        for session in sessions { attach(to: session, appState, &rng) }
    }

    static func labels(_ rng: inout SeededRandom) -> [LabelInfo] {
        (0..<Int.random(in: 0...2, using: &rng)).map {
            LabelInfo(name: "label-\($0)-\(rng.pick(["a", "b", "c"]))", color: rng.maybe(70) { _ in "ff0000" })
        }
    }

    private static func issue(_ index: Int, _ rng: inout SeededRandom) -> AssignedIssue {
        let url = rng.pick(urls)
        // Mostly the provider the URL suggests, sometimes not: a Jira URL on a
        // non-Jira issue must not match by key.
        let provider: Provider = rng.chance(15)
            ? rng.pick([.github, .gitlab, .jira]) : (url.contains("github") ? .github : .jira)
        return AssignedIssue(
            id: "issue-\(index)", number: index, title: "Issue \(index)", state: rng.pick(["open", "closed"]),
            url: url, repo: rng.pick(["acme/api", "acme/web"]), labels: labels(&rng), provider: provider,
            prNumber: rng.maybe(30) { _ in index }, updatedAt: rng.maybe(80) { $0.date() },
            parentKey: rng.maybe(40) { $0.pick(["acme/api#1", "PROJ-9"]) }, parentSummary: rng.maybe(40) { _ in "Epic" },
            projectStatus: rng.pick(TicketStatus.allCases), body: rng.maybe(60) { _ in "Body \"\(index)\"\n" },
            createdAt: rng.maybe(80) { $0.date() }, commentsCount: rng.maybe(50) { _ in index })
    }

    private static func session(_ index: Int, others: [Session], _ rng: inout SeededRandom) -> Session {
        let ticket = rng.maybe(70) { rng -> String in
            let url = rng.pick(urls)
            return rng.chance(15) ? "  \(url)\n" : url
        }
        return Session(
            id: rng.uuid(), name: "session-\(index)",
            status: rng.pick([.active, .active, .paused, .inReview, .completed, .archived]),
            kind: rng.pick([.work, .work, .work, .review, .job, .manager]),
            agentKind: rng.pick([.claudeCode, .codex]), agentRuntime: rng.pick([.terminal, .sdk]),
            agentQueue: rng.maybe(30) { rng in
                AgentMessageQueueState(entries: [
                    AgentQueuedMessage(id: rng.uuid(), text: "next", queuedAt: rng.date()),
                    AgentQueuedMessage(id: rng.uuid(), text: "then", queuedAt: rng.date()),
                ])
            },
            lastVisitedAt: rng.maybe(50) { $0.date() }, ticketURL: ticket,
            provider: rng.maybe(50) { $0.pick([.github, .jira]) }, createdAt: rng.date(), updatedAt: rng.date(),
            harnessConversationHistory: (0..<Int.random(in: 0...3, using: &rng)).map { _ in
                HarnessConversationRef(
                    agentKind: .claudeCode, id: rng.uuid().uuidString, startedAt: rng.maybe(70) { $0.date() },
                    lastActiveAt: rng.maybe(70) { $0.date() })
            },
            launchedGateway: rng.maybe(30) {
                LaunchedGateway(baseURL: "https://gw.example.com", via: .launchLine, agentKind: .claudeCode, at: $0.date())
            },
            agentParkedAt: rng.maybe(20) { $0.date() }, settledAt: rng.maybe(20) { $0.date() },
            unsettledAt: rng.maybe(20) { $0.date() }, snoozedUntil: rng.maybe(20) { $0.date() },
            snoozedAt: rng.maybe(20) { $0.date() }, lastSnoozeWakeAt: rng.maybe(20) { $0.date() },
            parentSessionID: others.isEmpty ? nil : rng.maybe(30) { $0.pick(others).id })
    }

    private static func attach(to session: Session, _ appState: AppState, _ rng: inout SeededRandom) {
        var links: [SessionLink] = []
        if rng.chance(50) {
            links.append(SessionLink(
                id: rng.uuid(), sessionID: session.id, label: "Issue", url: rng.pick(urls), linkType: .ticket,
                role: rng.chance(25) ? .secondary : nil))
        }
        if rng.chance(50) {
            links.append(SessionLink(
                id: rng.uuid(), sessionID: session.id, label: "PR",
                url: "https://github.com/acme/api/pull/\(Int.random(in: 0...6, using: &rng))", linkType: .pr))
        }
        if rng.chance(30) {
            links.append(SessionLink(
                id: rng.uuid(), sessionID: session.id, label: "Issue 2", url: rng.pick(urls), linkType: .ticket))
        }
        if !links.isEmpty { appState.links[session.id] = links }
        if rng.chance(60) {
            appState.worktrees[session.id] = [SessionWorktree(
                id: rng.uuid(), sessionID: session.id, repoName: "api", repoPath: "/tmp/api",
                worktreePath: "/tmp/api-x", branch: "feature/x", createdAt: rng.date())]
        }
        if rng.chance(25) {
            appState.prOffers[session.id] = [SessionPROffer(
                sessionID: session.id, url: "https://github.com/acme/api/pull/9", number: 9, repo: "acme/api",
                branch: "b", reasons: [.worktree], since: rng.date())]
        }
        if rng.chance(25) {
            appState.reviewPromptStops[session.id] = ReviewPromptStop(message: "stopped", since: rng.date())
        }
        guard rng.chance(80) else { return }
        let hook = appState.hookState(for: session.id)
        hook.activityState = rng.pick([.idle, .working, .waiting, .done])
        hook.lastPromptAt = rng.maybe(70) { $0.date() }
        hook.lastTopLevelStopAt = rng.maybe(70) { $0.date() }
        hook.pendingNotification = rng.maybe(30) {
            HookNotification(message: "m", notificationType: "permission_prompt", timestamp: $0.date())
        }
        hook.usageLimit = rng.maybe(20) { rng in
            AgentUsageLimit(detectedAt: rng.date(), resetsAt: rng.maybe(50) { $0.date() }, source: .transcript)
        }
        guard session.agentRuntime == .sdk, rng.chance(70) else { return }
        hook.runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: .working, attentionSince: rng.maybe(30) { $0.date() }, agentState: .working,
            pendingRequest: rng.maybe(30) {
                AgentRuntimeRequest(
                    requestID: "r", turnID: "t", kind: .command, status: .pending,
                    responseCapability: .live(supportsFeedback: nil), createdAt: $0.timestamp())
            },
            workingSince: rng.maybe(60) { $0.timestamp() }, latestRunCompletedAt: rng.maybe(60) { $0.timestamp() })
    }
}
