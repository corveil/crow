import CrowCore
import CrowEngine
import CrowIPC
import Foundation

// crow#1828: snoozing a session, behind the `threads.snooze` trial flag.
//
// - `snooze-session`   write: hide the session until a time (`until`, an ISO
//                      8601 time; `for_seconds`; or `indefinitely`), waking it
//                      early for the PR events in `wake_on`.
// - `unsnooze-session` write: end the snooze now.
//
// Neither is exported over MCP (no `mcp:` flag on the ledger rows).

/// The time a `snooze-session` call asks for: exactly one of `until`,
/// `for_seconds` and `indefinitely`. Throws on none, several, or one that
/// can't be read.
func snoozeUntilParam(_ params: [String: JSONValue], now: Date) throws -> Date {
    let until = params["until"].flatMap { $0 == .null ? nil : $0 }
    let duration = params["for_seconds"].flatMap { $0 == .null ? nil : $0 }
    let indefinitely = params["indefinitely"]?.boolValue == true
    let given = [until != nil, duration != nil, indefinitely].filter { $0 }.count
    guard given == 1 else {
        throw DaemonRPCError.invalidParams("Give exactly one of until (ISO 8601), for_seconds, or indefinitely: true")
    }
    if indefinitely { return SessionSnooze.indefiniteUntil }
    if let duration {
        let seconds = duration.doubleValue ?? duration.intValue.map(Double.init)
        guard let seconds, seconds > 0, seconds.isFinite else {
            throw DaemonRPCError.invalidParams("for_seconds must be a number of seconds above 0")
        }
        return now.addingTimeInterval(seconds)
    }
    guard let raw = until?.stringValue, let date = parseSnoozeTime(raw) else {
        throw DaemonRPCError.invalidParams(
            "until must be an ISO 8601 time with a zone, such as 2026-12-22T09:00:00-06:00 or 2026-12-22T15:00:00Z")
    }
    return date
}

/// An ISO 8601 time with its zone (`Z` or an offset), with or without
/// fractional seconds.
func parseSnoozeTime(_ raw: String) -> Date? {
    let text = raw.trimmingCharacters(in: .whitespaces)
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
}

/// The `wake_on` param: an array of words or one comma-separated string;
/// absent or null for none. Throws on a word that isn't `review`, `checks`
/// or `closed`.
func snoozeWakeOnParam(_ value: JSONValue?) throws -> [SnoozePRWake] {
    let raw: String
    switch value {
    case nil, .null?:
        return []
    case .array(let items)?:
        raw = items.compactMap(\.stringValue).joined(separator: ",")
    case let value?:
        guard let text = value.stringValue else {
            throw DaemonRPCError.invalidParams("wake_on must be review, checks and/or closed")
        }
        raw = text
    }
    guard let events = SnoozePRWake.parseList(raw) else {
        throw DaemonRPCError.invalidParams(
            "wake_on must be review, checks and/or closed, not \(raw.prefix(60))")
    }
    return events
}

func makeSnoozeHandlers(sessionService: SessionService?) -> [String: CommandRouter.Handler] {
    [
        "snooze-session": { params in
            let id: UUID
            do { id = try SessionLifecycleRPC.sessionID(from: params) } catch {
                throw DaemonRPCError.invalidParams("session_id required (UUID)")
            }
            let until = try snoozeUntilParam(params, now: Date())
            let wakeOn = try snoozeWakeOnParam(params["wake_on"])
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Snoozing a session requires the session service")
            }
            return try await MainActor.run {
                let session: Session
                do {
                    session = try sessionService.snooze.snooze(sessionID: id, until: until, wakeOn: wakeOn)
                } catch let error as SessionSnoozeController.SnoozeError {
                    throw DaemonRPCError.applicationError(error.localizedDescription)
                }
                var body: [String: JSONValue] = [
                    "ok": .bool(true), "session_id": .string(id.uuidString), "name": .string(session.name),
                    "indefinitely": .bool(SessionSnooze.isIndefinite(until)),
                ]
                body.merge(SessionSnoozeJSON.fields(for: session)) { _, new in new }
                return body
            }
        },

        "unsnooze-session": { params in
            let id: UUID
            do { id = try SessionLifecycleRPC.sessionID(from: params) } catch {
                throw DaemonRPCError.invalidParams("session_id required (UUID)")
            }
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Unsnoozing a session requires the session service")
            }
            return try await MainActor.run {
                let result: (session: Session, wasSnoozed: Bool)
                do {
                    result = try sessionService.snooze.unsnooze(sessionID: id)
                } catch let error as SessionSnoozeController.SnoozeError {
                    throw DaemonRPCError.applicationError(error.localizedDescription)
                }
                var body: [String: JSONValue] = [
                    "ok": .bool(true), "session_id": .string(id.uuidString), "name": .string(result.session.name),
                    "was_snoozed": .bool(result.wasSnoozed),
                ]
                body.merge(SessionSnoozeJSON.fields(for: result.session)) { _, new in new }
                return body
            }
        },
    ]
}
