import CrowCore
import CrowPersistence
import Foundation

/// Keeps the pages an SDK session's replies point at as its secondary links
/// (crow#1757).
///
/// crowd hands it each batch of events the SDK event store commits. Only a
/// completed `assistant_message` is read, a subagent's included (its reply is
/// the session's own output too). Tool calls and their output never are, so
/// the URLs in `curl` and `gh` output stay out. The rules for which URLs in a
/// message count, the dedupe and the cap are `SessionLinkCapture`'s.
///
/// Terminal sessions get none of this: their output is a screen, not typed
/// items (ADR 0015). `crow add-link --secondary` works for any session.
public enum SecondaryLinkCaptureService {
    /// The texts of the completed assistant messages among `events`.
    public static func assistantTexts(in events: [AgentRuntimeEvent]) -> [String] {
        events.compactMap { event in
            guard case .itemUpserted(let item) = event.body,
                  item.kind == .assistantMessage, item.status == .completed,
                  let text = item.text, !text.isEmpty
            else { return nil }
            return text
        }
    }

    /// Capture the links in `texts` for the session. Returns the links added.
    /// A session crowd no longer has gets nothing.
    @MainActor
    @discardableResult
    public static func capture(
        texts: [String], sessionID: UUID, appState: AppState, store: JSONStore
    ) -> [SessionLink] {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else { return [] }
        let candidates = texts.flatMap { SessionLinkCapture.candidates(inAssistantText: $0) }
        guard !candidates.isEmpty else { return [] }
        let merged = SessionLinkCapture.merge(
            candidates, into: appState.allLinks(for: sessionID),
            sessionID: sessionID, ticketURL: session.ticketURL)
        guard !merged.added.isEmpty else { return [] }
        apply(merged, sessionID: sessionID, appState: appState, store: store)
        return merged.added
    }

    /// Write a merge to `AppState` and `store.json`: the added links in, the
    /// ones past the cap out.
    @MainActor
    static func apply(
        _ merged: SessionLinkCapture.MergeResult, sessionID: UUID, appState: AppState, store: JSONStore
    ) {
        appState.links[sessionID] = merged.links.isEmpty ? nil : merged.links
        let added = merged.added
        let dropped = Set(merged.dropped)
        store.mutate { data in
            if !dropped.isEmpty { data.links.removeAll { dropped.contains($0.id) } }
            data.links.append(contentsOf: added)
        }
    }
}
