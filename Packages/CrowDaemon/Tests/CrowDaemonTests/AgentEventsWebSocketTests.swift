import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation
import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import HummingbirdWSClient
import HummingbirdWSTesting
import NIOCore
import Testing

@testable import CrowDaemon

/// crow#1620 through the production `/rpc` binding: the reader hands
/// `agent-events-subscribe` and `-unsubscribe` to the hub, the single writer
/// reports each frame written so a subscriber's backlog drains, and a closed
/// socket drops its subscriptions. The production command router answers the
/// same two methods with an error naming `get-agent-events`, over the Unix
/// socket's path and `POST /rpc`. A real loopback server, as in
/// `WebSocketFrameSizeTests`; the event store is a temporary directory
/// (ADR 0012).
@Suite("Agent events over /rpc", .timeLimit(.minutes(1)))
struct AgentEventsWebSocketTests {
    private static let clientConfig = WebSocketClientConfiguration(
        maxFrameSize: CrowDaemon.maxWebSocketFrameSize, closeTimeout: .seconds(5))

    struct Closed: Error {}

    /// What the client saw, carried out of the socket closure.
    private actor Log {
        private(set) var responses: [Int: [String: JSONValue]] = [:]
        private(set) var pushes: [(method: String, session: String?, seq: Int?)] = []
        private(set) var subscribersMidway = -1

        func response(_ id: Int, _ frame: [String: JSONValue]) { responses[id] = frame }
        func push(_ frame: [String: JSONValue]) {
            let params = frame["params"]?.objectValue
            pushes.append((
                frame["method"]?.stringValue ?? "", params?["session_id"]?.stringValue,
                params?["session_seq"]?.intValue))
        }
        func midway(_ count: Int) { subscribersMidway = count }
    }

    private static func tempDevRoot() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-agent-events-\(UUID().uuidString)").path
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The production router, with the event store wired in as crowd does.
    @MainActor
    private static func router(store: AgentEventStore, sessions: [Session], devRoot: String) -> CommandRouter {
        let appState = AppState()
        appState.sessions = sessions
        return makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil, agentEventStore: store)
    }

    /// Production `/rpc` on both transports, the shape `CrowDaemon.run` builds.
    private static func makeApp(router: CommandRouter, hub: AgentEventHub, devRoot: String) -> some ApplicationProtocol {
        let http = Router(context: CrowHTTPContext.self)
        RPCHTTPHandler.mount(on: http, commandRouter: router, boundHost: "127.0.0.1", devRoot: devRoot)
        let ws = Router(context: CrowWSContext.self)
        RPCWebSocketHandler.mount(
            on: ws, commandRouter: router, eventHub: EventHub(), agentEvents: hub,
            boundHost: "127.0.0.1", sessions: SessionStore(), devRoot: devRoot)
        return Application(
            router: http,
            server: .http1WebSocketUpgrade(
                webSocketRouter: ws,
                configuration: .init(ws: .init(maxFrameSize: CrowDaemon.maxWebSocketFrameSize))),
            configuration: .init(address: .hostname("127.0.0.1", port: 0), serverName: "crowd-test"))
    }

    private static func request(
        _ id: Int, _ method: String, _ session: UUID, _ params: [String: JSONValue] = [:]
    ) throws -> String {
        var all = params
        all["session_id"] = .string(session.uuidString)
        let request = JSONRPCRequest(id: id, method: method, params: all)
        return String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
    }

    /// The next JSON frame from the server.
    private static func next(
        _ frames: inout WebSocketInboundMessageStream.AsyncIterator
    ) async throws -> [String: JSONValue] {
        while let message = try await frames.next() {
            guard case .text(let text) = message,
                  let frame = try? JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)) else { continue }
            return frame
        }
        throw Closed()
    }

    @Test("subscribe, more live frames than the frame budget and no reset, unsubscribe, and a close drops the rest")
    func liveStreamThroughRPC() async throws {
        let temp = try AgentEventHubTests.TempStore()
        let devRoot = Self.tempDevRoot()
        let (session, other) = (UUID(), UUID())
        let router = await Self.router(
            store: temp.store,
            sessions: [
                Session(id: session, name: "one", kind: .work, agentRuntime: .sdk),
                Session(id: other, name: "two", kind: .work, agentRuntime: .sdk),
            ],
            devRoot: devRoot)
        // A budget of 4 unwritten frames: 12 frames in a row pass only if the
        // writer reports each one written.
        var limits = AgentEventHub.Limits()
        limits.queueFrames = 4
        let hub = AgentEventHub(store: temp.store, limits: limits)
        let log = Log()
        let live = 12

        try await Self.makeApp(router: router, hub: hub, devRoot: devRoot).test(.live) { client in
            try await client.finishConnecting()
            _ = try await client.ws("/rpc", configuration: Self.clientConfig) { inbound, outbound, _ in
                var frames = inbound.messages(maxSize: CrowDaemon.maxWebSocketFrameSize).makeAsyncIterator()
                try await outbound.write(.text(Self.request(1, AgentEventHub.subscribeMethod, session)))
                try await outbound.write(.text(Self.request(2, AgentEventHub.subscribeMethod, other)))
                while await log.responses.count < 2 {
                    let frame = try await Self.next(&frames)
                    if let id = frame["id"]?.intValue { await log.response(id, frame) } else { await log.push(frame) }
                }
                // Live: each frame is read before the next is published. A
                // reset ends the stream, so stop there and let the checks fail.
                for seq in 1...live {
                    await hub.publish(session: session, events: [
                        AgentEventHubTests.stored(session, Int64(seq), AgentEventHubTests.notice("\(seq)")),
                    ])
                    let frame = try await Self.next(&frames)
                    await log.push(frame)
                    if frame["method"]?.stringValue == AgentEventHub.resetMethod { return }
                }
                await log.midway(await hub.subscriberCount(session: session))

                try await outbound.write(.text(Self.request(3, AgentEventHub.unsubscribeMethod, session)))
                await log.response(3, try await Self.next(&frames))
                // Nothing more for the unsubscribed session: the next frame
                // on the socket is the other session's.
                await hub.publish(session: session, events: [
                    AgentEventHubTests.stored(session, Int64(live + 1), AgentEventHubTests.notice()),
                ])
                await hub.publish(session: other, events: [
                    AgentEventHubTests.stored(other, 1, AgentEventHubTests.notice()),
                ])
                await log.push(try await Self.next(&frames))
            }
        }

        let responses = await log.responses
        for id in [1, 2] {
            let result = responses[id]?["result"]?.objectValue
            #expect(result?["mode"]?.stringValue == "snapshot", "subscribe \(id): \(String(describing: responses[id]))")
        }
        #expect(responses[3]?["result"]?.objectValue?["ok"]?.boolValue == true)
        let pushes = await log.pushes
        #expect(pushes.count == live + 1)
        #expect(!pushes.contains { $0.method == AgentEventHub.resetMethod }, "a healthy subscriber was reset")
        #expect(pushes.prefix(live).map(\.seq) == (1...live).map { Optional($0) })
        #expect(pushes.prefix(live).allSatisfy { $0.method == AgentEventHub.eventMethod && $0.session == session.uuidString })
        #expect(pushes.last?.session == other.uuidString && pushes.last?.seq == 1)
        #expect(await log.subscribersMidway == 1)
        #expect(await hub.subscriberCount(session: session) == 0)

        // The socket closed: its remaining subscription goes with it.
        var dropped = false
        for _ in 0..<200 {
            if await hub.subscriberCount(session: other) == 0 { dropped = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(dropped, "the closed socket's subscription is still registered")
        await temp.cleanUp()
        try? FileManager.default.removeItem(atPath: devRoot)
    }

    @Test("over /rpc: the subscribe answer is the main conversation's page, and get-agent-snapshot pages a subagent's thread (crow#1732)")
    func threadPagesThroughRPC() async throws {
        let temp = try AgentEventHubTests.TempStore()
        let devRoot = Self.tempDevRoot()
        let session = UUID()
        try await AgentEventHubTests.subagentHeavy(temp.store, session, subagentItems: 220)
        let router = await Self.router(
            store: temp.store, sessions: [Session(id: session, name: "one", kind: .work, agentRuntime: .sdk)],
            devRoot: devRoot)
        let hub = AgentEventHub(store: temp.store)
        let log = Log()

        try await Self.makeApp(router: router, hub: hub, devRoot: devRoot).test(.live) { client in
            try await client.finishConnecting()
            _ = try await client.ws("/rpc", configuration: Self.clientConfig) { inbound, outbound, _ in
                var frames = inbound.messages(maxSize: CrowDaemon.maxWebSocketFrameSize).makeAsyncIterator()
                try await outbound.write(.text(Self.request(1, AgentEventHub.subscribeMethod, session)))
                try await outbound.write(.text(Self.request(2, "get-agent-snapshot", session, ["thread_id": .string("task")])))
                try await outbound.write(.text(Self.request(
                    3, "get-agent-snapshot", session, ["thread_id": .string("task"), "before_ordinal": .int(100)])))
                while await log.responses.count < 3 {
                    let frame = try await Self.next(&frames)
                    if let id = frame["id"]?.intValue { await log.response(id, frame) }
                }
            }
        }

        let responses = await log.responses
        let subscribe = responses[1]?["result"]?.objectValue
        #expect(subscribe?["mode"]?.stringValue == "snapshot")
        let main = subscribe?["snapshot"]?.objectValue
        #expect(main?["thread_id"]?.stringValue == "main")
        #expect(AgentEventHubTests.itemIDs(main) == ["prompt:context", "prompt:release", "task", "reply"])
        #expect(main?["has_more_before"]?.boolValue == false)

        let newest = responses[2]?["result"]?.objectValue
        #expect(newest?["thread_id"]?.stringValue == "task")
        #expect(AgentEventHubTests.itemIDs(newest) == (21...220).map { "sub:\($0)" }, "the thread's newest 200")
        #expect(newest?["has_more_before"]?.boolValue == true)
        let older = responses[3]?["result"]?.objectValue
        #expect(older?["thread_id"]?.stringValue == "task")
        // Ordinals: the two prompts and the call take 1–3, so sub:N is N + 3.
        #expect(AgentEventHubTests.itemIDs(older) == (1...96).map { "sub:\($0)" })
        #expect(older?["has_more_before"]?.boolValue == false)
        await temp.cleanUp()
        try? FileManager.default.removeItem(atPath: devRoot)
    }

    @Test("over the Unix socket's router and POST /rpc, the stream methods answer with an error naming get-agent-events")
    func streamMethodsNeedTheWebSocket() async throws {
        let temp = try AgentEventHubTests.TempStore()
        let devRoot = Self.tempDevRoot()
        let session = UUID()
        let router = await Self.router(
            store: temp.store, sessions: [Session(id: session, name: "one", kind: .work, agentRuntime: .sdk)],
            devRoot: devRoot)

        // The Unix socket hands every request to the router.
        for method in [AgentEventHub.subscribeMethod, AgentEventHub.unsubscribeMethod] {
            let response = await router.handle(request: JSONRPCRequest(
                id: 1, method: method, params: ["session_id": .string(session.uuidString)]))
            #expect(response.result == nil)
            #expect(response.error?.message == AgentEventHub.needsWebSocket(method))
            #expect(response.error?.message.contains("get-agent-events") == true)
        }

        // POST /rpc, through its handler.
        let hub = AgentEventHub(store: temp.store)
        try await Self.makeApp(router: router, hub: hub, devRoot: devRoot).test(.live) { client in
            try await client.execute(
                uri: "/rpc", method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(string: try Self.request(1, AgentEventHub.subscribeMethod, session))
            ) { response in
                #expect(response.status == .ok)
                let decoded = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(response.body.readableBytesView))
                #expect(decoded.error?.message.contains("get-agent-events") == true)
            }
        }
        #expect(await hub.subscriberCount(session: session) == 0)
        await temp.cleanUp()
        try? FileManager.default.removeItem(atPath: devRoot)
    }
}
