import CrowCore
import Foundation

/// Whether this build can read Crow's state, asked before an update or a
/// rollback lets it (ADR 0056).
///
/// It has to be asked: ``JSONStore`` starts empty on a `store.json` it can't
/// decode, and the config loader answers nil. Both are right for a damaged file
/// and wrong for a newer one.
public enum StateReadability {
    /// File name to why this build can't read it. A file that isn't there is fine.
    ///
    /// Opening the SDK event store runs its migrations, so pass a copy unless
    /// this build is meant to take the file over.
    public static func problems(store: URL, config: URL, events directory: URL) async -> [String: String] {
        var problems: [String: String] = [:]
        problems["store.json"] = problem(store) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            _ = try decoder.decode(StoreData.self, from: $0)
        }
        problems["config.json"] = problem(config) { _ = try JSONDecoder().decode(AppConfig.self, from: $0) }
        let events = AgentEventStore.deferred(directory: directory)
        if FileManager.default.fileExists(atPath: events.path) {
            do { try await events.open() } catch { problems["agent-runtime.sqlite"] = "\(error)" }
            await events.close()
        }
        return problems
    }

    private static func problem(_ url: URL, _ decode: (Data) throws -> Void) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            try decode(Data(contentsOf: url))
            return nil
        } catch let error as DecodingError {
            return describe(error)
        } catch {
            return error.localizedDescription
        }
    }

    /// Where the decoder stopped, without the value there: it may be a secret.
    private static func describe(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context) -> String {
            let keys = context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
            return keys.isEmpty ? "the file" : keys
        }
        switch error {
        case .typeMismatch(_, let context): return "\(path(context)) has another type than expected"
        case .valueNotFound(_, let context): return "\(path(context)) has no value"
        case .keyNotFound(let key, let context): return "\(key.stringValue) is missing in \(path(context))"
        case .dataCorrupted(let context): return "\(path(context)) has a value this build doesn't know"
        @unknown default: return "it can't be decoded"
        }
    }

    /// `store.json` and `config.json` as this build writes them, for
    /// ``CrowUpdate``'s merge. Nothing in place is touched.
    public static func write(store: StoreData, config: AppConfig?, to directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try StoreEncoder.plain(store).write(to: directory.appendingPathComponent("store.json"), options: .atomic)
        guard let config else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(config).write(to: directory.appendingPathComponent("config.json"), options: .atomic)
    }
}
