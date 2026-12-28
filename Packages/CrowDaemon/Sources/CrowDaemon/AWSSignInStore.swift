import CrowCore
import CrowPersistence
import Foundation

/// `aws-sign-in.json` in Application Support (crow#2014): the AWS profiles the
/// operator added, each with the account it should reach, and the sessions
/// waiting for a sign-in, so a wait survives a crowd restart. It sits beside
/// `store.json`, where a sandboxed agent can't write. It holds no credential.
///
/// Written atomically through a temp file created 0600. One that can't be
/// decoded is logged and moved aside to `aws-sign-in.json.corrupt`.
struct AWSSignInStore: Sendable {
    static let fileName = "aws-sign-in.json"

    struct Contents: Codable, Equatable {
        var profiles: [AWSProfile] = []
        var waits: [AWSSignInWait] = []
    }

    let url: URL

    /// `~/Library/Application Support/crow/aws-sign-in.json`, or a
    /// per-process scratch file under a test runner (ADR 0012).
    static var defaultURL: URL {
        if TestProcess.isRunning {
            return TestProcess.scratchDirectory("appsupport").appendingPathComponent(fileName)
        }
        return AppSupportDirectory.url.appendingPathComponent(fileName)
    }

    init(url: URL = AWSSignInStore.defaultURL) { self.url = url }

    func load(log: (String) -> Void) -> Contents {
        guard let data = try? Data(contentsOf: url) else { return Contents() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Contents.self, from: data)
        } catch {
            let corrupt = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: corrupt)
            let kept = (try? FileManager.default.moveItem(at: url, to: corrupt)) != nil
            log("[aws-sign-in] \(Self.fileName) couldn't be read; the AWS profiles have to be added again"
                + (kept ? ". The old file is kept as \(corrupt.lastPathComponent)" : ""))
            return Contents()
        }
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
