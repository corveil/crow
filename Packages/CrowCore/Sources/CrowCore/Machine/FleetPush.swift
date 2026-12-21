import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The live-state push's pure parts (crow#1825): when it runs, the request,
/// and how an answer reads. The body is built by `FleetSnapshot` (CrowIPC);
/// the loop that sends it lives in crowd.
///
/// Corveil's side is T12 of epic #1808: `PUT {base}/api/crow/machines/{id}/sessions`
/// takes the machine's whole live set, marks a session it no longer carries
/// as ended, and refuses a body over ``maxBodyBytes`` or ``maxSessions`` (413).
/// It counts a session stale once no push has carried it for two missed
/// keep-alives and a minute, so ``keepAlive`` is part of that contract.
public enum FleetPush {
    /// The fewest seconds between two pushes to one destination. A change
    /// inside the window waits for its end, then goes out with any others.
    public static let debounce: TimeInterval = 15
    /// How often a snapshot goes out when nothing changed, so Corveil keeps
    /// reading the sessions as current. Corveil uses the same 5 minutes.
    public static let keepAlive: TimeInterval = 5 * 60
    /// Corveil refuses a larger body (413). crowd drops the content fields
    /// first to fit (`FleetSnapshot.fit`).
    public static let maxBodyBytes = 256 * 1024
    /// Corveil refuses more sessions than this in one snapshot (413).
    public static let maxSessions = 300

    /// Whether crowd pushes live state: `machines.fleet` on, and
    /// `machines.identity` on too, since Corveil takes a push only from a
    /// machine its heartbeat registered.
    public static func isOn(in config: AppConfig) -> Bool {
        ExperimentFlags.isOn(.machinesFleet, in: config) && ExperimentFlags.isOn(.machinesIdentity, in: config)
    }

    /// The push request. Pure, like `MachineHeartbeat.makeRequest`, so the URL
    /// and headers are unit-tested. `body` is the encoded snapshot, sent as
    /// is. Nil when `baseURL` is blank or not http(s), the key is blank, or
    /// `machineID` isn't a UUID.
    public static func makeRequest(baseURL: String, apiKey: String, machineID: String, body: Data) -> URLRequest? {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespaces)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty, !trimmedKey.isEmpty, UUID(uuidString: machineID) != nil else { return nil }
        let base = trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase
        guard let url = URL(string: "\(base)/api/crow/machines/\(machineID)/sessions"),
              url.scheme == "https" || url.scheme == "http", url.host != nil
        else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 15
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    /// Read an answer, as the heartbeat does. `feature_disabled` (404, or
    /// 403) means Corveil's Crows page is off for the key's org: the
    /// destination pauses. The route has no conflict, so a 409 is an ordinary
    /// rejection. A 403 without `feature_disabled` (this machine isn't
    /// registered to the key's user yet) backs off: the heartbeat registers it.
    public static func classify(status: Int, body: Data) -> MachineHeartbeatResult {
        let result = MachineHeartbeat.classify(status: status, body: body)
        if result == .conflict {
            return .rejected(status: status, message: MachineHeartbeat.errorMessage(body))
        }
        return result
    }

    /// The pause text for `crow machine show`: the heartbeat's says "machine
    /// registration", which is the other feature.
    public static let featureDisabledText = "feature_disabled: the Crows page is not enabled for this organization"
}
