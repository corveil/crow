import Foundation

/// Where a PR's self-review stands on its head commit (CROW-1767): the
/// ``ReviewBodyPost/selfReviewContext`` (`crow/review`) commit status that a
/// self-review posts (CROW-1766).
///
/// Read off the head commit's status rollup, so a status set on an earlier
/// commit never counts: a push leaves the new head `missing` until a review
/// of that head starts.
public enum SelfReviewState: String, Codable, Sendable, Equatable {
    /// No `crow/review` status on the head: no review of this commit has
    /// started, or the status wasn't fetched.
    case missing
    /// A review of the head is running (`PENDING`, or `EXPECTED`).
    case pending
    /// The review approved the head (`SUCCESS`).
    case passing
    /// The review requested changes (`FAILURE`), or the status errored (`ERROR`).
    case failing

    /// The state for a GitHub `StatusContext.state`, or `nil` for no status.
    /// An unknown state reads as `pending`: it is not a pass, so it holds a
    /// merge, and it is not a verdict, so it prompts nobody.
    public static func from(statusState: String?) -> SelfReviewState {
        switch statusState?.uppercased() {
        case nil, "": return .missing
        case "SUCCESS": return .passing
        case "FAILURE", "ERROR": return .failing
        default: return .pending
        }
    }
}
