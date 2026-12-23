import CrowCore
import CrowIPC
import Foundation

/// `review_prompt_stop` on `list-sessions` and `get-session` (crow#1919):
/// `{message, since}` while the session waits on the operator because Crow
/// stopped prompting its agent about a "changes requested" review, else null.
@MainActor
public enum ReviewPromptStopJSON {
    /// The stop itself is as old as the last poll, so it is left out while the
    /// agent is working or asking something, and once the session is finished.
    public static func field(for session: Session, appState: AppState) -> JSONValue {
        guard let stop = appState.reviewPromptStops[session.id],
              session.status != .completed, session.status != .archived else { return .null }
        let activity = appState.existingHookState(for: session.id)?.activityState ?? .idle
        guard activity == .idle || activity == .done else { return .null }
        return .object([
            "message": .string(stop.message),
            "since": .string(ISO8601DateFormatter().string(from: stop.since)),
        ])
    }
}
