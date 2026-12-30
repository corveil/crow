import CrowCore
import CrowPersistence
import Crypto
import Foundation

/// One browser or Home Screen app that turned on push.
struct WebPushDevice: Codable, Sendable, Equatable {
    let id: UUID
    var name: String
    var events: WebPushEvents
    /// The address its push service gave it, and the keys to encrypt to it.
    /// Together they let anyone notify the device, so no RPC returns them.
    var endpoint: String
    var p256dh: String
    var auth: String
    var createdAt: Date
}

/// `web-push.json` in Application Support, beside `store.json`: this crowd's
/// VAPID key, and the devices subscribed to it. A subscription works only with
/// the key it was made for, so the two live and die together.
///
/// Written atomically through a temp file created 0600. One that can't be
/// decoded is logged and moved aside, and devices have to be turned on again.
struct WebPushStore: Sendable {
    static let fileName = "web-push.json"

    struct Contents: Codable, Equatable {
        /// Raw P-256 private key, base64.
        var vapidKey: Data = P256.Signing.PrivateKey().rawRepresentation
        var devices: [WebPushDevice] = []
    }

    let url: URL

    /// The live file, or a per-process scratch one under a test runner (ADR 0012).
    static var defaultURL: URL {
        if TestProcess.isRunning {
            return TestProcess.scratchDirectory("appsupport").appendingPathComponent(fileName)
        }
        return AppSupportDirectory.url.appendingPathComponent(fileName)
    }

    init(url: URL = WebPushStore.defaultURL) { self.url = url }

    func load(log: (String) -> Void) -> Contents {
        guard let data = try? Data(contentsOf: url) else { return Contents() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let contents = try? decoder.decode(Contents.self, from: data),
           (try? P256.Signing.PrivateKey(rawRepresentation: contents.vapidKey)) != nil {
            return contents
        }
        let corrupt = url.appendingPathExtension("corrupt")
        try? FileManager.default.removeItem(at: corrupt)
        try? FileManager.default.moveItem(at: url, to: corrupt)
        log("[push] \(Self.fileName) couldn't be read; push has to be turned on again on each device")
        return Contents()
    }

    func save(_ contents: Contents) throws {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(contents)
        let temp = folder.appendingPathComponent(".\(Self.fileName).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
