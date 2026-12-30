import CrowCore
import Foundation

/// Why a provider-side session action (`mark-issue-done`, `add-merge-label`)
/// couldn't complete.
///
/// These entry points used to be `async -> Void` that returned early on every
/// unmet precondition and swallowed every provider error, so a caller could not
/// tell "closed the issue" from "did nothing" (CROW-816). The web UI hid the
/// menu items instead; the CLI has no equivalent affordance, and hiding is not
/// a substitute for reporting in either case.
///
/// Messages name the fix where there is one — a CLI user reading
/// `add-merge-label needs a linked PR` should not have to read the source to
/// learn how to attach one.
public enum SessionActionError: Error, LocalizedError, Equatable {
    case sessionNotFound
    case managerSession(String)
    /// A Manager with no PR linked asked for something about its PR (crow#2089).
    case managerHasNoPR(String)
    case reviewSession(String)
    case noTicketURL(String)
    case noPRLink(String)
    case noProvider(String)
    case unsupportedByProvider(String)
    case unparseableRepo(String)
    case providerFailed(String)
    /// The action can't run right now; the message says why and when to retry.
    case busy(String)
    /// A session asked to loosen its own merge setting (crow#1977), which only
    /// the operator may. Carries the verb and the setting it has.
    case loosensOwnSetting(verb: String, current: SessionAutonomy)

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound:
            "Session not found"
        case .managerSession(let verb):
            "\(verb) does not apply to Manager sessions"
        case .managerHasNoPR(let verb):
            "\(verb) needs a linked PR, and this Manager has no PR linked — attach one with "
                + "`crow add-link --type pr --url …`"
        case .reviewSession(let verb):
            "\(verb) does not apply to review sessions: Crow's auto-merge watcher never merges for them"
        case .noTicketURL(let verb):
            "\(verb) needs a linked ticket — attach one with `crow set-ticket --url …` or `crow add-link --type ticket`"
        case .noPRLink(let verb):
            "\(verb) needs a linked PR — attach one with `crow add-link --type pr --url …`"
        case .noProvider(let verb):
            "\(verb) needs the session's repo to resolve to a configured provider"
        case .unsupportedByProvider(let detail):
            "Not supported by this provider: \(detail)"
        case .unparseableRepo(let url):
            "Could not parse an owner/repo slug from \(url)"
        case .providerFailed(let detail):
            "Provider call failed: \(detail)"
        case .busy(let message):
            message
        case .loosensOwnSetting(let verb, let current):
            // The caller is the session's own agent, so this names no way out.
            "\(verb) refused: this PR is set to \(current.displayName), and a session can only tighten its own "
                + "merge setting (Ship, then Ask me, then Hold). Loosening it is the operator's choice: they "
                + "change it in Crow. Leave the merge to them."
        }
    }
}
