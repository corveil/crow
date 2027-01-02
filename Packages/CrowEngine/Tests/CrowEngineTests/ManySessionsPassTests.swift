import CrowCore
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// The passes that run over every session read one index each, where they used
/// to walk all the sessions, links or attributions once per session. Each must
/// answer as the walk does.
@Suite("Passes over many sessions")
@MainActor
struct ManySessionsPassTests {
    private struct Random {
        private var state: UInt64
        init(seed: Int) { state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func callAsFunction(_ below: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(below))
        }
    }

    private func tracker(_ appState: AppState, store: JSONStore? = nil) -> IssueTracker {
        IssueTracker(appState: appState, providerManager: ProviderManager(), store: store ?? temporaryStore())
    }

    private func temporaryStore() -> JSONStore {
        JSONStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-many-sessions-\(UUID().uuidString)"))
    }

    // MARK: - Sessions on one PR

    @Test func theSharingIndexMatchesTheWalk() {
        let urls = ["https://github.com/acme/api/pull/1", "https://github.com/Acme/API/pull/1",
                    "https://github.com/acme/api/pull/2", "https://github.com/acme/api/pull/11", ""]
        let kinds: [SessionKind] = [.work, .work, .job, .manager, .review]
        var shared = 0
        for seed in 0..<300 {
            var random = Random(seed: seed)
            let appState = AppState()
            for index in 0..<random(12) {
                let session = Session(
                    name: "s\(index)", status: SessionStatus.allCases[random(SessionStatus.allCases.count)],
                    kind: kinds[random(kinds.count)])
                appState.sessions.append(session)
                appState.links[session.id] = (0..<random(4)).map { _ in
                    SessionLink(
                        sessionID: session.id, label: "l", url: urls[random(urls.count)],
                        linkType: [.pr, .pr, .ticket][random(3)])
                }
            }
            let tracker = tracker(appState)
            let walked = appState.sessions.map { tracker.sessionsSharingPR(of: $0) }
            var indexed: [[UUID]] = []
            tracker.withPRSharingIndex { indexed = appState.sessions.map { tracker.sessionsSharingPR(of: $0) } }
            #expect(indexed == walked, "seed \(seed)")
            #expect(tracker.prSharingIndex == nil)
            shared += walked.filter { $0.count > 1 }.count
        }
        #expect(shared > 300, "too few shared PRs to prove anything: \(shared)")
    }

    // MARK: - The review prompt limit

    /// The first session's stop is recorded in the middle of the pass. The
    /// second one, on the same PR, must see it.
    @Test func twoSessionsOnOnePRTellTheOperatorOnce() {
        let url = "https://github.com/acme/api/pull/9"
        let reviewedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let appState = AppState()
        for name in ["one", "two"] {
            let session = Session(name: name)
            appState.sessions.append(session)
            appState.links[session.id] = [SessionLink(sessionID: session.id, label: "PR #9", url: url, linkType: .pr)]
            let terminal = SessionTerminal(sessionID: session.id, name: "Agent", cwd: "/work", isManaged: true)
            appState.terminals[session.id] = [terminal]
            appState.terminalReadiness[terminal.id] = .agentLaunched
            appState.hookState(for: session.id).activityState = .done
        }
        appState.links[appState.sessions[1].id]?[0].changesRequestedPrompts = ChangesRequestedPrompts(
            reviewedAt: reviewedAt, prompts: ChangesRequestedPrompts.limit, lastPromptAt: reviewedAt)
        let tracker = tracker(appState)
        tracker.respondToChangesRequestedProvider = { true }
        var told = 0
        tracker.onReviewPromptsStopped = { _, _, _ in told += 1 }
        let pr = PRRecord(
            number: 9, url: url, state: "OPEN", reviewDecision: "CHANGES_REQUESTED", headRefOid: "aaa",
            repoNameWithOwner: "acme/api", latestReviewStates: ["CHANGES_REQUESTED"], lastChangesRequestedAt: reviewedAt)
        for _ in 0..<3 { tracker.applyPRStatuses(viewerPRs: [pr]) }
        #expect(appState.reviewPromptStops.count == 2)
        #expect(told == 1)
    }

    // MARK: - Attention snapshots of merged PRs

    /// The rule: each id a merged PR names, one session walk and one copy each.
    private func snapshotByWalking(_ appState: AppState, _ attributions: [PRSessionAttribution], now: Date) {
        for attribution in attributions where attribution.state == "MERGED" {
            guard let mergedAt = attribution.mergedAt else { continue }
            for id in attribution.sessionIDs {
                if let held = appState.attentionSnapshots[id.uuidString], held.capturedAt >= mergedAt { continue }
                guard let session = appState.sessions.first(where: { $0.id == id }),
                      let snapshot = SessionAttentionSnapshot(session, at: now) else { continue }
                appState.attentionSnapshots[id.uuidString] = snapshot
            }
        }
    }

    @Test func mergedSnapshotsMatchTheWalk() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var taken = 0
        for seed in 0..<300 {
            var random = Random(seed: seed)
            let appState = AppState(), walked = AppState()
            appState.sessions = (0..<random(8)).map {
                Session(
                    name: "s\($0)", agentRuntime: .sdk,
                    attention: random(3) == 0 ? nil : SessionAttention(messagesStart: random(5)))
            }
            let ids = appState.sessions.map(\.id) + [UUID(), UUID()]
            // Before, at and after the copy an earlier merge left.
            func time() -> Date { now.addingTimeInterval(Double(random(5) - 3)) }
            for session in appState.sessions where random(2) == 0 {
                appState.attentionSnapshots[session.id.uuidString] = SessionAttentionSnapshot(
                    sessionID: session.id, kind: .work, agentRuntime: .sdk, capturedAt: time(),
                    attention: SessionAttention(messagesStart: 99))
            }
            let attributions = (0..<random(10)).map { number in
                PRSessionAttribution(
                    prURL: "u\(number)", repoNameWithOwner: "acme/api", prNumber: number,
                    sessionIDs: (0..<random(4)).map { _ in ids[random(ids.count)] },
                    state: ["MERGED", "MERGED", "OPEN", "CLOSED"][random(4)],
                    mergedAt: random(5) == 0 ? nil : time(), firstSeenAt: now, updatedAt: now)
            }
            walked.sessions = appState.sessions
            walked.attentionSnapshots = appState.attentionSnapshots
            let store = temporaryStore()
            store.mutate { $0.attentionSnapshots = appState.attentionSnapshots }
            let before = appState.attentionSnapshots

            snapshotByWalking(walked, attributions, now: now)
            SessionAttentionRecorder(appState: appState, store: store, now: { now }).snapshotMerged(attributions)
            #expect(appState.attentionSnapshots == walked.attentionSnapshots, "seed \(seed)")
            #expect(store.data.attentionSnapshots == walked.attentionSnapshots, "seed \(seed)")
            if walked.attentionSnapshots != before { taken += 1 }
        }
        #expect(taken > 50, "too few snapshots to prove anything: \(taken)")
    }
}
