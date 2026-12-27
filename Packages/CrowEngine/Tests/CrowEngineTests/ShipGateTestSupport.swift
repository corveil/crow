import CrowCore
import CrowProvider
@testable import CrowEngine

/// Whether the watcher merges `pr` for a session set to Ship (crow#1977): the
/// PR is a candidate, and it passes the whole merge gate on the unattended
/// approval rule, as `AutoMergeController.evaluateAutoMerge` asks it.
func shipMerges(
    pr: PRRecord, session: Session, mergeWithoutReview: Bool = false, selfReview: Bool = false
) -> Bool {
    AutoMergeController.shouldAttemptAutoMerge(pr: pr, session: session)
        && MergeGate.evaluate(
            MergeGateFacts(pr),
            rules: MergeGateRules(
                approval: .unattended, mergeWithoutReview: mergeWithoutReview, selfReview: selfReview),
            setting: .ship).pass
}

extension StoredMergeSetting {
    /// A setting someone chose, on a PR crowd hasn't looked at yet.
    static func chosen(_ mode: SessionAutonomy) -> StoredMergeSetting { .init(mode: mode, source: .set) }
}
