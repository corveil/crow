import CrowIPC
import Foundation

/// Making a file the newer build wrote readable for the older one, without
/// losing what happened since the update.
///
/// Three versions of a file exist: `original`, from just before the update;
/// `migrated`, the same content as the new build wrote it before it did any
/// work; and `current`. What differs between the first two is the migration
/// and nothing else, so taking only that back keeps every later change.
public enum StateMerge {
    /// `current` with the migration taken back, wherever nobody changed the
    /// value since. Lists of objects with an `id` are merged by it.
    public static func undo(
        current: JSONValue?, migrated: JSONValue?, original: JSONValue?, skipping: Set<String> = []
    ) -> JSONValue? {
        if migrated == original { return current }
        if current == migrated { return original }
        if case .object(let c)? = current, case .object(let m)? = migrated, case .object(let o)? = original {
            var merged = c
            for key in Set(m.keys).union(o.keys) where !skipping.contains(key) {
                merged[key] = undo(current: c[key], migrated: m[key], original: o[key])
            }
            return .object(merged)
        }
        if let c = keyed(current), let m = keyed(migrated), let o = keyed(original) {
            var rows = c.order.compactMap { id in undo(current: c.rows[id], migrated: m.rows[id], original: o.rows[id]) }
            // Rows the migration removed.
            rows += o.order.filter { m.rows[$0] == nil && c.rows[$0] == nil }.compactMap { o.rows[$0] }
            return .array(rows)
        }
        return current
    }

    /// `original` plus the rows and keys only `current` has: the sessions
    /// started since, for a file the older build can't read otherwise.
    public static func carry(current: JSONValue, into original: JSONValue) -> JSONValue {
        guard case .object(let c) = current, case .object(var merged) = original else { return original }
        for (key, old) in merged {
            guard let new = c[key] else { continue }
            if let o = keyed(old), let n = keyed(new), case .array(let rows) = old {
                merged[key] = .array(rows + n.order.filter { o.rows[$0] == nil }.compactMap { n.rows[$0] })
            } else if case .object(let o) = old, case .object(let n) = new {
                merged[key] = .object(o.merging(n) { mine, _ in mine })
            }
        }
        return .object(merged)
    }

    private static func keyed(_ value: JSONValue?) -> (order: [String], rows: [String: JSONValue])? {
        guard case .array(let items)? = value else { return nil }
        var order: [String] = [], rows: [String: JSONValue] = [:]
        for item in items {
            guard let id = item.objectValue?["id"]?.stringValue, rows[id] == nil else { return nil }
            order.append(id)
            rows[id] = item
        }
        return (order, rows)
    }
}
