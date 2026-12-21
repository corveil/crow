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
    case reviewSession(String)
    case noTicketURL(String)
    case noPRLink(String)
    case noProvider(String)
    case unsupportedByProvider(String)
    case unparseableRepo(String)
    case providerFailed(String)
    /// The action can't run right now; the message says why and when to retry.
    case busy(String)
    /// The session is full-stop (crow#1817): the action would let Crow merge
    /// its PR. Carries the verb.
    case fullStop(verb: String)
    /// The `session.autonomy` trial flag is off for the session, and the
    /// action only exists behind it (crow#1817). Carries the verb.
    case autonomyOff(String)

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound:
            "Session not found"
        case .managerSession(let verb):
            "\(verb) does not apply to Manager sessions"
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
        case .fullStop(let verb):
            // The caller is usually the session's own agent, so this names no
            // way out: the merge and the mode are the operator's.
            "\(verb) refused: this session is full-stop, so Crow never merges its PR. A person reviews "
                + "it and merges it with Merge PR. Leave the merge, and the session's merge mode, to them."
        case .autonomyOff(let verb):
            "\(verb) needs the session.autonomy trial flag, which is off for this session: "
                + "crow flag on session.autonomy (add --session <uuid> for one session)"
        }
    }
}
