import Foundation
import CrowCore
import CrowProvider

// MARK: - Full-send labeling (crow#1817)
//
// A full-send session's PR gets `crow:merge` from crowd once it is ready for
// review, so neither the agent nor the operator has to add it. The watcher's
// evaluation then merges it, held on the merge gate (`evaluateAutoMerge`).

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
                Task { @MainActor [weak self] in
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
}
