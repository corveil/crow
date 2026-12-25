import CrowCore
import Foundation
import NIOCore

/// gzip for the files `StaticAssets` serves, and for nothing else. `/rpc`, the
/// config routes, `/mcp` and artifacts never pass through here: compressing a
/// reply that holds a secret beside caller-chosen text lets its size leak the
/// secret (BREACH). These files hold no secrets and echo nothing back.
enum StaticAssetGzip {
    /// Text types only. PNG and WOFF/WOFF2 are compressed already.
    private static let compressibleExtensions: Set<String> = [
        "js", "css", "html", "svg", "json", "webmanifest", "txt",
    ]

    static func isCompressible(_ name: String) -> Bool {
        compressibleExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Whether an `Accept-Encoding` value allows gzip (RFC 9110 §12.5.3). `*`
    /// counts only when gzip isn't named, and `q=0` refuses. A weight that
    /// doesn't parse refuses too: every client can read the uncompressed file.
    static func isAccepted(_ acceptEncoding: String?) -> Bool {
        guard let acceptEncoding else { return false }
        var named: Bool?
        var wildcard: Bool?
        for element in acceptEncoding.split(separator: ",") {
            let parts = element.split(separator: ";", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            let allowed = parts.dropFirst().allSatisfy(isNonZeroWeight)
            switch parts[0] {
            case "gzip", "x-gzip": named = (named ?? true) && allowed
            case "*": wildcard = (wildcard ?? true) && allowed
            default: continue
            }
        }
        return named ?? wildcard ?? false
    }

    /// `q=` and a number above 0 and at most 1. Digits and a dot only, since
    /// `Double` would also take `1e0`, `inf` and `nan`.
    private static func isNonZeroWeight(_ parameter: String) -> Bool {
        guard parameter.hasPrefix("q=") else { return false }
        let digits = parameter.dropFirst(2)
        guard digits.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              let weight = Double(digits) else { return false }
        return weight > 0 && weight <= 1
    }
}

/// The compressed bodies, so a file is compressed once per content rather than
/// once per request. Keyed by the content's hash: an edit under `--web-dir`, a
/// new skin or a new build is a new key, and no entry can be stale. Bounded by
/// bytes, dropping the least recently used, because `--web-dir` edits add keys
/// for as long as crowd runs. The whole UI is about 1.2 MB in here.
final class StaticGzipCache: @unchecked Sendable {
    static let shared = StaticGzipCache()

    private struct Entry {
        /// Nil when gzip didn't make the file smaller, so it isn't retried.
        let body: ByteBuffer?
        let cost: Int
        var lastUsed: UInt64
    }

    /// What an entry costs besides its body: the key, the struct, the slot.
    private static let entryOverhead = 256

    private let maxBytes: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private var heldBytes = 0

    init(maxBytes: Int = 8 << 20) {
        self.maxBytes = maxBytes
    }

    /// `data` gzipped, or nil when it should go out as it is. `hash` must be a
    /// hash of `data`. Two first requests for one file may both compress it;
    /// that costs milliseconds once, and holding the lock would stall every
    /// other file for as long.
    func body(for data: Data, hash: String) -> ByteBuffer? {
        if let hit = lookUp(hash) { return hit.body }
        let compressed = Gzip.compress(data).flatMap { $0.count < data.count ? ByteBuffer(bytes: $0) : nil }
        store(compressed, hash: hash)
        return compressed
    }

    /// Entries and bytes held now.
    var usage: (entries: Int, bytes: Int) {
        lock.withLock { (entries.count, heldBytes) }
    }

    private func lookUp(_ hash: String) -> Entry? {
        lock.withLock {
            clock += 1
            entries[hash]?.lastUsed = clock
            return entries[hash]
        }
    }

    private func store(_ body: ByteBuffer?, hash: String) {
        // `capacity`, not the byte count: NIO rounds allocations up.
        let cost = Self.entryOverhead + (body?.capacity ?? 0)
        guard cost <= maxBytes else { return }
        lock.withLock {
            guard entries[hash] == nil else { return }
            clock += 1
            entries[hash] = Entry(body: body, cost: cost, lastUsed: clock)
            heldBytes += cost
            while heldBytes > maxBytes, let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
                entries[oldest.key] = nil
                heldBytes -= oldest.value.cost
            }
        }
    }
}
