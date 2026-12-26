import Foundation
import CrowCore
import CrowProvider

// MARK: - Full-send labeling (crow#1817)
//
// A full-send session's PR gets `crow:merge` from crowd once it is ready for
// review, so neither the agent nor the operator has to add it. The watcher's
// evaluation then merges it, held on the merge gate (`evaluateAutoMerge`).
// A full-stop session's PR goes the other way: crowd takes the label off and
// turns off GitHub auto-merge it armed, on every poll that finds either.

extension AutoMergeController {
    /// Failed adds before crowd stops labeling a PR until it is a draft again.
    nonisolated static let maxFullSendLabelFailures = 3

    /// What to do about one full-send PR's label this poll.
    enum FullSendLabelAction: Equatable {
        /// Nothing now.
        case none
        /// It is a draft or closed: forget it, so its next ready phase labels again.
        case forget
        /// It already carries the label: remember that, add nothing.
        case remember
        /// Add `crow:merge`.
        case add
    }

    /// Pure: the label action for a full-send session's PR.
    nonisolated static func fullSendLabelAction(
        pr: ViewerPR, alreadyHandled: Bool, failures: Int
    ) -> FullSendLabelAction {
        guard pr.state == "OPEN", !pr.isDraft else { return .forget }
        if hasAutoMergeLabel(pr: pr) { return alreadyHandled ? .none : .remember }
        guard !alreadyHandled, failures < maxFullSendLabelFailures else { return .none }
        return .add
    }

    /// Label every full-send session's ready PR once per ready phase.
    func applyFullSendLabels(byURL: [String: ViewerPR]) {
        for session in appState.sessions where Self.sessionEligibleForAutoMerge(session) {
            guard owner.autonomy(for: session)?.mode == .send,
                  let link = appState.links(for: session.id).first(where: { $0.linkType == .pr }),
                  let pr = byURL[link.url] else { continue }
            switch Self.fullSendLabelAction(
                pr: pr, alreadyHandled: fullSendLabeled.contains(link.url),
                failures: fullSendLabelFailures[link.url] ?? 0) {
            case .none:
                continue
            case .forget:
                fullSendLabeled.remove(link.url)
                fullSendLabelFailures[link.url] = nil
            case .remember:
                fullSendLabeled.insert(link.url)
            case .add:
                fullSendLabeled.insert(link.url)
                let sessionID = session.id
                let url = link.url
                CrowLog.automation("auto-merge: #\(pr.number) is full-send and ready for review — adding crow:merge")
                owner.mergeIO.spawn { [weak self] in
                    guard let self else { return }
                    do {
                        _ = try await self.owner.addMergeLabel(sessionID: sessionID)
                        self.fullSendLabelFailures[url] = nil
                    } catch {
                        // Try again next poll, up to the cap.
                        self.fullSendLabeled.remove(url)
                        self.fullSendLabelFailures[url, default: 0] += 1
                        CrowLog.automation(
                            "auto-merge: #\(pr.number) full-send couldn't add crow:merge "
                            + "(attempt \(self.fullSendLabelFailures[url] ?? 0)): \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    // MARK: - Full-stop disarm

    /// Failed disarms before crowd stops retrying a full-stop PR, until the
    /// session's mode changes.
    nonisolated static let maxFullStopDisarmFailures = 3

    /// Pure: whether a full-stop session's PR still has a path to an automated
    /// merge, the `crow:merge` label or GitHub auto-merge Crow armed
    /// (`autoMergeEnabledAt`). Only an open PR in this poll's fetch: a PR
    /// missing from it waits for a fetch that shows it.
    nonisolated static func fullStopNeedsDisarm(pr: ViewerPR?, autoMergeEnabledAt: Date?) -> Bool {
        guard let pr, pr.state == "OPEN" else { return false }
        return hasAutoMergeLabel(pr: pr) || autoMergeEnabledAt != nil
    }

    /// Disarm every full-stop session's PR that is still labeled or armed.
    ///
    /// `set-autonomy stop` disarms at once, but a session also turns
    /// full-stop without it: `session.autonomy` turned on over a ticketless
    /// session that was labeled and armed while it was off, or a ticket link
    /// removed. Here the watcher catches every route, and retries a disarm
    /// that failed partway, up to ``maxFullStopDisarmFailures``. Idempotent:
    /// a disarmed PR has no label and no `autoMergeEnabledAt`, so the next
    /// poll does nothing.
    func applyFullStopDisarms(byURL: [String: ViewerPR]) {
        for session in appState.sessions where Self.sessionEligibleForAutoMerge(session) {
            guard let link = appState.links(for: session.id).first(where: { $0.linkType == .pr }) else { continue }
            guard owner.autonomy(for: session)?.mode == .stop else {
                fullStopDisarmFailures[link.url] = nil
                continue
            }
            // Full-stop takes the label off, so a later switch back to
            // full-send must label the PR again.
            fullSendLabeled.remove(link.url)
            fullSendLabelFailures[link.url] = nil
            guard Self.fullStopNeedsDisarm(pr: byURL[link.url], autoMergeEnabledAt: session.autoMergeEnabledAt),
                  !fullStopDisarming.contains(session.id) else { continue }
            let failures = fullStopDisarmFailures[link.url] ?? 0
            guard failures < Self.maxFullStopDisarmFailures else { continue }
            fullStopDisarming.insert(session.id)
            let sessionID = session.id
            let url = link.url
            let number = byURL[link.url]?.number ?? 0
            CrowLog.automation("auto-merge: #\(number) is full-stop but still labeled or armed — disarming")
            owner.mergeIO.spawn { [weak self] in
                guard let self else { return }
                let warnings = await self.owner.disarmForFullStop(sessionID: sessionID, trigger: "auto-merge watcher")
                self.fullStopDisarming.remove(sessionID)
                if warnings.isEmpty {
                    self.fullStopDisarmFailures[url] = nil
                } else {
                    self.fullStopDisarmFailures[url, default: 0] += 1
                    if self.fullStopDisarmFailures[url] == Self.maxFullStopDisarmFailures {
                        CrowLog.automation(
                            "auto-merge: #\(number) full-stop disarm failed \(Self.maxFullStopDisarmFailures) times — "
                            + "giving up until the session's mode changes; GitHub may still merge it")
                    }
                }
            }
        }
    }
}
