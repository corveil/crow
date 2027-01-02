import CrowCore
@testable import CrowUpdate
import Foundation

/// A Crow of shell scripts: two builds, a state folder and an update folder,
/// all in one temporary folder. The supervisor is the real one and starts real
/// processes.
final class FakeCrow {
    let root: URL
    let folder: UpdateFolder
    let state: StateLocation
    var timing = UpdateSupervisor.Timing()
    var stop = false

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("crow-update-\(UUID().uuidString)", isDirectory: true)
        folder = UpdateFolder(root: root.appendingPathComponent("support/update", isDirectory: true))
        state = StateLocation(
            appSupport: root.appendingPathComponent("support").path, config: root.appendingPathComponent("dev/config.json").path)
        try FileManager.default.createDirectory(atPath: state.appSupport, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dev"), withIntermediateDirectories: true)
        timing.ready = 20
        timing.probeInterval = 0.05
        timing.probesToPass = 3
        timing.probeDeadline = 2
        timing.start = 2
        timing.watch = 30
        timing.watchInterval = 0.05
        timing.watchMisses = 10
        timing.stopGrace = 5
        timing.retryRestore = 0.05
        try write("store.json", #"{"sessions":[{"id":"a","name":"first","status":"paused"}],"hookStates":{}}"#)
        try write("agent-runtime.sqlite", "events 1")
        try write("agent-runtime.sqlite-wal", "wal 1")
        try FileManager.default.createDirectory(
            atPath: state.appSupport + "/releases/records", withIntermediateDirectories: true)
        try write("releases/records/one.json", "{}")
        try #"{"oldName":"yes","workspaces":[{"id":"w","name":"W"}]}"#.write(toFile: state.config, atomically: true, encoding: .utf8)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ name: String, _ text: String) throws {
        try text.write(toFile: state.appSupport + "/" + name, atomically: true, encoding: .utf8)
    }

    func read(_ name: String) -> String? {
        try? String(contentsOfFile: name == "config.json" ? state.config : state.appSupport + "/" + name, encoding: .utf8)
    }

    func json(_ name: String) throws -> NSDictionary {
        try JSONSerialization.jsonObject(with: Data((read(name) ?? "").utf8)) as? NSDictionary ?? [:]
    }

    /// What each build did, in order.
    var events: [String] { ((try? String(contentsOf: root.appendingPathComponent("events"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

    /// Shell for the parts of `crowd` a build does.
    enum Step {
        static let migrate = #"""
        sed -i.tmp -e 's/"status":"paused"/"status":"active","snoozed":true/' "$SUPPORT/store.json"; rm -f "$SUPPORT/store.json.tmp"
        sed -i.tmp -e 's/"oldName":"yes"/"newName":"yes"/' "$CONFIG"; rm -f "$CONFIG.tmp"
        echo "events 2" > "$SUPPORT/agent-runtime.sqlite"; echo "wal 2" > "$SUPPORT/agent-runtime.sqlite-wal"
        echo "{}" > "$SUPPORT/only-in-new.json"
        mkdir -p "$UPDATE/snapshots/$CROW_UPDATE_TRIAL/migrated"
        cp "$SUPPORT/store.json" "$CONFIG" "$UPDATE/snapshots/$CROW_UPDATE_TRIAL/migrated/"
        """#
        static let ready = #"""
        mkdir -p "$UPDATE/trial"; touch "$ROOT/alive"
        printf '{"id":"%s","sha":"%s"}' "$CROW_UPDATE_TRIAL" "$SHA" > "$UPDATE/trial/report.tmp"
        mv "$UPDATE/trial/report.tmp" "$UPDATE/trial/report.json"
        """#
        static let untilCommitted = #"""
        while ! grep -qE '"phase" : "(watching|done)"' "$UPDATE/record.json"; do sleep 0.05; done
        event committed
        """#
        /// A session started after the update.
        static let work = #"""
        sed -i.tmp -e 's/"sessions":\[/"sessions":[{"id":"b","name":"second","status":"active"},/' "$SUPPORT/store.json"; rm -f "$SUPPORT/store.json.tmp"
        """#
        static let hang = #"trap '' TERM; while :; do sleep 0.1; done"#
    }

    /// - Parameters:
    ///   - trial: what it does on trial, and after it.
    ///   - plain: what it does when started without one.
    ///   - check: how it answers `--check-state`; `$2` is the folder.
    func build(_ sha: String, trial: [String] = [], plain: String = "exit 0", check: String = #"echo '{"problems":{}}' > "$2/check.json""#) throws -> StagedBuild {
        let directory = folder.builds.appendingPathComponent(sha, isDirectory: true)
        let web = directory.appendingPathComponent("CrowDaemon_CrowDaemon.bundle/web", isDirectory: true)
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        try #"{"version":"1.0","gitSha":"\#(sha)","buildDate":"2027-01-01","updateProtocol":1}"#
            .write(to: web.appendingPathComponent("version.json"), atomically: true, encoding: .utf8)
        let script = """
        #!/bin/bash
        SHA=\(sha); ROOT='\(root.path)'; SUPPORT='\(state.appSupport)'; CONFIG='\(state.config)'; UPDATE='\(folder.root.path)'
        event() { echo "$SHA $*" >> "$ROOT/events"; }
        if [ "$1" = --check-state ]; then
        \(check)
        exit 0
        fi
        rm -f "$ROOT/alive"
        if [ -z "$CROW_UPDATE_TRIAL" ]; then event plain "$@"; \(plain)
        exit 0; fi
        event trial "$@"
        \(trial.joined(separator: "\n"))
        """
        for name in ["crowd", "crow"] {
            let path = directory.appendingPathComponent(name).path
            try script.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
        return try UpdateFolder.inspect(directory.path)
    }

    /// A record as `crowd` leaves it when it hands over.
    func begin(_ kind: UpdateRecord.Kind, from: StagedBuild, to: StagedBuild, undoes: String? = nil) throws {
        let base = try BaseBinary.read(from.crowdPath) ?? { throw UpdateError("no base") }()
        try folder.save(UpdateRecord(kind: kind, phase: .stopping, from: from, to: to, base: base, state: state, undoes: undoes))
    }

    func supervise(fallback: StagedBuild) -> UpdateSupervisor.Ending {
        let alive = root.appendingPathComponent("alive").path
        return UpdateSupervisor(
            folder: folder, arguments: ["--http-port", "1"], timing: timing,
            probe: { FileManager.default.fileExists(atPath: alive) }, stopRequested: { self.stop }, log: { _ in }
        ).run(fallback: fallback)
    }
}
