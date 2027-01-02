import Foundation

/// ``AppState/producedPR(for:)`` for many sessions, with the attributions read
/// once. They outlive their sessions, so there can be tens of thousands.
///
/// A snapshot of the state it was built from, like ``AssignedIssueLookup``:
/// build it where you use it, in the same main-actor turn, and don't keep it.
@MainActor
public struct ProducedPRLookup {
    private let appState: AppState
    /// The attributions that name each session, in `prAttributions`' own order,
    /// which decides between two that tie.
    private var attributed: [UUID: [PRSessionAttribution]]

    init(appState: AppState, sessions: [Session]) {
        self.appState = appState
        attributed = Dictionary(sessions.map { ($0.id, []) }, uniquingKeysWith: { first, _ in first })
        for attribution in appState.prAttributions.values {
            for id in attribution.sessionIDs where attributed[id] != nil {
                attributed[id]?.append(attribution)
            }
        }
    }

    /// `session` must be one of those the lookup was built for.
    public func producedPR(for session: Session) -> (url: String, number: Int)? {
        appState.producedPR(for: session, attributed: attributed[session.id] ?? [])
    }
}
