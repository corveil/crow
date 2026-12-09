import Foundation

/// A user-triggered next step that maps 1:1 to a PR status badge on the
/// session card. Selecting the action injects a deterministic prompt into
/// the session's managed Claude Code terminal so the user can act without
/// switching focus into the session.
///
/// Mirrors the auto-respond pipeline (`AutoRespondCoordinator`) but bypasses
/// the per-toggle `AutoRespondSettings` gate — the user clicked, so intent
/// is explicit.
public enum QuickAction: String, Sendable, Equatable {
    /// `mergeable == .conflicting` — rebase onto base and resolve conflicts.
    case fixConflicts
    /// `reviewStatus == .changesRequested` — read review feedback and fix.
    case addressChanges
    /// `checksPass == .failing` — investigate failing checks and fix.
    case fixChecks
    /// `isReadyToMerge` — merge the PR. Where the code backend has
    /// `.directMerge` (GitHub) the daemon merges it itself instead of
    /// prompting the agent (CROW-1598); GitLab keeps the prompt.
    case mergePR
    /// `reviewStatus == .changesRequested` on a **review** session — re-run the
    /// review on the author's latest head and post a fresh verdict. The
    /// reviewer-side counterpart to `addressChanges`; never edits code (#757).
    /// Manual counterpart to the automatic head-advance re-review (#756) —
    /// both share `QuickActionPrompts.reReviewPrompt` so they can't drift.
    case reReview

    /// Whether this action modifies the code under review — commits/pushes to
    /// the PR branch. A reviewer must never do this to the branch they review
    /// (CROW-551), so `dispatchManual` refuses these on review sessions,
    /// mirroring `AutoRespondCoordinator.shouldSkipReviewSession` on the manual
    /// path (#757). `reReview` and `mergePR` are not code-modifying in this
    /// sense and stay allowed.
    public var modifiesCodeUnderReview: Bool {
        switch self {
        case .addressChanges, .fixChecks, .fixConflicts: return true
        case .mergePR, .reReview:                        return false
        }
    }
}

/// Outcome of a manual `dispatchManual(action:sessionID:)` attempt. Lets callers
/// (the daemon `quick-action` handler, the web UI) report honestly instead of
/// assuming success: `dispatchManual` silently skips — NSLog only — when there's
/// no managed terminal, the terminal surface isn't ready, or the session has no
/// PR link, which previously surfaced as a false "dispatched" echo (#730).
public enum QuickActionDispatchResult: Sendable, Equatable {
    /// The prompt was pasted into the session's managed agent terminal, or,
    /// for an SDK session (crow#1623), handed to its runtime as a queued
    /// message. A message the runtime then refuses is held and sent again.
    case sent
    /// The session has no managed terminal to send the prompt to.
    case noManagedTerminal
    /// The managed terminal exists but its surface isn't initialized yet.
    case surfaceNotReady
    /// The session has no `.pr` link, so there's no PR to act on.
    case noPRLink
    /// The action modifies the code under review but the session is a **review**
    /// (reviewer) session — refused so the reviewer never commits to the branch
    /// under review, mirroring `shouldSkipReviewSession` on the manual path (#757).
    case forbiddenOnReviewSession
    /// The agent is at its usage limit (CROW-1541), so the prompt was queued
    /// instead of typed: text sent now is lost. Crow delivers it once, after
    /// the limit resets.
    case heldForUsageLimit
    /// The agent isn't running: its pane is back at a shell (CROW-1540). The
    /// prompt was queued instead of typed, since a shell would run it as a
    /// command. Crow delivers it once the agent is relaunched.
    case heldForAgentExited
    /// An SDK session whose runner isn't attached (crow#1623): queued until
    /// one is.
    case heldForRunner
    /// An SDK session whose agent waits on an approval or a question: queued
    /// until it is answered.
    case heldForRequest

    public var isSent: Bool { self == .sent }
    public var isHeld: Bool {
        switch self {
        case .heldForUsageLimit, .heldForAgentExited, .heldForRunner, .heldForRequest: true
        default: false
        }
    }

    /// User-facing reason a manual dispatch was skipped; `nil` when actually sent.
    public var skipReason: String? {
        switch self {
        case .sent:                     return nil
        case .noManagedTerminal:        return "no active agent terminal for this session"
        case .surfaceNotReady:          return "the agent terminal isn't ready yet"
        case .noPRLink:                 return "this session has no linked PR"
        case .forbiddenOnReviewSession: return "a reviewer can't modify the branch under review — use Re-review instead"
        case .heldForUsageLimit:        return "the agent is at its usage limit; Crow will send this once the limit resets"
        case .heldForAgentExited:       return "the agent isn't running (its pane is at a shell); Crow will send this once the agent is relaunched"
        case .heldForRunner:            return "the session's SDK runner isn't attached; Crow will send this once it is"
        case .heldForRequest:           return "the agent is waiting on an approval or question; Crow will send this once it is answered"
        }
    }
}
