import Foundation

/// A Corveil **machine key** (ADR 0057): an API key that may only list, claim,
/// complete and send its owner's own Crow sessions. crowd sends it on the
/// dispatch calls, in place of the workspace's gateway key.
///
/// It can start a session on its owner's machines, so it never goes to an
/// agent: nothing that builds an agent's environment, settings, arguments or
/// prompt reads ``WorkspaceGateway/machineKey``.
public enum CorveilMachineKey {
    /// What every machine key starts with.
    public static let prefix = "crv_machine_"
    /// The hex characters after ``prefix``.
    public static let secretLength = 48

    /// Whether `value` has a machine key's exact shape. A gateway or
    /// full-access key never does, so one pasted here by mistake is refused
    /// and never sent as a machine key.
    public static func isKey(_ value: String) -> Bool {
        guard value.hasPrefix(prefix) else { return false }
        let secret = value.utf8.dropFirst(prefix.utf8.count)
        return secret.count == secretLength && secret.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
        }
    }

    /// Whether `value` is a 1Password reference, read when the key is needed.
    public static func isReference(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("op://")
    }

    /// `value` as a Corveil org id, lowercased, or nil when it isn't one. Org
    /// names aren't unique, so an org is only ever confirmed by its id.
    public static func orgID(_ value: String) -> String? {
        UUID(uuidString: value.trimmingCharacters(in: .whitespacesAndNewlines))?.uuidString.lowercased()
    }

    /// What is wrong with a value someone wants to store, or nil. Never
    /// quotes the value: it may be another secret.
    public static func storageProblem(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "the machine key is empty" }
        guard trimmed.rangeOfCharacter(from: .newlines) == nil else {
            return "the machine key must be a single line"
        }
        if isReference(trimmed) || isKey(trimmed) { return nil }
        if trimmed.hasPrefix(prefix) {
            return "that isn't a whole machine key: \(prefix) is followed by \(secretLength) hex characters"
        }
        return "that isn't a machine key: one starts with \(prefix) (or give an op:// reference to one). "
            + "A gateway or full-access key doesn't go here"
    }
}
