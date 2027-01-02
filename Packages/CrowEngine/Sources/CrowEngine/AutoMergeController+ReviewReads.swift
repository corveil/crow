import Foundation
import CrowCore
import CrowProvider

// MARK: - PRs a poll reads without their reviews (crow#1977)
//
// The board poll reads the viewer's 50 most recently updated PRs with their
// reviews. Every other session PR (an older one, one in a SAML-restricted org,
// one another account opened) comes from the stale-PR query, which has none.
// The merge gate needs them: an unattended merge counts only an approval of
// the head. So once they are all that is left to know, crowd reads that one PR
// whole, the way `crow merge-gate` does.

extension AutoMergeController {
    /// How often crowd reads the reviews of an Ask me PR its poll reads
    /// without them.
    nonisolated static let askReviewReadInterval: TimeInterval = 300

    /// Whether `pr` came without its reviews, and nothing else says it can't
    /// merge: open, ready, green, clean, and not known to lack an approval.
    nonisolated static func needsReviewRead(_ pr: ViewerPR) -> Bool {
        !pr.reviewsFetched && ["", "APPROVED"].contains(pr.reviewDecision)
            && MergeGate.stateReasons(MergeGateFacts(pr), requireMergeLabel: false).isEmpty
    }

    /// `pr` with everything the merge gate reads taken from one fresh read of
    /// it, so the approvals and the head they are compared with belong
    /// together. Nil when it can't be read.
    func withReviews(_ pr: ViewerPR, session: Session) async -> ViewerPR? {
        guard let backend = codeBackend(for: session), backend.capabilities.contains(.directMerge) else { return nil }
        do {
            let snapshot = try await backend.fetchMergeSnapshot(prURL: pr.url)
            return snapshot.reviewsFetched ? BoardPoller.withSnapshot(pr, snapshot) : nil
        } catch {
            CrowLog.automation(
                "auto-merge: #\(pr.number) couldn't read its reviews: \(error.localizedDescription.prefix(200))")
            return nil
        }
    }

    /// Read a Ship PR's reviews, then judge it. The PR is held in
    /// `autoMergeInFlight` meanwhile, so no other pass judges it.
    func readReviewsThenEvaluate(session: Session, pr: ViewerPR, prURL: String) {
        autoMergeInFlight.insert(prURL)
        attemptsRunning.insert(prURL)
        owner.mergeIO.spawn { [weak self, weak tracker = owner] in
            guard let self, let tracker else { return }
            defer { withExtendedLifetime(tracker) {} }
            let full = await self.withReviews(pr, session: session)
            self.attemptsRunning.remove(prURL)
            self.autoMergeInFlight.remove(prURL)
            guard let current = self.appState.sessions.first(where: { $0.id == session.id }) else { return }
            guard let full else {
                if tracker.autonomy(for: current)?.mode == .ship {
                    self.publishAutoMergeVerdict(
                        .mergeGateHold, session: current, pr: pr,
                        gateReasons: MergeGateReason.reviewsNotFetched.sentence(MergeGateFacts(pr)))
                }
                return
            }
            self.evaluateTargeted(
                session: current, prURL: prURL,
                fetched: TargetedFetch(byURL: [prURL: full], fetchedCount: 1, complete: true),
                trigger: "reading its reviews")
        }
    }

    /// Read an Ask me PR's reviews when its poll didn't, to know whether it is
    /// approved: GitHub's own decision stays empty in a repo that requires no
    /// review. At most every ``askReviewReadInterval``.
    func readReviewsForAsk(session: Session, pr: ViewerPR, prURL: String) {
        // A provider Crow can't read them from (GitLab) never says: no ask.
        guard codeBackend(for: session)?.capabilities.contains(.directMerge) == true else {
            owner.mergeAsksDecided.insert(prURL)
            return
        }
        let now = owner.mergeIO.now()
        if let last = askReviewsReadAt[prURL], now.timeIntervalSince(last) < Self.askReviewReadInterval { return }
        askReviewsReadAt[prURL] = now
        owner.mergeIO.spawn { [weak self, weak tracker = owner] in
            guard let self, let tracker else { return }
            defer { withExtendedLifetime(tracker) {} }
            guard let full = await self.withReviews(pr, session: session) else { return }
            tracker.applyMergeAsk(sessionID: session.id, byURL: [prURL: full])
        }
    }
}
