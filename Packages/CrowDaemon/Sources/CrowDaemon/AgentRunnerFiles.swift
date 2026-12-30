#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import CrowEngine
import CrowIPC
import Foundation

// Where each SDK session's detached runner keeps its files (crow#1618):
// `~/.local/share/crow/rt/`, owner only.
//
//     <uuid>.sock      the runner's socket (0600); the runner creates it
//     <uuid>.json      the runner record; crowd creates it with O_EXCL
//     <uuid>.journal   events the runner sent and crowd hasn't acked
//     <uuid>.log       the runner's log: its own lines, its stdout and stderr
//     <uuid>.agent     Antigravity only: the pid and start time of its process
//     bundles/<v>/     the runner bundle each live record runs from
//
// Tests point `AgentRunnerDirectory` at a temp dir; nothing here assumes the
// live path (ADR 0012).

/// What crowd knows about one runner, written before it starts.
struct AgentRunnerRecord: Codable, Equatable, Sendable {
    var sessionID: UUID
    /// Random, per runner. The welcome must repeat it: a socket that answers
    /// with another id isn't this runner.
    var runnerID: String
    /// Nil only between the O_EXCL create and the spawn: a crowd that died in
    /// that window leaves a record whose runner is checked by its welcome.
    var pid: Int32?
    /// The process's start time (`AgentRunnerProcesses.startTime`). With the
    /// pid it tells this runner from a later process that got the same pid.
    var processStartTime: UInt64?
    /// The runner socket protocol its bundle speaks.
    var protocolVersion: Int
    /// The `bundles/` folder it runs from.
    var bundleVersion: String
    var nodeVersion: String?
    var sdkVersion: String
    var claudeVersion: String?
    /// The `codex` version a Codex runner starts (crow#1872); nil for Claude's.
    var codexVersion: String? = nil
    /// The `opencode` version an OpenCode runner starts (crow#2037).
    var opencodeVersion: String? = nil
    /// The `grok` version a Grok Build runner starts (crow#2042).
    var grokVersion: String? = nil
    /// The `agy` version an Antigravity runner starts (crow#2044).
    var antigravityVersion: String? = nil
    /// The harness the runner runs (crow#2037). Nil in a record an older crowd
    /// wrote, which ran Codex when it names a `codex` and Claude Code otherwise.
    var harness: String? = nil
    var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case runnerID = "runner_id"
        case pid
        case processStartTime = "process_start_time"
        case protocolVersion = "protocol"
        case bundleVersion = "bundle_version"
        case nodeVersion = "node_version"
        case sdkVersion = "sdk_version"
        case claudeVersion = "claude_version"
        case codexVersion = "codex_version"
        case opencodeVersion = "opencode_version"
        case grokVersion = "grok_version"
        case antigravityVersion = "antigravity_version"
        case harness
        case createdAt = "created_at"
    }

    static func newRunnerID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> AgentRunnerRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AgentRunnerRecord.self, from: data)
    }
}

enum AgentRunnerFileError: Error, LocalizedError, Equatable {
    case socketPathTooLong(path: String, limit: Int)
    case recordExists(UUID)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path, let limit):
            "The runner socket path is \(path.utf8.count) bytes; Unix sockets allow \(limit - 1) here. "
                + "Move Crow's data directory to a shorter path: \(path)"
        case .recordExists(let id):
            "A runner record for session \(id.uuidString) already exists."
        case .io(let why): why
        }
    }
}

/// The runner directory and its per-session files.
struct AgentRunnerDirectory: Sendable {
    let root: URL

    /// `~/.local/share/crow/rt`.
    static var live: AgentRunnerDirectory {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return AgentRunnerDirectory(root: home.appendingPathComponent(".local/share/crow/rt", isDirectory: true))
    }

    /// `sizeof(sockaddr_un.sun_path)`: the path and its NUL must fit.
    static var sunPathLimit: Int {
        #if os(Linux)
        108
        #else
        104
        #endif
    }

    var bundles: URL { root.appendingPathComponent("bundles", isDirectory: true) }

    func socketPath(_ session: UUID) -> String { file(session, "sock") }
    func recordPath(_ session: UUID) -> String { file(session, "json") }
    func journalPath(_ session: UUID) -> String { file(session, "journal") }
    func logPath(_ session: UUID) -> String { file(session, "log") }
    /// An Antigravity runner's: which `agy` has the conversation (crow#2044,
    /// `agent-owner.mjs`). It outlives the runner, whose next one reads it.
    func agentOwnerPath(_ session: UUID) -> String { file(session, "agent") }

    /// Named by `uuidString`, the form the runner gets as `--session` and
    /// finds in the record's `session_id`.
    private func file(_ session: UUID, _ ext: String) -> String {
        root.appendingPathComponent("\(session.uuidString).\(ext)").path
    }

    /// Create the directory (and `bundles/`) owner-only, and tighten it if it
    /// already existed looser.
    func ensure() throws {
        let fm = FileManager.default
        for dir in [root, bundles] {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            } catch {
                throw AgentRunnerFileError.io("Can't create \(dir.path): \(error.localizedDescription)")
            }
        }
    }

    /// Refuse a socket path the kernel would truncate.
    static func checkSocketPath(_ path: String) throws {
        if path.utf8.count >= sunPathLimit {
            throw AgentRunnerFileError.socketPathTooLong(path: path, limit: sunPathLimit)
        }
    }

    // MARK: Records

    /// Create the record; fails if one exists (O_EXCL), so two crowds can never
    /// start two runners for one session.
    func createRecord(_ record: AgentRunnerRecord) throws {
        let data = try record.encoded()
        let path = recordPath(record.sessionID)
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if fd < 0 {
            if errno == EEXIST { throw AgentRunnerFileError.recordExists(record.sessionID) }
            throw AgentRunnerFileError.io("Can't create \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        try Self.writeAll(fd, data, path: path)
    }

    /// Rewrite an existing record atomically (temp file, then rename).
    func replaceRecord(_ record: AgentRunnerRecord) throws {
        let data = try record.encoded()
        let path = recordPath(record.sessionID)
        let tmp = path + ".tmp"
        unlink(tmp)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AgentRunnerFileError.io("Can't write \(tmp): \(String(cString: strerror(errno)))") }
        do {
            try Self.writeAll(fd, data, path: tmp)
            close(fd)
        } catch {
            close(fd)
            unlink(tmp)
            throw error
        }
        guard rename(tmp, path) == 0 else {
            let why = String(cString: strerror(errno))
            unlink(tmp)
            throw AgentRunnerFileError.io("Can't replace \(path): \(why)")
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data, path: String) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AgentRunnerFileError.io("Can't write \(path): \(String(cString: strerror(errno)))")
                }
                offset += n
            }
        }
    }

    func readRecord(_ session: UUID) -> AgentRunnerRecord? {
        guard let data = FileManager.default.contents(atPath: recordPath(session)) else { return nil }
        return try? AgentRunnerRecord.decode(data)
    }

    /// Every `<uuid>.json` here: the record, or nil for one that doesn't parse.
    func recordFiles() -> [(session: UUID, record: AgentRunnerRecord?)] {
        sessionsWith(ext: "json").map { ($0, readRecord($0)) }
    }

    /// Sessions that have a `<uuid>.<ext>` file here.
    func sessionsWith(ext: String) -> [UUID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix("." + ext) else { return nil }
            return UUID(uuidString: String(name.dropLast(ext.count + 1)))
        }
    }

    /// Remove a runner's socket, record and journal. The log stays for
    /// diagnosis until the session itself is gone (`removeLog`). A journal
    /// whose events couldn't be stored is kept for the next try.
    func removeRunnerFiles(_ session: UUID, keepJournal: Bool = false) {
        var paths = [socketPath(session), recordPath(session), recordPath(session) + ".tmp"]
        if !keepJournal { paths.append(journalPath(session)) }
        for path in paths { unlink(path) }
    }

    func removeLog(_ session: UUID) {
        unlink(logPath(session))
        unlink(logPath(session) + ".1")
        unlink(agentOwnerPath(session))
        unlink(agentOwnerPath(session) + ".tmp")
    }

    // MARK: Logs

    static let logCapBytes: UInt64 = 5 * 1024 * 1024

    /// Rotate the log once past 5 MiB: the old one becomes `.log.1`. The runner
    /// rotates its own lines the same way while it runs.
    func rotateLogIfNeeded(_ session: UUID) {
        let path = logPath(session)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64,
              size > Self.logCapBytes else { return }
        unlink(path + ".1")
        rename(path, path + ".1")
    }

    // MARK: Journals

    /// The journal's events crowd hasn't acked, oldest first. Tolerates a torn
    /// last line (a runner killed mid-write).
    func readJournal(_ session: UUID) -> AgentRunnerJournal {
        guard let data = FileManager.default.contents(atPath: journalPath(session)) else {
            return AgentRunnerJournal(acked: 0, entries: [])
        }
        return AgentRunnerJournal.parse(data)
    }

    // MARK: Bundles

    /// The bundle folder names records still use, plus `keep`; every other
    /// folder in `bundles/` is deleted.
    func pruneBundles(keeping keep: Set<String>) {
        let fm = FileManager.default
        let named = Set(recordFiles().compactMap { $0.record?.bundleVersion }).union(keep)
        for name in (try? fm.contentsOfDirectory(atPath: bundles.path)) ?? [] where !named.contains(name) {
            try? fm.removeItem(at: bundles.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// Copy the runner bundle into `bundles/<version>/` once, and return the
    /// copied script. A runner runs from its copy, so replacing crowd's own
    /// bundle (an upgrade) never changes a script under a live runner.
    func installBundle(from bundle: AgentRuntimeBundle, version: String) throws -> String {
        let fm = FileManager.default
        let target = bundles.appendingPathComponent(version, isDirectory: true)
        let script = target.appendingPathComponent(AgentRuntimeBundle.runnerScriptName)
        if fm.fileExists(atPath: script.path) { return script.path }
        let staging = bundles.appendingPathComponent(".\(version).\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for name in [AgentRuntimeBundle.runnerScriptName, AgentRuntimeBundle.versionsName] {
                try fm.copyItem(at: bundle.directory.appendingPathComponent(name), to: staging.appendingPathComponent(name))
            }
            if rename(staging.path, target.path) != 0 {
                // Another crowd won the race; its copy is the same bytes.
                try? fm.removeItem(at: staging)
                guard fm.fileExists(atPath: script.path) else {
                    throw AgentRunnerFileError.io("Can't install the runner bundle at \(target.path)")
                }
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw AgentRunnerFileError.io("Can't copy the runner bundle: \(error.localizedDescription)")
        }
        return script.path
    }
}

/// A runner's journal as read from disk.
struct AgentRunnerJournal: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var runnerSeq: Int
        var eventID: String
        var event: JSONValue
    }

    /// The highest `runner_seq` crowd acked, as the runner recorded it.
    var acked: Int
    /// Unacked events, in order, one per seq (the newest line wins).
    var entries: [Entry]

    static func parse(_ data: Data) -> AgentRunnerJournal {
        var acked = 0
        var bySeq: [Int: Entry] = [:]
        let splitter = AgentSDKLineSplitter()
        var lines = splitter.feed(data)
        if let rest = splitter.flush() { lines.append(rest) }
        for line in lines {
            guard let object = try? JSONDecoder().decode([String: JSONValue].self, from: Data(line.utf8)) else { continue }
            if let through = object["ack"]?.intValue {
                acked = max(acked, through)
                continue
            }
            guard let seq = object["runner_seq"]?.intValue, let id = object["event_id"]?.stringValue,
                  let event = object["event"] else { continue }
            bySeq[seq] = Entry(runnerSeq: seq, eventID: id, event: event)
        }
        let entries = bySeq.values.filter { $0.runnerSeq > acked }.sorted { $0.runnerSeq < $1.runnerSeq }
        return AgentRunnerJournal(acked: acked, entries: entries)
    }
}

/// Process facts crowd checks a runner by.
enum AgentRunnerProcesses {
    /// Alive, or at least not gone (EPERM: someone else's process).
    static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Signal the runner's whole process group. It is a session leader
    /// (`setsid`), so its pgid is its pid.
    static func signalGroup(_ pid: Int32, _ signal: Int32) {
        guard pid > 1 else { return }
        _ = kill(-pid, signal)
    }

    /// The children of `pid` that lead their own process group.
    static func childGroupLeaders(of pid: Int32) -> [Int32] {
        guard pid > 0 else { return [] }
        #if os(Linux)
        var found: [Int32] = []
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? [] {
            guard let child = Int32(entry),
                  let stat = try? String(contentsOfFile: "/proc/\(child)/stat", encoding: .utf8),
                  let close = stat.lastIndex(of: ")") else { continue }
            // Fields after `comm`: state, ppid, pgrp.
            let fields = stat[stat.index(after: close)...].split(separator: " ")
            guard fields.count > 2, Int32(fields[1]) == pid, Int32(fields[2]) == child else { continue }
            found.append(child)
        }
        return found
        #else
        var children = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        return children.prefix(Int(bytes)).filter { $0 > 0 && getpgid($0) == $0 }
        #endif
    }

    /// When the process started (`ProcessFacts.startTime`, which a runtime
    /// switch reads too). Nil when the process is gone.
    static func startTime(_ pid: Int32) -> UInt64? {
        ProcessFacts.startTime(pid)
    }
}
