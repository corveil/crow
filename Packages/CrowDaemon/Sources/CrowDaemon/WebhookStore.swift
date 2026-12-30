import CrowCore
import CrowPersistence
import Foundation

/// One place finished sessions are posted to (ADR 0054).
struct Webhook: Codable, Sendable, Equatable {
    var name: String
    /// Often a secret by itself: whoever has a Slack webhook's address can
    /// post there. No RPC returns it.
    var url: String
    var format: WebhookFormat
    /// Sent with each delivery, such as `Authorization`. Values are secret too.
    var headers: [String: String]
    var createdAt: Date
}

/// `webhooks.json` in Application Support, beside `store.json`: the webhooks
/// and the routes to them. Not in `config.json` or on the session, which
/// agents and browsers read.
///
/// Written atomically through a temp file created 0600. One that can't be
/// decoded is logged and moved aside.
struct WebhookStore: Sendable {
    static let fileName = "webhooks.json"

    struct Contents: Codable, Equatable {
        var webhooks: [Webhook] = []
        var routes = WebhookRoutes()
    }

    let url: URL

    /// The live file, or a per-process scratch one under a test runner (ADR 0012).
    static var defaultURL: URL {
        if TestProcess.isRunning {
            return TestProcess.scratchDirectory("appsupport").appendingPathComponent(fileName)
        }
        return AppSupportDirectory.url.appendingPathComponent(fileName)
    }

    init(url: URL = WebhookStore.defaultURL) { self.url = url }

    func load(log: (String) -> Void) -> Contents {
        guard let data = try? Data(contentsOf: url) else { return Contents() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let contents = try? decoder.decode(Contents.self, from: data) { return contents }
        let corrupt = url.appendingPathExtension("corrupt")
        try? FileManager.default.removeItem(at: corrupt)
        try? FileManager.default.moveItem(at: url, to: corrupt)
        log("[webhook] \(Self.fileName) couldn't be read; it was moved to \(corrupt.lastPathComponent)")
        return Contents()
    }

    func save(_ contents: Contents) throws {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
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
