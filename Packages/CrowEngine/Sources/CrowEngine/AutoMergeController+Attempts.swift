import Foundation
import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider

// MARK: - Auto-merge attempt paths (CROW-1286)
//
// The two irreversible side-effect paths — the squash merge and
// `update-branch` — plus the shared `codeBackend` /
// authorship helpers and the `recordAutoMergeSuccess` writer. Split out of
// `AutoMergeController` so the poll/targeted decision reviews apart from the
// code that actually merges. Crow never arms GitHub's own auto-merge
// (crow#1977): that hands the merge gate to GitHub, and merges whatever head
// the PR has by then.
extension AutoMergeController {
    /// Resolve the `CodeBackend` for a session's PR/merge actions, following the
    /// `codeProvider ?? provider ?? .github` convention (ADR 0005) so a
    /// Jira/Corveil-tasked GitHub-code session routes to GitHub rather than its
    /// task provider (CROW-532). `nil` only for a task-only resolution with no
    /// code surface — callers must bow out. A Manager's follows its PR link
    /// (``AutoRespondCoordinator/managerCodeProvider(for:links:)``).
    func codeBackend(for session: Session) -> CodeBackend? {
        owner.mergeIO.codeBackend(
            AutoRespondCoordinator.managerCodeProvider(for: session, links: appState.links(for: session.id))
                ?? session.codeProvider ?? session.provider ?? .github)
    }

    /// Merge the PR (squash, delete branch), once `evaluateAutoMerge` has
    /// passed it through the merge gate. Re-verifies Crow authorship, so a PR
    /// nobody's Crow session wrote is never merged by Crow.
    ///
    /// Merges only `pr.headRefOid`, the head the gate checked
    /// (`--match-head-commit`, as Merge PR merges): a push after the check
    /// makes GitHub refuse, and the next poll checks the gate on the new head.
    ///
    /// A merge refused because the head or the base moved, or the PR isn't
    /// mergeable right now, merged nothing, so the next poll runs the gate
    /// again (``mergeRefusal(_:)``), and so does one that failed for a reason
    /// that passes by itself, such as an outage (``isPassingFailure(_:)``,
    /// crow#1983). Any other failure may never go away. It gets
    /// ``maxMergeFailures`` tries on one head, a poll apart, then latches
    /// until a retry or a restart. A second try can't merge on stale state:
    /// the gate runs again first, and the merge is pinned to the head it saw.
    func attemptDirectMerge(session: Session, pr: ViewerPR) async {
        guard let backend = codeBackend(for: session) else {
            autoMergeInFlight.remove(pr.url)
            return
        }
        let authored: Bool
        do {
            authored = try await prHasCrowAuthoredCommit(pr: pr, backend: backend)
        } catch {
            mergeAttemptFailed(session: session, pr: pr, error: error)
            return
        }
        guard authored else {
            // Leaves `autoMergeInFlight` set (one log line, not one per poll);
            // record why so the summary doesn't just say "in-flight" forever.
            autoMergePermanentSkips[pr.url] = AutoMergeSkipReason.noCrowSessionTrailer.rawValue
            CrowLog.automation(
                "auto-merge: #\(pr.number) not merged — no Crow-Session trailer matching a known session")
            publishAutoMergeVerdict(.noCrowSessionTrailer, session: session, pr: pr)
            return
        }
        guard backend.capabilities.contains(.directMerge) else {
            autoMergePermanentSkips[pr.url] = AutoMergeSkipReason.backendLacksAutoMerge.rawValue
            CrowLog.automation("auto-merge: #\(pr.number) skipped — backend lacks the directMerge capability")
            publishAutoMergeVerdict(.backendLacksAutoMerge, session: session, pr: pr)
            return
        }
        // The setting may have changed since the gate passed.
        if let current = appState.sessions.first(where: { $0.id == session.id }),
           owner.knownMergeSetting(for: current) != nil,
           owner.autonomy(for: current)?.mode != .ship {
            autoMergeInFlight.remove(pr.url)
            CrowLog.automation("auto-merge: #\(pr.number) not merged — it is no longer set to Ship")
            return
        }
        guard owner.actingTrain(forPR: pr.url) == nil else {
            autoMergeInFlight.remove(pr.url)
            CrowLog.automation("auto-merge: #\(pr.number) left to the merge train")
            return
        }
        CrowLog.automation(
            "auto-merge: #\(pr.number) is set to Ship and passed the merge gate on \(pr.headRefOid.prefix(7)) "
            + "— merging that head (squash)")
        do {
            try await backend.merge(prURL: pr.url, method: .squash, matchHeadCommit: pr.headRefOid)
            recordAutoMergeSuccess(session: session, prURL: pr.url, number: pr.number, head: pr.headRefOid)
        } catch {
            mergeAttemptFailed(session: session, pr: pr, error: error)
        }
    }

    /// An attempt to merge `pr` failed, in the merge or in the read of its
    /// commits before it: try again on the next poll, or latch. See
    /// ``attemptDirectMerge(session:pr:)``.
    private func mergeAttemptFailed(session: Session, pr: ViewerPR, error: Error) {
        if let refusal = Self.mergeRefusal(error) {
            releaseRefusedPinnedMerge(pr: pr, why: refusal)
            return
        }
        let message = Self.failureText(error)
        if Self.isPassingFailure(message) {
            releaseRefusedPinnedMerge(pr: pr, why: "it failed for a passing reason: \(message.prefix(200))")
            return
        }
        let headKey = "\(pr.url)\n\(pr.headRefOid)"
        let failures = (mergeFailureCounts[headKey] ?? 0) + 1
        guard failures >= Self.maxMergeFailures else {
            mergeFailureCounts[headKey] = failures
            releaseRefusedPinnedMerge(
                pr: pr, why: "try \(failures) of \(Self.maxMergeFailures) failed: "
                    + String(error.localizedDescription.prefix(200)))
            return
        }
        mergeFailureCounts[headKey] = nil
        autoMergePermanentSkips[pr.url] = AutoMergeSkipReason.directMergeFailed.rawValue
        CrowLog.automation(
            "auto-merge: #\(pr.number) merge failed \(failures) times (will NOT retry): "
            + error.localizedDescription)
        publishAutoMergeVerdict(.directMergeFailed, session: session, pr: pr)
    }

    /// A pinned merge that didn't go through and gets another try: clear the
    /// in-flight marker so the next poll runs the gate again.
    private func releaseRefusedPinnedMerge(pr: ViewerPR, why: String) {
        autoMergeInFlight.remove(pr.url)
        autoMergePermanentSkips[pr.url] = nil
        CrowLog.automation(
            "auto-merge: #\(pr.number) not merged at \(pr.headRefOid.prefix(7)): \(why) "
            + "— the next poll checks the gate again")
    }

    /// Persist the one-shot merge guard and publish the success verdict.
    func recordAutoMergeSuccess(session: Session, prURL: String, number: Int, head: String) {
        let now = owner.mergeIO.now()
        if let idx = appState.sessions.firstIndex(where: { $0.id == session.id }) {
            appState.sessions[idx].autoMergeEnabledAt = now
            appState.sessions[idx].updatedAt = now
        }
        // Shared `store`, not a throwaway `JSONStore()`: this writes
        // `data.sessions` from a snapshot, so a stale fresh instance here
        // is the most direct session-clobber vector (#728).
        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == session.id }) {
                data.sessions[idx].autoMergeEnabledAt = now
                data.sessions[idx].updatedAt = now
            }
        }
        CrowLog.automation(
            "auto-merge: MERGED \(prURL) (session \(session.id.uuidString), pinned to \(head.prefix(7)))")
        appState.autoMergeState[session.id] = AutoMergeState(
            phase: .merged, reason: "direct-merge",
            message: "Crow merged this PR: it was set to Ship and the merge gate passed on its head commit.",
            permanent: false)
        clearAutoMergeBlockNotifications(prURL: prURL)
        owner.onAutoMergeEnabled?(session.id, prURL, number)
    }

    /// Bring a `BEHIND` PR up to date by merging the latest base into its
    /// branch (`gh pr update-branch`, i.e. the GitHub "Update branch" button),
    /// then bow out — the merge itself happens on a later poll once GitHub has
    /// recomputed mergeability and checks have re-run. Deliberately does NOT
    /// persist `Session.autoMergeEnabledAt`: an update must not burn the
    /// one-shot merge guard. The same Crow-authorship check as the merge path
    /// applies.
    ///
    /// Every return path clears `autoMergeInFlight` (#944). Two of them used to
    /// sit *above* the `defer`, so a PR with no code backend or no Crow trailer
    /// was latched for the lifetime of the process — and because nothing
    /// recorded a reason, `evaluateAutoMerge`'s in-flight guard reported the
    /// bare `.inFlight` verdict, i.e. the UI claimed Crow was working on the PR
    /// right then. Forever. Suppression is `autoUpdateBranchAttempted`'s job,
    /// not the in-flight marker's: it returns before any dispatch, so clearing
    /// here costs no extra backend calls.
    /// Internal (not private) so `@testable` tests can drive the two early
    /// returns directly and assert they don't latch.
    func attemptUpdateBranch(session: Session, pr: ViewerPR, headKey: String) async {
        defer { autoMergeInFlight.remove(pr.url) }

        guard let backend = codeBackend(for: session) else {
            // Was a bare `return` — invisible in the log as well as latched.
            CrowLog.automation("auto-merge: #\(pr.number) update-branch skipped:no-code-backend")
            return
        }
        let authored: Bool
        do {
            authored = try await prHasCrowAuthoredCommit(pr: pr, backend: backend)
        } catch {
            updateBranchFailed(pr: pr, headKey: headKey, error: error)
            return
        }
        guard authored else {
            // Authorship can't change without a new commit, and a new commit
            // means a new head key — so record the reason rather than letting
            // the per-head guard report the vaguer
            // `update-branch-already-attempted`.
            autoMergePermanentSkips[pr.url] = AutoMergeSkipReason.noCrowSessionTrailer.rawValue
            publishAutoMergeVerdict(.noCrowSessionTrailer, session: session, pr: pr)
            CrowLog.automation(
                "auto-merge: #\(pr.number) update-branch skipped — no Crow-Session trailer matching a known session")
            return
        }
        guard backend.capabilities.contains(.updateBranch) else {
            // Capability sets are static, so this is permanent for the backend.
            autoMergePermanentSkips[pr.url] = AutoMergeSkipReason.backendLacksAutoMerge.rawValue
            publishAutoMergeVerdict(.backendLacksAutoMerge, session: session, pr: pr)
            CrowLog.automation("auto-merge: #\(pr.number) update-branch skipped — backend lacks the updateBranch capability")
            return
        }
        guard owner.actingTrain(forPR: pr.url) == nil else {
            autoUpdateBranchAttempted.remove(headKey)
            CrowLog.automation("auto-merge: #\(pr.number) update-branch left to the merge train")
            return
        }
        do {
            try await backend.updateBranch(prURL: pr.url)
            autoUpdateBranchFailureCounts[headKey] = nil
            CrowLog.automation(
                "auto-merge: #\(pr.number) branch updated from base (session \(session.id.uuidString), was BEHIND)")
        } catch {
            updateBranchFailed(pr: pr, headKey: headKey, error: error)
        }
    }

    /// A *failed* update leaves `headRefOid` unchanged, so the per-head
    /// guard's "retry once the branch moves" is a deadlock: the branch
    /// is precisely what didn't move. Retry a bounded number of times
    /// instead, mirroring `attemptRebase`'s `.failed` branch.
    private func updateBranchFailed(pr: ViewerPR, headKey: String, error: Error) {
        let failures = (autoUpdateBranchFailureCounts[headKey] ?? 0) + 1
        autoUpdateBranchFailureCounts[headKey] = failures
        let willRetry = Self.shouldRetryFailedUpdateBranch(failureCount: failures)
        if willRetry { autoUpdateBranchAttempted.remove(headKey) }
        CrowLog.automation(
            "auto-merge: #\(pr.number) updateBranch failed (attempt \(failures)/"
            + "\(Self.maxAutoUpdateBranchFailureRetries), "
            + "\(willRetry ? "will retry" : "giving up until head changes")): "
            + "\(error.localizedDescription.prefix(200))")
    }

    /// Fetch the PR's commits and return true iff at least one carries a
    /// `Crow-Session: <uuid>` trailer matching a known session. Throws when
    /// they can't be read, which says nothing about who wrote them.
    func prHasCrowAuthoredCommit(pr: ViewerPR, backend: CodeBackend) async throws -> Bool {
        let commits: [CommitInfo]
        do {
            commits = try await backend.fetchCrowAuthoredCommits(
                prURL: pr.url,
                repoSlug: pr.repoNameWithOwner,
                prNumber: pr.number
            )
        } catch {
            CrowLog.info("[Crow] fetchCrowAuthoredCommits failed for \(pr.url): \(error.localizedDescription)")
            throw error
        }
        owner.attribution.recordPRAttribution(pr: pr, commits: commits)
        let knownIDs = Set(appState.sessions.map(\.id))
        return Self.crowAuthored(commitMessages: commits.map(\.message), knownSessionIDs: knownIDs)
    }
}
