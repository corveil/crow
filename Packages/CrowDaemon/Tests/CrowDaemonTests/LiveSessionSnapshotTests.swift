import Foundation
import Testing
import CrowClaude
import CrowCore
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// CROW-1180: `list-sessions-live` copies on MainActor and encodes off it.
/// Wire shape stays the existing suites' job; these pin the split itself —
/// encode is callable without MainActor isolation, and the snapshot copy
/// still ignores a Manager's snapshot (a Manager shows its current-week
/// rollup instead, CROW-1439).
@Suite("list-sessions-live snapshot encode off MainActor (CROW-1180)")
struct LiveSessionSnapshotTests {

    private func num(_ v: JSONValue?) -> Double? {
        v?.doubleValue ?? v?.intValue.map(Double.init)
    }

    /// Compile-and-run proof that encode is not MainActor-isolated: this test
    /// is deliberately *not* `@MainActor`. If `encodeLiveSessions` hops back
    /// onto the actor, this would not be the 4s-poll fix.
    @Test func encodeRunsOffMainActorAndPreservesWireShape() {
        let id = UUID()
        let payload = encodeLiveSessions([
            LiveSessionSnapshot(
                id: id,
                remoteControlActive: true,
                remoteControlAvailable: true,
                canDispatch: true,
                canDirectMerge: true,
                prStatus: PRStatus(
                    checksPass: .passing, reviewStatus: .reviewRequired,
                    mergeable: .mergeable, isOpen: true),
                prLink: .init(label: "PR #7", url: "https://github.com/acme/api/pull/7"),
                autoMerge: AutoMergeState(
                    phase: .blocked, reason: "repo-disallows-auto-merge",
                    message: "Allow auto-merge is off.", permanent: true),
                autoRebase: AutoRebaseState(
                    phase: .stalled, reason: "dirty-worktree",
                    message: "The worktree has uncommitted changes.", permanent: false),
                analytics: SessionAnalyticsDTO(
                    live: SessionAnalytics(totalCost: 1.25, inputTokens: 10, outputTokens: 20),
                    wallClockDuration: 60)
            )
        ])
        let entry = payload["sessions"]?.objectValue?[id.uuidString]?.objectValue
        #expect(entry?["remote_control_active"]?.boolValue == true)
        #expect(entry?["remote_control_available"]?.boolValue == true)
        #expect(entry?["can_dispatch"]?.boolValue == true)
        #expect(entry?["pr"]?.objectValue?["has_pr"]?.boolValue == true)
        #expect(entry?["pr"]?.objectValue?["review"]?.stringValue == "reviewRequired")
        #expect(entry?["pr_link"]?.objectValue?["url"]?.stringValue == "https://github.com/acme/api/pull/7")
        #expect(entry?["auto_merge_state"]?.objectValue?["phase"]?.stringValue == "blocked")
        #expect(entry?["auto_rebase_state"]?.objectValue?["reason"]?.stringValue == "dirty-worktree")
        #expect(entry?["pr"]?.objectValue?["auto_merge_state"] == nil)
        #expect(entry?["pr"]?.objectValue?["auto_rebase_state"] == nil)
        let analytics = entry?["analytics"]?.objectValue
        #expect(analytics?["source"]?.stringValue == "live")
        #expect(num(analytics?["totalCost"]) == 1.25)
        #expect(num(analytics?["totalTokens"]) == 30)
    }

    @Test func encodeOmitsOptionalKeysWhenNothingToReport() {
        let id = UUID()
        let payload = encodeLiveSessions([
            LiveSessionSnapshot(
                id: id,
                remoteControlActive: false,
                remoteControlAvailable: false,
                canDispatch: false,
                canDirectMerge: false,
                prStatus: nil,
                prLink: nil,
                autoMerge: nil,
                autoRebase: nil,
                analytics: nil)
        ])
        let entry = payload["sessions"]?.objectValue?[id.uuidString]?.objectValue
        #expect(entry?["pr"]?.objectValue?["has_pr"]?.boolValue == false)
        #expect(entry?["pr_link"] == nil)
        #expect(entry?["auto_merge_state"] == nil)
        #expect(entry?["auto_rebase_state"] == nil)
        #expect(entry?["analytics"] == nil)
    }

    @Test @MainActor func snapshotCopiesLiveFieldsAndIgnoresManagerSnapshot() {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let work = Session(name: "__TEST__LiveSnapshotWork", kind: .work, agentKind: .claudeCode)
        let manager = Session(name: "__TEST__LiveSnapshotManager", kind: .manager, agentKind: .claudeCode)
        let appState = AppState()
        appState.sessions = [work, manager]
        appState.prStatus[work.id] = PRStatus(checksPass: .failing, isOpen: true)
        appState.links[work.id] = [SessionLink(
            sessionID: work.id, label: "PR #9",
            url: "https://github.com/acme/api/pull/9", linkType: .pr)]
        appState.autoMergeState[work.id] = AutoMergeState(
            phase: .enabled, reason: "queued", message: "Waiting on GitHub.", permanent: false)
        appState.autoRebaseState[work.id] = AutoRebaseState(
            phase: .blocked, reason: "out-of-sync-diverged",
            message: "Reconcile by hand.", permanent: true)
        let term = SessionTerminal(sessionID: work.id, name: "agent", cwd: "/tmp", isManaged: true)
        appState.terminals[work.id] = [term]
        appState.remoteControlActiveTerminals.insert(term.id)
        appState.hookState(for: work.id).analytics = SessionAnalytics(totalCost: 9.75)
        appState.analyticsSnapshots[manager.id.uuidString] = SessionAnalyticsSnapshot(
            sessionID: manager.id, endedAt: Date(), status: .completed,
            analytics: SessionAnalytics(totalCost: 2.5))

        let snaps = snapshotLiveSessions(from: appState)
        #expect(snaps.map(\.id) == [work.id, manager.id])

        let workSnap = snaps[0]
        #expect(workSnap.remoteControlActive)
        #expect(workSnap.remoteControlAvailable)
        #expect(workSnap.canDispatch)
        #expect(workSnap.canDirectMerge)   // GitHub default: Merge PR merges directly (CROW-1598)
        #expect(workSnap.prStatus?.checksPass == .failing)
        #expect(workSnap.prLink?.url == "https://github.com/acme/api/pull/9")
        #expect(workSnap.autoMerge?.phase == .enabled)
        #expect(workSnap.autoRebase?.reason == "out-of-sync-diverged")
        #expect(workSnap.analytics?.source == "live")
        #expect(workSnap.analytics?.totalCost == 9.75)

        let managerSnap = snaps[1]
        #expect(managerSnap.analytics == nil)
        #expect(managerSnap.prStatus == nil)
    }

    /// crow#2089: a Manager's PR shows like a work session's, with the buttons
    /// that send its agent a prompt while it has a pane, and Merge PR.
    @Test @MainActor func aManagersPRRidesOnItsRow() throws {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let manager = Session(name: "__TEST__PRManager", kind: .manager, agentKind: .claudeCode)
        let paneless = Session(name: "__TEST__PanelessManager", kind: .manager, agentKind: .claudeCode)
        let appState = AppState()
        appState.sessions = [manager, paneless]
        for session in appState.sessions {
            appState.links[session.id] = [SessionLink(
                sessionID: session.id, label: "PR #9", url: "https://github.com/acme/api/pull/9", linkType: .pr)]
            appState.prStatus[session.id] = PRStatus(checksPass: .passing, isOpen: true)
        }
        // As crowd makes one: not a managed terminal (ADR 0013).
        appState.terminals[manager.id] = [
            SessionTerminal(sessionID: manager.id, name: "Manager 2", cwd: "/tmp", command: "claude")]
        appState.autoMergeState[manager.id] = AutoMergeState(
            phase: .blocked, reason: "no-crow-session-trailer", message: "No trailer.", permanent: true)
        let snaps = snapshotLiveSessions(from: appState)
        let snap = try #require(snaps.first)
        #expect(snap.prLink?.url == "https://github.com/acme/api/pull/9")
        #expect(snap.prStatus?.checksPass == .passing)
        #expect(snap.autoMerge?.reason == "no-crow-session-trailer")
        #expect(snap.canDispatch && snap.canDirectMerge)
        #expect(!snaps[1].canDispatch && snaps[1].canDirectMerge)
    }

    /// crow#1911: the PR's rounds ride on its work and review rows, and a
    /// count that isn't recorded has no key.
    @Test @MainActor func prRoundsRideOnWorkAndReviewSessions() {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let counted = "https://github.com/acme/api/pull/9"
        let old = "https://github.com/acme/api/pull/3"
        let work = Session(name: "__TEST__RoundsWork", kind: .work)
        let review = Session(name: "__TEST__RoundsReview", kind: .review)
        let manager = Session(name: "__TEST__RoundsManager", kind: .manager)
        let before = Session(name: "__TEST__RoundsOld", kind: .work)
        let none = Session(name: "__TEST__RoundsNone", kind: .work)
        let appState = AppState()
        appState.sessions = [work, review, manager, before, none]
        for (session, url) in [(work, counted), (review, counted), (manager, counted), (before, old),
                               (none, "https://github.com/acme/api/pull/4")] {
            appState.links[session.id] = [
                SessionLink(sessionID: session.id, label: "PR", url: url, linkType: .pr)]
        }
        var stored = StoreData()
        stored.reviewRounds = [old: ReviewRoundLedger(started: 4)]
        stored.prRoundHistory = [counted: PRRoundHistory(
            reviewRounds: 3, fixVerdicts: ["self-review@a", "self-review@b"], workTurns: ["x": 5, "y": 2])]

        let payload = encodeLiveSessions(snapshotLiveSessions(from: appState, stored: stored))
        func rounds(_ session: Session) -> JSONValue? {
            payload["sessions"]?.objectValue?[session.id.uuidString]?.objectValue?["pr_rounds"]
        }
        let expected: JSONValue = .object(["review_rounds": .int(3), "fix_rounds": .int(2), "work_turns": .int(7)])
        #expect(rounds(work) == expected)
        #expect(rounds(review) == expected)
        #expect(rounds(manager) == nil)
        #expect(rounds(before) == .object(["review_rounds": .int(4)]))
        #expect(rounds(none) == nil)
    }
}
