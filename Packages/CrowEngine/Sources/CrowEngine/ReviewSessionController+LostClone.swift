import Foundation
import CrowCore
import CrowProvider

// MARK: - A review whose clone is gone (crow#1921)
//
// A review can't finish without its checkout, and its agent just goes idle:
// the session stayed `active` and `crow/review` stayed pending, so it looked
// like a running review. The board poll asks for this check.
extension ReviewSessionController {
    /// What a failed review says on its row and in its notification.
    static let lostCloneReason = "Its checkout was deleted before the review was posted"

    /// The `crow/review` description set in place of `pending`.
    static let lostCloneStatusDescription = "Crow review stopped: its checkout was deleted"

    /// Open review sessions whose clone is gone: nothing at the path, or a
    /// folder with no `.git` (an agent still running there gets its `.claude/`
    /// recreated, crow#1863).
    ///
    /// Skipped: a clone a kickoff is preparing, a session being deleted, and a
    /// path whose dev root is missing too, which is an unmounted volume and
    /// not a deleted clone.
    func reviewsWithLostClone() -> [Session] {
        let fm = FileManager.default
        return appState.reviewSessions.filter { session in
            guard appState.isDeletingSession[session.id] != true,
                  let path = appState.primaryWorktree(for: session.id)?.worktreePath,
                  !owner.cloneClaims.isBeingPrepared(path: path) else { return false }
            let devRoot = ((path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            return fm.fileExists(atPath: devRoot)
                && !fm.fileExists(atPath: (path as NSString).appendingPathComponent(".git"))
        }
    }

    /// Fail every review ``reviewsWithLostClone()`` finds: record why on the
    /// session, complete it so a new round can start, tell the operator, and
    /// replace a pending `crow/review`. Returns the status work, for tests.
    @discardableResult
    func failReviewsWithLostClone(retryDelay: Duration = .seconds(20)) -> [Task<Void, Never>] {
        reviewsWithLostClone().compactMap { session in
            let prURL = appState.links(for: session.id).first { $0.linkType == .pr }?.url
            CrowLog.automation(
                "[ReviewLost] \(prURL ?? session.name) session \(session.id): its clone is gone, marking it failed")
            // Completing it is what frees the PR: `existingReviewSession`
            // ignores completed rounds.
            owner.completeSession(id: session.id)
            owner.setReviewFailure(id: session.id, reason: Self.lostCloneReason)
            owner.onReviewFailed?(session, prURL)
            guard let prURL else { return nil }
            let shas = [session.lastReviewedHeadSha, session.lastReRequestedHeadSha].compactMap { $0 }
            return Task { @MainActor [weak self] in
                await self?.clearPendingSelfReview(prURL: prURL, shas: shas, retryDelay: retryDelay)
            }
        }
    }

    /// Replace the `pending` the lost round left on `crow/review`, trying
    /// three times. Stops once a newer round of the PR is open or starting:
    /// that one's `pending` is real.
    private func clearPendingSelfReview(prURL: String, shas: [String], retryDelay: Duration) async {
        guard let backend = owner.providerManager?.codeBackend(for: .github) else { return }
        for attempt in 1...3 {
            guard appState.existingReviewSession(forPRURL: prURL) == nil else { return }
            do {
                let cleared = try await backend.failPendingSelfReview(
                    prURL: prURL, shas: shas, description: Self.lostCloneStatusDescription)
                if !cleared.isEmpty {
                    CrowLog.automation("[ReviewLost] \(prURL) crow/review set to error on \(cleared.joined(separator: ", "))")
                }
                return
            } catch {
                CrowLog.automation(
                    "[ReviewLost] \(prURL) could not clear crow/review (try \(attempt) of 3): \(error.localizedDescription)")
                if attempt < 3 { try? await Task.sleep(for: retryDelay) }
            }
        }
    }
}

extension SessionService {
    /// Fail the open reviews whose clone was deleted (crow#1921). The board
    /// poll calls it.
    public func failReviewsWithLostClone() { review.failReviewsWithLostClone() }

    /// Record why a review failed, or clear it with nil. Leaves `updatedAt`
    /// alone.
    func setReviewFailure(id: UUID, reason: String?) {
        if let idx = appState.sessions.firstIndex(where: { $0.id == id }) {
            appState.sessions[idx].reviewFailure = reason
        }
        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[idx].reviewFailure = reason
            }
        }
    }
}
