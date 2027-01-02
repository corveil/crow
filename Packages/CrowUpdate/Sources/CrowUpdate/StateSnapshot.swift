import Foundation

/// A copy of Crow's state from before an update, and putting it back.
///
/// It is taken while no `crowd` runs, so no database is open. It covers every
/// file beside `store.json`, not a list of names, so a store a later version
/// adds is covered too, plus the release records and `config.json`. Sessions'
/// worktrees, terminals and runners aren't state in this sense: they keep
/// running through all of it.
public struct StateSnapshot: Sendable {
    public let folder: URL
    public let state: StateLocation

    public init(folder: URL, state: StateLocation) {
        self.folder = folder
        self.state = state
    }

    public var before: URL { folder.appendingPathComponent("before", isDirectory: true) }
    /// Where a failed build's state goes when the old one is put back.
    public var replaced: URL { folder.appendingPathComponent("replaced", isDirectory: true) }

    static let configName = "config.json"

    /// Files in the app-support folder that hold state.
    static func names(in directory: String) -> [String] {
        let files = FileManager.default
        return ((try? files.contentsOfDirectory(atPath: directory)) ?? []).sorted().filter { name in
            var isDirectory: ObjCBool = false
            guard files.fileExists(atPath: directory + "/" + name, isDirectory: &isDirectory) else { return false }
            if isDirectory.boolValue { return name == "releases" }
            // On Linux the socket, its lock and the diagnostic log live here too.
            guard (try? files.attributesOfItem(atPath: directory + "/" + name)[.type]) as? FileAttributeType == .typeRegular
            else { return false }
            return !name.hasPrefix(".") && !name.hasSuffix(".lock") && !name.hasSuffix(".log") && !name.hasSuffix(".bak")
                && !name.hasPrefix("web-diag") && !name.hasSuffix(Self.incoming) && name != configName
        }
    }

    private static let incoming = ".crow-restoring"

    /// The bytes ``take()`` copies.
    public func size() -> Int64 {
        let files = FileManager.default
        return Self.names(in: state.appSupport).reduce(into: Int64(0)) { sum, name in
            sum += ((try? files.attributesOfItem(atPath: state.appSupport + "/" + name)[.size]) as? NSNumber)?.int64Value ?? 0
        }
    }

    /// Copies the state to `before`. A finished copy is never written again.
    public func take() throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: before.path) else { return }
        let partial = folder.appendingPathComponent("before.partial", isDirectory: true)
        try? files.removeItem(at: partial)
        try files.createDirectory(at: partial, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // SQLite makes its -shm file again.
        for name in Self.names(in: state.appSupport) where !name.hasSuffix("-shm") {
            try files.copyItem(atPath: state.appSupport + "/" + name, toPath: partial.appendingPathComponent(name).path)
        }
        if files.fileExists(atPath: state.config) {
            try files.copyItem(atPath: state.config, toPath: partial.appendingPathComponent(Self.configName).path)
        }
        try files.moveItem(at: partial, to: before)
    }

    /// Puts `before` back, and moves what it replaces to `replaced`. Cut short,
    /// it can run again.
    public func restore() throws {
        let files = FileManager.default
        guard files.fileExists(atPath: before.path) else { throw UpdateError("The snapshot in \(folder.path) is gone.") }
        try files.createDirectory(at: replaced, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Everything goes, also a file only the new build had: its write-ahead
        // log would corrupt the older database.
        for name in Self.names(in: state.appSupport) { try setAside(state.appSupport + "/" + name, as: name) }
        for name in try files.contentsOfDirectory(atPath: before.path) where name != Self.configName {
            try place(before.appendingPathComponent(name).path, at: state.appSupport + "/" + name)
        }
        let config = before.appendingPathComponent(Self.configName).path
        if files.fileExists(atPath: config) {
            if files.fileExists(atPath: state.config), !files.fileExists(atPath: replaced.appendingPathComponent(Self.configName).path) {
                try files.copyItem(atPath: state.config, toPath: replaced.appendingPathComponent(Self.configName).path)
            }
            try place(config, at: state.config)
        }
    }

    /// The first replaced copy is the failed build's. On a second run the file
    /// in place is already the restored one.
    private func setAside(_ path: String, as name: String) throws {
        let files = FileManager.default
        let target = replaced.appendingPathComponent(name).path
        if files.fileExists(atPath: target) {
            try files.removeItem(atPath: path)
        } else {
            try files.moveItem(atPath: path, toPath: target)
        }
    }

    /// Copies `source` over `target` in one step.
    func place(_ source: String, at target: String) throws {
        let files = FileManager.default
        let incoming = target + Self.incoming
        try? files.removeItem(atPath: incoming)
        try files.copyItem(atPath: source, toPath: incoming)
        var isDirectory: ObjCBool = false
        if files.fileExists(atPath: target, isDirectory: &isDirectory), isDirectory.boolValue {
            try files.removeItem(atPath: target)
        }
        guard rename(incoming, target) == 0 else {
            throw UpdateError("Couldn't replace \(target): \(String(cString: strerror(errno)))")
        }
    }
}
