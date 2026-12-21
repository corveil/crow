import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `snooze-session` and `unsnooze-session` (crow#1828): the params, the
/// `threads.snooze` gate, the refusals and the stored record.
@Suite("snooze-session / unsnooze-session (crow#1828)")
@MainActor
struct SnoozeRPCHandlerTests {
    struct Fixture {
        let appState: AppState
        let store: JSONStore
        let service: SessionService
        let session: Session
        let handlers: [String: CommandRouter.Handler]

        func call(_ method: String, _ params: [String: JSONValue]) async throws -> [String: JSONValue] {
            var params = params
            if params["session_id"] == nil { params["session_id"] = .string(session.id.uuidString) }
            return try await handlers[method]!(params)
        }

        var stored: Session? { store.data.sessions.first { $0.id == session.id } }
        @MainActor var live: Session? { appState.sessions.first { $0.id == session.id } }
    }

    func fixture(flag: Bool = true) -> Fixture {
        let session = Session(name: "feature/x", kind: .work)
        let manager = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        let appState = AppState()
        appState.sessions = [manager, session]
        let store = JSONStore.temporary()
        store.mutate { $0.sessions = [manager, session] }
        let service = SessionService(store: store, appState: appState)
        service.snooze.isEnabled = { flag }
        return Fixture(appState: appState, store: store, service: service, session: session,
                       handlers: makeSnoozeHandlers(sessionService: service))
    }

    func applicationError(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch DaemonRPCError.applicationError(let message) {
            return message
        } catch {
            return "\(error)"
        }
    }

    @Test func snoozeUntilATimeStoresItAndAnswersTheFields() async throws {
        let f = fixture()
        let until = Date().addingTimeInterval(3600)
        let fmt = ISO8601DateFormatter()
        let res = try await f.call("snooze-session", [
            "until": .string(fmt.string(from: until)), "wake_on": .array([.string("closed"), .string("review")]),
        ])
        #expect(res["ok"] == .bool(true))
        #expect(res["indefinitely"] == .bool(false))
        #expect(res["snooze_wake_on"] == .array([.string("review"), .string("closed")]))
        let stored = try #require(f.stored)
        #expect(abs((stored.snoozedUntil ?? .distantPast).timeIntervalSince(until)) < 1)
        #expect(stored.snoozeWakeOn == [.review, .closed])
        #expect(f.live?.isSnoozed == true)
    }

    @Test func forSecondsAndIndefinitely() async throws {
        let f = fixture()
        let before = Date()
        _ = try await f.call("snooze-session", ["for_seconds": .int(5400), "wake_on": .string("checks")])
        let until = try #require(f.live?.snoozedUntil)
        #expect(until.timeIntervalSince(before) >= 5400 && until.timeIntervalSince(before) < 5460)
        #expect(f.live?.snoozeWakeOn == [.checks])

        let res = try await f.call("snooze-session", ["indefinitely": .bool(true)])
        #expect(res["indefinitely"] == .bool(true))
        #expect(f.live?.snoozedUntil == SessionSnooze.indefiniteUntil)
        #expect(f.live?.snoozeWakeOn == [], "a new snooze starts fresh")
    }

    @Test func badParamsAreRefused() async throws {
        let f = fixture()
        let cases: [[String: JSONValue]] = [
            [:],
            ["for_seconds": .int(60), "indefinitely": .bool(true)],
            ["until": .string("tomorrow")],
            ["until": .string("2026-12-22T09:00:00")],
            ["for_seconds": .int(0)],
            ["indefinitely": .bool(true), "wake_on": .string("merged")],
        ]
        for params in cases {
            await #expect(throws: DaemonRPCError.self, "\(params)") {
                _ = try await f.call("snooze-session", params)
            }
        }
        await #expect(throws: DaemonRPCError.self) {
            _ = try await f.handlers["snooze-session"]!(["session_id": .string("nope"), "indefinitely": .bool(true)])
        }
        #expect(f.live?.isSnoozed == false)
    }

    @Test func thePrimaryManagerAndAPastTimeAreRefused() async throws {
        let f = fixture()
        let manager = await applicationError {
            _ = try await f.call("snooze-session", [
                "session_id": .string(AppState.managerSessionID.uuidString), "indefinitely": .bool(true),
            ])
        }
        #expect(manager?.contains("primary Manager") == true)
        let past = await applicationError {
            _ = try await f.call("snooze-session", ["until": .string("2020-01-01T00:00:00Z")])
        }
        #expect(past != nil)
    }

    @Test func withTheFlagOffBothVerbsRefuseAndNameTheFlag() async throws {
        let f = fixture(flag: false)
        for method in ["snooze-session", "unsnooze-session"] {
            let message = await applicationError {
                _ = try await f.call(method, method == "snooze-session" ? ["indefinitely": .bool(true)] : [:])
            }
            #expect(message?.contains("threads.snooze") == true, "\(method)")
        }
        #expect(f.stored?.isSnoozed == false)
    }

    @Test func unsnoozeEndsItWithoutAWake() async throws {
        let f = fixture()
        _ = try await f.call("snooze-session", ["indefinitely": .bool(true)])
        let res = try await f.call("unsnooze-session", [:])
        #expect(res["was_snoozed"] == .bool(true))
        #expect(res["snoozed_until"] == .null)
        #expect(res["last_snooze_wake_at"] == .null)
        #expect(f.stored?.isSnoozed == false)
        #expect(try await f.call("unsnooze-session", [:])["was_snoozed"] == .bool(false))
    }
}
