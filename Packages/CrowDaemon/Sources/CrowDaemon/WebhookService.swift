import CrowCore
import CrowEngine
import CrowPersistence
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Posts a session's last reply to a webhook when its agent finishes, and what
/// it waits for when it begins to need the operator (ADR 0054).
///
/// - **When.** Each finished turn, from `AppState.onAgentDone`: the agent's own
///   finish event, not a poll, so a quick next turn can't hide one. And each
///   new entry of the session's `needs_you`, from crowd's own state as it
///   changes (``noteChange()``).
/// - **Where.** One webhook per message, chosen by ``WebhookRoutes``.
/// - **Not to the agent.** crowd sends it. No prompt, hook output, environment
///   variable or session record mentions it, and what the webhook answers is
///   read for its status code only.
actor WebhookService {
    struct Failure: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// How a webhook's last delivery went. In memory only.
    struct Delivery: Sendable, Equatable {
        var sentAt: Date?
        var error: String?
    }

    /// One webhook stops being useful long before this.
    static let maxWebhooks = 50
    static let retryDelays: [Duration] = [.seconds(2), .seconds(10), .seconds(60)]
    /// The same reply of one session within this is one finish, heard twice.
    static let dedupWindow: TimeInterval = 2
    /// Two changes this close are one look.
    static let debounce: Duration = .milliseconds(500)
    /// crowd's first looks only set the baseline, as for push: sessions, hook
    /// states and SDK runners load over the first seconds, and none is news.
    static let settleTime: TimeInterval = 30
    /// The same for what comes from a PR, which crowd first knows after its
    /// first polls.
    static let prSettleTime: TimeInterval = 180

    private let store: WebhookStore
    private let isOn: @Sendable () -> Bool
    private let describe: @Sendable (UUID) async -> WebhookSession?
    private let sdkReply: @Sendable (UUID) async -> String?
    private let needs: @Sendable () async -> [UUID: [String: SessionNeed]]
    private let transport: any MachineHeartbeatTransport
    private let startedAt: Date
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async -> Void
    private let log: @Sendable (String) -> Void

    private var contents: WebhookStore.Contents
    private var deliveries: [String: Delivery] = [:]
    private var lastDone: [UUID: (at: Date, response: String?)] = [:]
    /// Each session's needs at the last look, by ``needKey(_:runtime:)``.
    private var seenNeeds: [UUID: Set<String>]?
    private var lookPending = false

    /// - Parameters:
    ///   - isOn: the `session.webhooks` trial flag, read at each finished turn.
    ///   - describe: what the message says of a session; nil once it is gone.
    ///   - sdkReply: an SDK session's last reply; nil for a terminal session.
    ///   - needs: what each session waits on the operator for now, by a key
    ///     that tells one need from the next (``currentNeeds(_:config:)``).
    init(
        store: WebhookStore = WebhookStore(),
        isOn: @escaping @Sendable () -> Bool,
        describe: @escaping @Sendable (UUID) async -> WebhookSession?,
        sdkReply: @escaping @Sendable (UUID) async -> String? = { _ in nil },
        needs: @escaping @Sendable () async -> [UUID: [String: SessionNeed]] = { [:] },
        transport: any MachineHeartbeatTransport = WebhookTransport(),
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.store = store
        self.isOn = isOn
        self.describe = describe
        self.sdkReply = sdkReply
        self.needs = needs
        self.transport = transport
        self.now = now
        self.sleep = sleep
        self.log = log
        startedAt = now()
        contents = store.load(log: log)
    }

    // MARK: - Webhooks and routes

    var enabled: Bool { isOn() }
    var routes: WebhookRoutes { contents.routes }

    func webhooks() -> [(webhook: Webhook, delivery: Delivery)] {
        contents.webhooks.map { ($0, deliveries[$0.name] ?? Delivery()) }
    }

    func choice(for id: UUID) async throws -> WebhookRoutes.Choice {
        guard let session = await describe(id) else { throw Failure("no session with id \(id.uuidString)") }
        return contents.routes.choice(for: session)
    }

    /// Add a webhook, or replace the one with this name. Its routes stay.
    func set(name: String, url raw: String, format: WebhookFormat?, headers: [String: String]) throws -> Webhook {
        guard WebhookRules.isValidName(name) else {
            throw Failure("name must be 1 to 40 letters, digits, - or _, and not off or inherit")
        }
        guard let url = WebhookRules.url(raw) else {
            throw Failure("url must be https:// (http:// only to this machine), with no user or password in it")
        }
        guard headers.count <= WebhookRules.maxHeaders else {
            throw Failure("at most \(WebhookRules.maxHeaders) headers")
        }
        for (header, value) in headers where !WebhookRules.isValidHeader(name: header, value: value) {
            throw Failure("header \(header.prefix(40)) can't be sent: check its name, and that its value is one line")
        }
        var next = contents
        let index = next.webhooks.firstIndex { $0.name == name }
        let webhook = Webhook(
            name: name, url: raw, format: format ?? .detected(for: url), headers: headers,
            createdAt: index.map { next.webhooks[$0].createdAt } ?? now())
        if let index {
            next.webhooks[index] = webhook
        } else {
            guard next.webhooks.count < Self.maxWebhooks else {
                throw Failure("there are \(Self.maxWebhooks) webhooks already; remove one first")
            }
            next.webhooks.append(webhook)
        }
        try commit(next)
        deliveries[name] = nil
        return webhook
    }

    /// Refused while a route names it: dropping the route would silently send
    /// those sessions to a wider webhook.
    func remove(name: String) throws {
        _ = try find(name)
        let users = contents.routes.users(of: name)
        guard users.isEmpty else {
            throw Failure("\(name) is still used by \(users.joined(separator: ", ")); route those elsewhere first")
        }
        var next = contents
        next.webhooks.removeAll { $0.name == name }
        try commit(next)
        deliveries[name] = nil
    }

    enum RouteTarget: Sendable, Equatable {
        case session(UUID)
        case repo(String)
        case workspace(UUID)
        case `default`
    }

    /// `to`: a webhook's name, `off`, or `inherit` to drop the route.
    func route(_ target: RouteTarget, to: String) async throws {
        let value: String? = to == WebhookRules.inherit ? nil : to
        if let value, value != WebhookRules.off { _ = try find(value) }
        // A session's route outlives nothing: those of deleted ones go now.
        var gone: [String] = []
        if case .session(let id) = target {
            if value != nil, await describe(id) == nil { throw Failure("no session with id \(id.uuidString)") }
            for key in contents.routes.sessions.keys {
                if let other = UUID(uuidString: key), other != id, await describe(other) == nil { gone.append(key) }
            }
        }
        // Read after the awaits: another change may have landed.
        if let value, value != WebhookRules.off { _ = try find(value) }
        var next = contents
        for key in gone { next.routes.sessions[key] = nil }
        switch target {
        case .session(let id): next.routes.sessions[id.uuidString] = value
        case .repo(let repo): next.routes.repos[repo.lowercased()] = value
        case .workspace(let id): next.routes.workspaces[id.uuidString] = value
        // Off and unset say the same thing at the end of the line.
        case .default: next.routes.default = value == WebhookRules.off ? nil : value
        }
        try commit(next)
    }

    /// Send a sample, with the flag off too: it answers "does it arrive". One
    /// try, so the answer comes while the caller waits.
    func test(name: String) async throws -> Delivery {
        let webhook = try find(name)
        let message = WebhookMessage(
            event: .test, at: now(),
            session: WebhookSession(id: UUID(), name: "webhook-test", agent: "crow"),
            response: "This is where an agent's last reply goes.")
        return await send(message, to: webhook, retrying: false)
    }

    private func find(_ name: String) throws -> Webhook {
        guard let webhook = contents.webhooks.first(where: { $0.name == name }) else {
            throw Failure("no webhook named \(name.prefix(40))")
        }
        return webhook
    }

    private func commit(_ next: WebhookStore.Contents) throws {
        try store.save(next)
        contents = next
    }

    // MARK: - A finished turn

    func sessionDone(_ id: UUID, response hookReply: String?) async {
        guard !contents.webhooks.isEmpty, isOn(), let session = await describe(id),
              let name = contents.routes.choice(for: session).webhook,
              let webhook = contents.webhooks.first(where: { $0.name == name }) else { return }
        var response = hookReply
        if response == nil { response = await sdkReply(id) }
        if response?.allSatisfy(\.isWhitespace) == true { response = nil }
        let time = now()
        lastDone = lastDone.filter { time.timeIntervalSince($0.value.at) < Self.dedupWindow }
        if let last = lastDone[id], last.response == response { return }
        lastDone[id] = (time, response)
        _ = await send(WebhookMessage(at: time, session: session, response: response), to: webhook)
    }

    // MARK: - Waiting on the operator

    /// Something may have changed (an `EventHub` `changed` frame).
    func noteChange() async {
        guard !contents.webhooks.isEmpty, isOn() else {
            // The next webhook starts from a fresh baseline.
            seenNeeds = nil
            return
        }
        guard !lookPending else { return }
        lookPending = true
        await sleep(Self.debounce)
        lookPending = false
        await look()
    }

    /// Send each session's needs that weren't there at the last look, as one
    /// message a session. One that went away and came back is new again.
    func look() async {
        let current = await needs()
        let previous = seenNeeds
        seenNeeds = current.mapValues { Set($0.keys) }
        let age = now().timeIntervalSince(startedAt)
        guard let previous, age >= Self.settleTime else { return }
        var messages: [(WebhookMessage, Webhook)] = []
        for (id, all) in current {
            let fresh = all.filter { key, need in
                previous[id]?.contains(key) != true && (age >= Self.prSettleTime || !Self.comesFromPR(need.kind))
            }.values.sorted { $0.kind.rawValue < $1.kind.rawValue }
            guard !fresh.isEmpty, let session = await describe(id),
                  let name = contents.routes.choice(for: session).webhook,
                  let webhook = contents.webhooks.first(where: { $0.name == name }) else { continue }
            messages.append((
                WebhookMessage(event: .needsYou, at: now(), session: session, response: nil, needs: fresh), webhook))
        }
        // Together, so one webhook's retries don't hold up another session's.
        await withTaskGroup(of: Void.self) { group in
            for (message, webhook) in messages {
                group.addTask { _ = await self.send(message, to: webhook) }
            }
        }
    }

    static func comesFromPR(_ kind: SessionNeedKind) -> Bool {
        switch kind {
        case .mergeAsk, .mergeBlocked, .rebaseStuck, .reviewStopped, .secondPR, .reviewFailed: true
        case .question, .approval, .plan, .attention, .runFailed, .agentExited, .release: false
        }
    }

    /// What tells a need from the next one of its kind. An SDK request has a
    /// time of its own, so a second approval right after the first counts. A
    /// terminal agent can report one request twice, a moment apart, so its time
    /// says nothing.
    static func needKey(_ need: SessionNeed, runtime: AgentRuntime) -> String {
        var parts = [need.kind.rawValue] + need.ids
        if runtime == .sdk, [.question, .approval, .plan].contains(need.kind), let since = need.since {
            parts.append(String(since.timeIntervalSince1970))
        }
        return parts.joined(separator: "|")
    }

    private func send(_ message: WebhookMessage, to webhook: Webhook, retrying: Bool = true) async -> Delivery {
        var attempt = 0
        while true {
            let error: String
            var canRetry = true
            do {
                let (status, _) = try await transport.perform(Self.request(message, to: webhook))
                if (200..<300).contains(status) { return record(Delivery(sentAt: now()), for: webhook) }
                error = (300..<400).contains(status)
                    ? "the webhook answered \(status), and Crow doesn't follow redirects"
                    : "the webhook answered \(status)"
                canRetry = status == 408 || status == 429 || status >= 500
            } catch let failure {
                // Never the error's own text for anything but a URLError: it
                // could quote the address.
                error = (failure as? URLError).map { "couldn't connect (\($0.code.rawValue))" }
                    ?? "the request couldn't be made"
                canRetry = failure is URLError
            }
            guard retrying, canRetry, attempt < Self.retryDelays.count else {
                log("[webhook] \(webhook.name): \(error)")
                return record(Delivery(sentAt: deliveries[webhook.name]?.sentAt, error: error), for: webhook)
            }
            await sleep(Self.retryDelays[attempt])
            attempt += 1
        }
    }

    /// Kept only while the webhook is the one this was sent to.
    private func record(_ delivery: Delivery, for webhook: Webhook) -> Delivery {
        if contents.webhooks.contains(webhook) { deliveries[webhook.name] = delivery }
        return delivery
    }

    static func request(_ message: WebhookMessage, to webhook: Webhook) throws -> URLRequest {
        guard let url = WebhookRules.url(webhook.url) else { throw Failure("bad address") }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = try message.body(webhook.format)
        for (name, value) in webhook.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The same for each retry, so a receiver can drop a second copy.
        request.setValue(message.id.uuidString, forHTTPHeaderField: "X-Crow-Delivery")
        return request
    }
}

/// No redirects: following one would hand the reply, and a header's token, to
/// an address the operator never entered. No cookies or cache either.
struct WebhookTransport: MachineHeartbeatTransport {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let session = URLSession(
        configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    func perform(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        try await URLSessionHeartbeatTransport(session: Self.session).perform(request)
    }
}

// MARK: - Live lookups

extension WebhookService {
    /// Every session's `needs_you`, as the sidebar has it. A snoozed session
    /// has none: it was set aside with them, and wakes for a new one.
    @MainActor
    static func currentNeeds(_ appState: AppState, config: AppConfig?) -> [UUID: [String: SessionNeed]] {
        var out: [UUID: [String: SessionNeed]] = [:]
        for session in appState.sessions {
            let needs = SessionNeeds.needs(for: session, appState: appState, config: config)
            guard SessionState.of(session, needs: needs) == .needsYou else { continue }
            out[session.id] = Dictionary(
                needs.map { (needKey($0, runtime: session.agentRuntime), $0) }, uniquingKeysWith: { first, _ in first })
        }
        return out
    }

    /// What a message says of a session, and what its route is chosen by.
    static func describe(_ id: UUID, appState: AppState, devRoot: String) async -> WebhookSession? {
        let config = ConfigStore.loadConfig(devRoot: devRoot)
        guard let (session, clone) = await MainActor.run(body: { () -> (WebhookSession, String?)? in
            guard let session = appState.sessions.first(where: { $0.id == id }) else { return nil }
            let worktree = appState.primaryWorktree(for: id)
            let links = appState.links(for: id)
            // As gateways match one: by folder, or a review by its PR's repo.
            let workspace = config.flatMap { config in
                let id = session.managerWorkspaceTag ?? SessionService.gatewayMatch(
                    worktreePath: worktree?.worktreePath, prLinks: links, devRoot: devRoot, config: config)?.workspaceID
                return config.workspaces.first { $0.id == id }
            }
            return (WebhookSession(
                id: id, name: session.name, kind: session.kind.rawValue, agent: session.agentKind.rawValue,
                workspaceID: workspace?.id, workspace: workspace?.name, ticketURL: session.ticketURL,
                prURL: links.first { $0.linkType == .pr }?.url), worktree?.repoPath)
        }) else { return nil }
        var described = session
        described.repo = clone.flatMap(StartWorkCloneScan.origin(ofClone:))?.slug
        return described
    }

    /// The last message of an SDK session's latest completed turn.
    static func reply(in snapshot: AgentSessionSnapshot) -> String? {
        guard let turn = snapshot.turns.last(where: { $0.status == .completed }) else { return nil }
        return snapshot.items.last {
            $0.item.turnID == turn.turnID && $0.item.kind == .assistantMessage
                && !($0.item.text ?? "").allSatisfy(\.isWhitespace)
        }?.item.text
    }
}
