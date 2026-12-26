import Foundation
import CrowCore
import CrowPersistence
import CrowProvider

/// Says on GitHub that one of this Crow's reviews is running (CROW-1310), with
/// the `crow/reviewing` commit status, and cleans up the `crow:reviewing`
/// labels older builds left (crow#1975). ``ReviewingLabel`` says why it is a
/// status.
///
/// The review clone runs untrusted PR code, so it never writes to the PR.
/// Every call here is best-effort: a missing write permission is logged and
/// does not fail the review that triggered it. The toggle
/// (`reviewInProgressLabelEnabled`) defaults off; when it is off this service
/// does nothing.
///
/// `holds` covers the gap between retiring a round and the next round's
/// session existing — a re-review clone can take long enough for a board poll
/// to notice "no live session" and end the signal the handoff just kept.
@MainActor
enum ReviewingLabelService {
    /// PR URLs whose signal must survive a poll because a review round is
    /// being created right now. Canonicalized.
    private static var holds: Set<String> = []

    static func hold(_ prURL: String) {
        holds.insert(ReviewingLabel.canonicalPRURL(prURL))
    }

    static func release(_ prURL: String) {
        holds.remove(ReviewingLabel.canonicalPRURL(prURL))
    }

    private static func isHeld(_ prURL: String) -> Bool {
        holds.contains(ReviewingLabel.canonicalPRURL(prURL))
    }

    /// Live review sessions plus in-flight creates. Completed and archived
    /// rounds are absent on purpose — those are what the poll corrects.
    static func protectedPRURLs(appState: AppState) -> Set<String> {
        var urls = holds
        for session in appState.sessions where session.kind == .review
            && (session.status == .active || session.status == .paused || session.status == .inReview) {
            if let url = appState.links(for: session.id).first(where: { $0.linkType == .pr })?.url {
                urls.insert(ReviewingLabel.canonicalPRURL(url))
            }
        }
        return urls
    }

    static func isEnabled() -> Bool {
        guard let devRoot = ConfigStore.loadDevRoot(),
              let config = ConfigStore.loadConfig(devRoot: devRoot) else { return false }
        return config.reviewInProgressLabelEnabled
    }

    // MARK: - The commit status

    /// This machine, as its statuses name it. The live sessions are per machine
    /// too: `store.json` and `machine.json` share a folder.
    static var thisMachine: String {
        ReviewingLabel.machineTag(machineID: MachineIdentityStore.shared.current().machineID)
    }

    /// Set the status after a review session exists. Never throws.
    static func markStarted(
        prURL: String, machine: String = thisMachine, backend: CodeBackend?, enabled: Bool? = nil
    ) async {
        guard enabled ?? isEnabled(), let backend = supported(backend) else { return }
        do {
            let status = try await backend.reviewingStatus(prURL: prURL)
            await write(prURL: prURL, headSHA: status.headSHA, machine: machine, inProgress: true, backend: backend)
        } catch {
            CrowLog.info("[ReviewingLabel] could not read the head of \(prURL): \(error.localizedDescription)")
        }
    }

    /// End the status when a review of `prURL` leaves the active set, and only
    /// if the head still says that review, on this machine, is the one running.
    /// `headOf` is the PR whose head has the status, when it isn't `prURL`'s
    /// own. Never throws. `enabled` overrides the config read so tests don't
    /// need a dev root; callers that already checked `shouldClear` pass `true`.
    static func markEnded(
        prURL: String, headOf: String? = nil, machine: String = thisMachine,
        backend: CodeBackend?, enabled: Bool? = nil
    ) async {
        guard enabled ?? isEnabled(), let backend = supported(backend) else { return }
        let status: ReviewingStatus
        do {
            status = try await backend.reviewingStatus(prURL: headOf ?? prURL)
        } catch {
            CrowLog.info("[ReviewingLabel] could not read who is reviewing \(prURL): \(error.localizedDescription)")
            return
        }
        guard let running = status.running, running.machine == machine, running.reviewer(of: prURL) != nil else { return }
        // A new round may have started while we were reading the status.
        // Ending it now would clear the signal that round is about to keep.
        guard !isHeld(prURL) else {
            CrowLog.info("[ReviewingLabel] keeping \(ReviewingLabel.statusContext) on \(prURL); a review round is in flight")
            return
        }
        await write(prURL: prURL, headSHA: status.headSHA, machine: machine, inProgress: false, backend: backend)
    }

    /// Put right what the board poll read: a live review whose PR got a new
    /// head, and a status this machine left behind. Costs no request when
    /// nothing is wrong. Never throws.
    static func correct(
        polled: [ReviewingLabel.PolledPR], livePRURLs: Set<String>, machine: String = thisMachine,
        backend: CodeBackend?, enabled: Bool? = nil
    ) async {
        guard enabled ?? isEnabled(), let backend = supported(backend) else { return }
        let wrong = ReviewingLabel.statusCorrections(
            polled: polled, liveReviewPRURLs: livePRURLs, machine: machine)
        for pr in wrong.start where !refusedStarts.contains(startKey(pr.url, pr.headSHA)) {
            await write(prURL: pr.url, headSHA: pr.headSHA, machine: machine, inProgress: true, backend: backend)
        }
        // Re-reads first: the poll is seconds old, and another review may have
        // started since.
        for pr in wrong.end {
            await markEnded(
                prURL: pr.status?.prURL ?? pr.url, headOf: pr.url, machine: machine, backend: backend, enabled: true)
        }
    }

    /// PRs and heads GitHub refused a start on. A reviewer without write
    /// access would otherwise fail the same call on every poll. Any other
    /// failure, such as an outage, is tried again on the next one.
    private static var refusedStarts: Set<String> = []

    private static func startKey(_ prURL: String, _ headSHA: String) -> String {
        ReviewingLabel.canonicalPRURL(prURL) + "@" + headSHA
    }

    private static func write(
        prURL: String, headSHA: String, machine: String, inProgress: Bool, backend: CodeBackend
    ) async {
        let description = inProgress ? ReviewingLabel.inProgressDescription : ReviewingLabel.finishedDescription
        do {
            try await backend.setReviewingStatus(
                prURL: prURL, headSHA: headSHA, machine: machine, inProgress: inProgress)
            CrowLog.info("[ReviewingLabel] \(ReviewingLabel.statusContext) on \(prURL): \(description)")
        } catch {
            if inProgress, ReviewingLabel.isRefusal(error.localizedDescription) {
                refusedStarts.insert(startKey(prURL, headSHA))
            }
            CrowLog.info("[ReviewingLabel] could not set \(ReviewingLabel.statusContext) on \(prURL): \(error.localizedDescription)")
        }
    }

    private static func supported(_ backend: CodeBackend?) -> CodeBackend? {
        guard let backend, backend.capabilities.contains(.reviewInProgressLabel) else { return nil }
        return backend
    }

    // MARK: - Labels older builds left

    /// Take the `crow:reviewing` label off the PRs where this viewer's older
    /// build left it, except while removing it would restart a suite
    /// (``ReviewingLabel/staleRemovals(candidates:liveReviewPRURLs:viewerLogin:)``).
    /// True when none of the viewer's are left, so the caller can stop asking.
    /// Never throws.
    static func cleanUpLabels(livePRURLs: Set<String>, backend: CodeBackend?, enabled: Bool? = nil) async -> Bool {
        guard enabled ?? isEnabled(), let backend = supported(backend) else { return false }
        let listing: ReviewingLabelListing
        do {
            listing = try await backend.listOpenReviewingLabels()
        } catch {
            CrowLog.info("[ReviewingLabel] label cleanup failed: \(error.localizedDescription)")
            return false
        }
        var left = listing.candidates.count {
            ReviewingLabel.shouldRemove(latestActor: $0.latestActor, viewerLogin: listing.viewerLogin)
        }
        let stale = ReviewingLabel.staleRemovals(
            candidates: listing.candidates,
            liveReviewPRURLs: livePRURLs,
            viewerLogin: listing.viewerLogin
        )
        for url in stale where !isHeld(url) {
            do {
                try await backend.removeReviewingLabel(prURL: url)
                left -= 1
                CrowLog.info("[ReviewingLabel] removed an old \(ReviewingLabel.name) from \(url)")
            } catch {
                CrowLog.info("[ReviewingLabel] could not remove \(ReviewingLabel.name) from \(url): \(error.localizedDescription)")
            }
        }
        return left == 0
    }
}
