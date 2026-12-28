import CrowCore
import Foundation

/// Encodes `StoreData` to the bytes a `JSONEncoder` gives for the whole of it
/// (`plain(_:)`), without encoding history that hasn't changed.
///
/// `JSONStore` rewrites the whole file on every mutation. The history
/// collections below are most of its bytes and seldom change, so this keeps
/// each one's encoded text. A write encodes the store with them emptied, then
/// puts the kept text back in their place.
///
/// Every other field goes through `StoreData`'s own `encode(to:)`, so a field
/// added to `StoreData` is written with no change here. Text that isn't where
/// it is expected falls back to `plain(_:)`: a surprise from Foundation costs
/// time, never data.
///
/// "Changed" means `!=`, so every type inside a history collection needs an
/// `==` that covers each field it encodes. The synthesized one does, and
/// `StoreEncoderTests` checks every field. Sessions must not join them as they
/// are: `HarnessConversationRef`'s `==` leaves out its dates. Values `==` calls
/// equal but JSON writes differently, `-0.0` for `0.0` or a string in another
/// Unicode normalization form, keep their old text until something else in the
/// collection changes.
///
/// Not thread-safe: `JSONStore` calls it under `writeLock`.
struct StoreEncoder {
    private var analytics = History(key: "analyticsSnapshots", path: \.analyticsSnapshots)
    private var attention = History(key: "attentionSnapshots", path: \.attentionSnapshots)
    private var managerUsage = History(key: "managerUsageWeekly", path: \.managerUsageWeekly)
    private var attributions = History(key: "prAttributions", path: \.prAttributions)
    private var rounds = History(key: "prRoundHistory", path: \.prRoundHistory)
    private var warned = false

    /// How many times a history collection has been encoded. For tests.
    var historyEncodes: Int {
        analytics.encodes + attention.encodes + managerUsage.encodes + attributions.encodes + rounds.encodes
    }

    mutating func encode(_ data: StoreData) throws -> Data {
        if let spliced = try spliced(data) { return spliced }
        if !warned {
            warned = true
            CrowLog.info("[JSONStore] Encoding the whole store on every write: "
                + "its JSON isn't laid out as StoreEncoder expects")
        }
        return try Self.plain(data)
    }

    static func plain<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    /// The fast path, or nil when the JSON isn't laid out as expected.
    mutating func spliced(_ data: StoreData) throws -> Data? {
        var rest = data
        let histories = [
            try analytics.take(from: &rest),
            try attention.take(from: &rest),
            try managerUsage.take(from: &rest),
            try attributions.take(from: &rest),
            try rounds.take(from: &rest),
        ].compactMap { $0 }
        let small = try Self.plain(rest)

        var splices: [(range: Range<Data.Index>, text: Data)] = []
        for history in histories {
            guard !history.placeholder.isEmpty, !history.text.isEmpty,
                  let range = small.range(of: history.placeholder) else { return nil }
            splices.append((range, history.text))
        }
        splices.sort { $0.range.lowerBound < $1.range.lowerBound }

        var out = Data(capacity: small.count + splices.reduce(0) { $0 + $1.text.count })
        var copied = small.startIndex
        for splice in splices {
            out.append(small[copied..<splice.range.lowerBound])
            out.append(splice.text)
            copied = splice.range.upperBound
        }
        out.append(small[copied...])
        return out
    }

    /// One history collection and the text it was last encoded to.
    private struct History<Entry: Codable & Equatable> {
        let key: String
        let path: WritableKeyPath<StoreData, [String: Entry]?>
        private(set) var encodes = 0
        private var value: [String: Entry]?
        private var text = Data()
        /// The member as it is written when the collection is empty. It starts
        /// with a newline and the top level's indent. A string can't hold a raw
        /// newline and nested keys are indented further, so it occurs nowhere
        /// else in the store.
        private let placeholder: Data

        init(key: String, path: WritableKeyPath<StoreData, [String: Entry]?>) {
            self.key = key
            self.path = path
            placeholder = (try? Self.member(key, [:])) ?? Data()
        }

        /// Empties the collection in `data` and returns its text, encoded again
        /// if it changed. Nil when there is nothing to put back.
        mutating func take(from data: inout StoreData) throws -> (placeholder: Data, text: Data)? {
            guard let new = data[keyPath: path], !new.isEmpty else {
                value = nil
                text = Data()
                return nil
            }
            // An untouched collection still shares the kept one's storage, so
            // this is one pointer comparison.
            if new != value {
                text = try Self.member(key, new)
                encodes += 1
            }
            // Kept even when equal: `new` may be a copy with its own storage,
            // and holding the old one would keep both alive and make every
            // later comparison a deep one.
            value = new
            data[keyPath: path] = [:]
            return (placeholder, text)
        }

        /// `<newline>  "key" : value`, as it stands in the store's top-level
        /// object. Empty when the JSON isn't laid out that way.
        private static func member(_ key: String, _ value: [String: Entry]) throws -> Data {
            let object = try StoreEncoder.plain([key: value])
            guard object.starts(with: Data("{\n".utf8)), object.suffix(2) == Data("\n}".utf8) else { return Data() }
            return Data(object.dropFirst(1).dropLast(2))
        }
    }
}
