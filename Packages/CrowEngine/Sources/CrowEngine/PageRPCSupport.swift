import CrowCore
import CrowIPC
import Foundation

/// Decode and encode helpers for the `page-*` RPCs behind `crow page`
/// (CROW-1712). Kept out of the router so the params and the page JSON are
/// testable without a socket, and so the Artifacts strip (T9) and MCP (T10)
/// can render a page the same way `crow page list` does.
public enum PageRPC {
    /// `page-register`'s params as a registration. Each field is checked by
    /// ``PageRegistry/validated(_:)``; this only checks the JSON types.
    public static func registration(_ params: [String: JSONValue]) throws -> PageRegistration {
        func optional(_ key: String) throws -> String? {
            guard let value = params[key], value != .null else { return nil }
            guard let string = value.stringValue else {
                throw RPCError.invalidParams("\(key) must be a string")
            }
            return string
        }
        guard let url = try optional("url") else { throw RPCError.invalidParams("url is required") }
        guard let surface = try optional("surface") else { throw RPCError.invalidParams("surface is required") }
        return try validated(PageRegistration(
            url: url, surface: surface,
            items: try optional("items"), decisions: try optional("decisions"),
            session: try optional("session"), title: try optional("title")))
    }

    /// ``PageRegistry/validated(_:)``, with its error as an RPC error.
    public static func validated(_ registration: PageRegistration) throws -> PageRegistration {
        do {
            return try PageRegistry.validated(registration)
        } catch let error as PageRegistryError {
            throw rpcError(error)
        }
    }

    /// `page-list`'s optional `surface` and `session` filters.
    public static func filters(_ params: [String: JSONValue]) throws -> (surface: String?, session: String?) {
        var surface: String?
        var session: String?
        do {
            if let raw = params["surface"]?.stringValue { surface = try PageRegistry.validatedSurface(raw) }
            if let raw = params["session"]?.stringValue { session = try PageRegistry.validatedSession(raw) }
        } catch let error as PageRegistryError {
            throw rpcError(error)
        }
        return (surface, session)
    }

    /// The pages `page-list` returns: filtered, newest run first.
    public static func listed(
        _ pages: [RegisteredPage], surface: String?, session: String?
    ) -> [RegisteredPage] {
        pages
            .filter { surface == nil || $0.surface == surface }
            .filter { session == nil || $0.session == session }
            .enumerated()
            .sorted { lhs, rhs in
                lhs.element.lastRun != rhs.element.lastRun
                    ? lhs.element.lastRun > rhs.element.lastRun
                    : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// One page as every reader gets it. `items` and `decisions` are the
    /// registered paths; `item_count`, `waiting` and `waiting_ids` come from
    /// them now (``DecisionPageStatus``). `session_name` is the session's name
    /// while it exists.
    public static func pageJSON(
        _ page: RegisteredPage, summary: DecisionPageSummary, sessionName: String?
    ) -> JSONValue {
        func string(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        func int(_ value: Int?) -> JSONValue { value.map(JSONValue.int) ?? .null }
        func date(_ value: Date?) -> JSONValue { value.map { .string(iso($0)) } ?? .null }
        return .object([
            "url": .string(page.url),
            "surface": .string(page.surface),
            "title": string(summary.title),
            "last_run": .string(iso(page.lastRun)),
            "registered_at": .string(iso(page.registeredAt)),
            "session": string(page.session),
            "session_name": string(sessionName),
            "items": string(page.items),
            "decisions": string(page.decisions),
            "run_id": string(summary.runID),
            "run_at": string(summary.runAt),
            "item_count": int(summary.itemCount),
            "waiting": int(summary.waiting),
            "waiting_ids": .array(summary.waitingIDs.map(JSONValue.string)),
            "decisions_at": date(summary.decisionsAt),
            "problem": string(summary.problem),
        ])
    }

    /// `page-get`'s answer (CROW-1716): the page as `page-list` shows it, and
    /// `items`, each `{id, waiting, decision, item}`. `item` is the item as
    /// `items.json` holds it, and `decision` its decision doc from the last
    /// read-back, or null. `items` is null when the page has no readable
    /// `items.json`; `page.problem` then says why, when one is registered.
    public static func detailJSON(
        _ page: RegisteredPage, detail: DecisionPageDetail, sessionName: String?
    ) -> [String: JSONValue] {
        let items: JSONValue = detail.items.map { states in
            .array(states.map { state in
                .object([
                    "id": .string(state.id),
                    "waiting": .bool(state.waiting),
                    "decision": state.decision.flatMap(object) ?? .null,
                    "item": object(state.item) ?? .object([:]),
                ])
            })
        } ?? .null
        return [
            "page": pageJSON(page, summary: detail.summary, sessionName: sessionName),
            "items": items,
        ]
    }

    /// JSON object bytes as a `JSONValue`, or nil when they aren't one.
    private static func object(_ data: Data) -> JSONValue? {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              value.objectValue != nil else { return nil }
        return value
    }

    public static func rpcError(_ error: PageRegistryError) -> RPCError {
        switch error {
        case .invalid(let message): .invalidParams(message)
        case .unreadable(let message): .applicationError(message)
        }
    }

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
