import CrowCore
import CrowEngine
import CrowPersistence
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Notifications for a device with Crow closed (ADR 0053). The web client's
/// banners need an open page; these go through the browser's push service to
/// the service worker (`sw.js`).
///
/// - **What.** Crow's own automation events, as `EventHub` broadcasts them, and
///   the ones the web client otherwise works out from polled state: an agent
///   waiting or done, changes requested, checks failing (``noteChange()``), and
///   new review requests.
/// - **To whom.** Every device in ``WebPushStore`` that takes the event, while
///   the notification settings let it post a banner.
/// - **No device, no work.** With none subscribed it looks at nothing.
actor WebPushService {
    struct Failure: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// How a device's last push went. In memory only.
    struct Delivery: Sendable, Equatable {
        var sentAt: Date?
        var error: String?
    }

    typealias Snapshot = @Sendable () async -> [UUID: WebPushSessionState]

    /// Two changes this close are one look.
    static let debounce: Duration = .milliseconds(500)
    /// crowd's first looks only set the baseline: sessions, hook states and SDK
    /// runners load over the first seconds, and none of that is news.
    static let settleTime: TimeInterval = 30
    /// The web client's dedup window, per key and event.
    static let dedupWindow: TimeInterval = 2
    static let maxDevices = 20
    static let retryDelays: [Duration] = [.seconds(2), .seconds(10)]
    /// How long a push service holds one for a phone that is off.
    static let timeToLive = 24 * 3600

    private let store: WebPushStore
    private let settings: @Sendable () -> NotificationSettings?
    private let snapshot: Snapshot
    private let transport: any MachineHeartbeatTransport
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async -> Void
    private let log: @Sendable (String) -> Void
    private let startedAt: Date

    private var contents: WebPushStore.Contents
    private var deliveries: [UUID: Delivery] = [:]
    private var seen: [UUID: WebPushSessionState]?
    private var lookPending = false
    private var lastSent: [String: Date] = [:]

    init(
        store: WebPushStore = WebPushStore(),
        settings: @escaping @Sendable () -> NotificationSettings?,
        snapshot: @escaping Snapshot,
        transport: any MachineHeartbeatTransport = URLSessionHeartbeatTransport(),
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.store = store
        self.settings = settings
        self.snapshot = snapshot
        self.transport = transport
        self.now = now
        self.sleep = sleep
        self.log = log
        startedAt = now()
        contents = store.load(log: log)
    }

    /// What the watched events are read from.
    @MainActor
    static func sessionStates(_ appState: AppState) -> [UUID: WebPushSessionState] {
        var out: [UUID: WebPushSessionState] = [:]
        for session in appState.sessions {
            let hook = appState.existingHookState(for: session.id)
            let waiting = hook?.pendingNotification.flatMap {
                SessionNeeds.isIdleNotice($0.notificationType) ? nil : $0
            }
            let pr = appState.prStatus[session.id]
            out[session.id] = WebPushSessionState(
                name: session.name,
                ask: waiting?.message.trimmingCharacters(in: .whitespacesAndNewlines),
                isDone: hook?.activityState == .done,
                changesRequested: pr.map { !$0.isMerged && $0.reviewStatus == .changesRequested },
                checksFailing: pr.map { !$0.isMerged && $0.checksPass == .failing })
        }
        return out
    }

    // MARK: - Devices

    /// What a browser subscribes with (`applicationServerKey`).
    func publicKey() throws -> String {
        // Saved before it is handed out: a subscription is bound to it.
        if !FileManager.default.fileExists(atPath: store.url.path) { try store.save(contents) }
        return WebPushCrypto.base64URL(try signingKey().publicKey.x963Representation)
    }

    func devices() -> [(device: WebPushDevice, delivery: Delivery)] {
        contents.devices.map { ($0, deliveries[$0.id] ?? Delivery()) }
    }

    /// Subscribe a device, or update it: the same endpoint, or `replacing`, the
    /// id it had before its push service gave it a new endpoint.
    func add(
        endpoint: String, p256dh: String, auth: String, name: String,
        events: WebPushEvents?, replacing: UUID?
    ) throws -> WebPushDevice {
        guard WebPushEndpoint.url(endpoint) != nil else {
            throw Failure("endpoint is not a known browser push service")
        }
        guard WebPushCrypto.areValid(p256dh: p256dh, auth: auth) else {
            throw Failure("p256dh and auth must be the subscription's keys")
        }
        let old = contents.devices.first { $0.endpoint == endpoint }
            ?? contents.devices.first { $0.id == replacing }
        let device = WebPushDevice(
            id: old?.id ?? UUID(), name: Self.cleanName(name), events: events ?? old?.events ?? .needsYou,
            endpoint: endpoint, p256dh: p256dh, auth: auth, createdAt: old?.createdAt ?? now())
        var next = contents
        if let index = next.devices.firstIndex(where: { $0.id == device.id }) {
            next.devices[index] = device
        } else {
            guard next.devices.count < Self.maxDevices else {
                throw Failure("\(Self.maxDevices) devices already get push; remove one first")
            }
            next.devices.append(device)
        }
        try commit(next)
        return device
    }

    func set(id: UUID, events: WebPushEvents) throws -> WebPushDevice {
        var next = contents
        guard let index = next.devices.firstIndex(where: { $0.id == id }) else { throw Self.unknown(id) }
        next.devices[index].events = events
        try commit(next)
        return next.devices[index]
    }

    func remove(id: UUID) throws {
        guard contents.devices.contains(where: { $0.id == id }) else { throw Self.unknown(id) }
        try drop(id)
    }

    /// Send a test to one device, or to all. It skips the notification
    /// settings: it answers "does push reach this phone". One try, so the
    /// answer comes while the caller waits.
    func test(id: UUID?) async throws -> [(device: WebPushDevice, delivery: Delivery)] {
        let targets = contents.devices.filter { id == nil || $0.id == id }
        if targets.isEmpty {
            throw id.map(Self.unknown) ?? Failure("no device has push on; turn it on in Settings → Notifications there")
        }
        let message = WebPushMessage(
            event: .agentWaiting, key: "test", title: "Crow", body: "Notifications work on this device.")
        await send(message, to: targets, retrying: false)
        return targets.map { ($0, deliveries[$0.id] ?? Delivery(error: "the device is no longer subscribed")) }
    }

    private static func unknown(_ id: UUID) -> Failure { Failure("no push device with id \(id.uuidString)") }

    private static func cleanName(_ raw: String) -> String {
        let name = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Browser" : String(name.prefix(60))
    }

    private func commit(_ next: WebPushStore.Contents) throws {
        try store.save(next)
        contents = next
    }

    private func drop(_ id: UUID) throws {
        var next = contents
        next.devices.removeAll { $0.id == id }
        try commit(next)
        deliveries[id] = nil
    }

    private func signingKey() throws -> P256.Signing.PrivateKey {
        try P256.Signing.PrivateKey(rawRepresentation: contents.vapidKey)
    }

    // MARK: - Events

    /// Something may have changed (an `EventHub` `changed` frame).
    func noteChange() async {
        guard !contents.devices.isEmpty else {
            // The next device starts from a fresh baseline.
            seen = nil
            return
        }
        guard !lookPending else { return }
        lookPending = true
        await sleep(Self.debounce)
        lookPending = false
        await look()
    }

    /// Compare the sessions with the last look. One seen for the first time
    /// only sets its baseline.
    func look() async {
        let current = await snapshot()
        let previous = seen
        seen = current
        guard let previous, now().timeIntervalSince(startedAt) >= Self.settleTime else { return }
        for (id, state) in current {
            guard let old = previous[id] else { continue }
            for change in WebPushSessionState.changes(from: old, to: state) {
                await notify(
                    change.event, key: id.uuidString,
                    title: "\(change.event.displayName) — \(state.name)", body: change.body)
            }
        }
    }

    func notify(_ event: NotificationEvent, key: String, title: String, body: String) async {
        let targets = contents.devices.filter { $0.events.includes(event) }
        guard !targets.isEmpty, (settings() ?? NotificationSettings()).postsBanner(for: event) else { return }
        let message = WebPushMessage(event: event, key: key, title: title, body: body)
        let time = now()
        lastSent = lastSent.filter { time.timeIntervalSince($0.value) < Self.dedupWindow }
        guard lastSent[message.tag] == nil else { return }
        lastSent[message.tag] = time
        await send(message, to: targets)
    }

    // MARK: - Sending

    private func send(_ message: WebPushMessage, to devices: [WebPushDevice], retrying: Bool = true) async {
        await withTaskGroup(of: Void.self) { group in
            for device in devices { group.addTask { await self.send(message, to: device, retrying: retrying) } }
        }
    }

    private func send(_ message: WebPushMessage, to device: WebPushDevice, retrying: Bool) async {
        var attempt = 0
        while true {
            let error: String
            var canRetry = true
            do {
                let (status, _) = try await transport.perform(request(message, to: device))
                switch status {
                case 200..<300:
                    deliveries[device.id] = Delivery(sentAt: now())
                    return
                case 404, 410:
                    // Turned off, uninstalled, or its permission revoked. Only
                    // this endpoint is gone: the device may have a newer one.
                    if contents.devices.contains(where: { $0.id == device.id && $0.endpoint == device.endpoint }) {
                        log("[push] \(device.name) is no longer subscribed; removed")
                        try? drop(device.id)
                    }
                    return
                default:
                    error = "the push service answered \(status)"
                    canRetry = status == 429 || status >= 500
                }
            } catch let failure {
                error = (failure as? URLError)?.localizedDescription ?? "the push couldn't be encrypted"
                canRetry = failure is URLError
            }
            guard retrying, canRetry, attempt < Self.retryDelays.count else {
                if contents.devices.contains(where: { $0.id == device.id }) {
                    deliveries[device.id] = Delivery(sentAt: deliveries[device.id]?.sentAt, error: error)
                }
                log("[push] \(device.name): \(error)")
                return
            }
            await sleep(Self.retryDelays[attempt])
            attempt += 1
        }
    }

    private func request(_ message: WebPushMessage, to device: WebPushDevice) throws -> URLRequest {
        guard let url = WebPushEndpoint.url(device.endpoint) else { throw WebPushCrypto.BadKeys() }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = try WebPushCrypto.encrypt(
            JSONEncoder().encode(message), p256dh: device.p256dh, auth: device.auth)
        request.setValue(
            try WebPushCrypto.authorization(endpoint: url, key: signingKey(), now: now()),
            forHTTPHeaderField: "Authorization")
        request.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(Self.timeToLive), forHTTPHeaderField: "TTL")
        request.setValue("high", forHTTPHeaderField: "Urgency")
        // While the phone is off, a newer push of the same tag replaces the held
        // one. The service sees this in the clear, so it is a digest.
        let topic = WebPushCrypto.base64URL(Data(SHA256.hash(data: Data(message.tag.utf8)))).prefix(32)
        request.setValue(String(topic), forHTTPHeaderField: "Topic")
        return request
    }
}
