import ArgumentParser
import CrowIPC
import Foundation

// This machine's identity (crow#1821) as CLI verbs. `show` reads
// `machine-get`; `label` writes through `machine-set-label`, which is
// local-only, like the Corveil connection verbs. Settings → Integrations
// shows the same id, label and destinations. `fleet-preview` (crow#1825)
// prints the next live-state push without sending it.

// MARK: - crow machine

public struct Machine: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "machine",
        abstract: "This machine's identity: its machine id, its label and its Corveil heartbeat",
        discussion: """
        crowd mints a machine id once per install and keeps it in machine.json \
        in Application Support, checked against a hash of this machine's \
        hardware UUID on every start: a copy from another machine gets a new \
        id. The raw hardware UUID is never stored or sent. While the \
        machines.identity trial flag is on (crow flag on machines.identity), \
        crowd registers the machine with each Corveil destination of the \
        workspaces that upload session logs, with a heartbeat every 30 s, and \
        each session-log upload carries the machine id.
        """,
        subcommands: [MachineShow.self, MachineLabel.self, MachineSet.self, MachineFleetPreview.self, MachineDispatch.self]
    )

    public init() {}
}

public struct MachineShow: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show the machine id, the label and each heartbeat destination's last result",
        discussion: """
        Prints {machine_id, label, label_source, always_on, always_on_source, \
        flag, interval_seconds, destinations}. label_source is host_name until \
        crow machine label sets one. always_on is what the heartbeat says: \
        true for a machine with no battery, unless crow machine set \
        --always-on overrides it (always_on_source custom). destinations is \
        empty while machines.identity is off; each entry has base_url, \
        workspaces, last_ok_at, last_attempt_at, last_error, \
        consecutive_failures, next_attempt_at and paused (feature_disabled when \
        the organization doesn't have machine registration, conflict when \
        another member registered this id). A paused destination waits until \
        the flag or its own workspaces' config changes, or crowd restarts; a \
        feature_disabled one is also checked once an hour.
        """
    )

    public init() {}

    public func run() throws { printJSON(try rpc("machine-get")) }
}

public struct MachineLabel: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "label",
        abstract: "Name this machine in Corveil, or go back to the host name",
        discussion: """
        The label is what Corveil shows for this machine; it rides on the next \
        heartbeat. It defaults to the short host name. At most 200 bytes, with \
        no control characters. --clear (or an empty name) goes back to the host \
        name. Local-only: run it on the machine itself.
        """
    )

    @Argument(help: "The label, such as \"Mac mini (reviews)\"")
    var name: String?

    @Flag(name: .customLong("clear"), help: "Go back to the short host name")
    var clear = false

    public init() {}

    public func validate() throws {
        if clear, name != nil {
            throw ValidationError("Give a label or --clear, not both.")
        }
        if !clear, name == nil {
            throw ValidationError("Give a label, or --clear to go back to the host name.")
        }
    }

    func params() -> [String: JSONValue] {
        ["label": clear ? .null : .string(name ?? "")]
    }

    public func run() throws { printJSON(try rpc("machine-set-label", params: params())) }
}

public struct MachineSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Say whether this machine stays up, for the machine picker",
        discussion: """
        --always-on true or false overrides the rule the heartbeat follows \
        (a machine with no battery stays up); auto goes back to it. The \
        machine picker (the machines.picker trial) prefers a machine that \
        stays up over one that doesn't, whatever their load: a laptop can \
        leave in the middle of the work it is given. Prints what crow \
        machine show prints. Local-only: run it on the machine itself.
        """
    )

    @Option(name: .customLong("always-on"), help: ArgumentHelp(
        "Whether this machine stays up: true, false, or auto for the battery rule", valueName: "true|false|auto"))
    var alwaysOn: String

    public init() {}

    public func validate() throws {
        guard ["true", "false", "auto"].contains(alwaysOn.lowercased()) else {
            throw ValidationError("--always-on must be true, false or auto.")
        }
    }

    func params() -> [String: JSONValue] {
        switch alwaysOn.lowercased() {
        case "true": return ["always_on": .bool(true)]
        case "false": return ["always_on": .bool(false)]
        default: return ["always_on": .null]
        }
    }

    public func run() throws { printJSON(try rpc("machine-set", params: params())) }
}

public struct MachineFleetPreview: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "fleet-preview",
        abstract: "Print exactly what the next live-state push to Corveil would send, without sending it",
        discussion: """
        While the machines.fleet and machines.identity trial flags are on, \
        crowd pushes each Corveil destination a snapshot of its own \
        workspaces' live sessions (only workspaces with Upload session logs \
        on), the decision pages they registered and the reviews waiting on \
        you, within 15 s of a change and every 5 minutes. This prints the next \
        body for one destination as JSON: {sessions, pages, reviews}. A line \
        on stderr names the destination and says whether the flag is on; it \
        works with the flag off, so you can look first. With several \
        destinations, pick one with --destination or --workspace. \
        Local-only: run it on the machine itself.
        """
    )

    @Option(name: .customLong("destination"), help: "The destination's base URL, as in crow machine show")
    var destination: String?

    @Option(name: .customLong("workspace"), help: "Pick the destination this workspace uploads to")
    var workspace: String?

    public init() {}

    func params() -> [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if let destination { params["destination"] = .string(destination) }
        if let workspace { params["workspace"] = .string(workspace) }
        return params
    }

    public func run() throws {
        let result = try rpc("machine-fleet-preview", params: params())
        let base = result["base_url"]?.stringValue ?? "?"
        let workspaces = (result["workspaces"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", ")
        let sessions = result["session_count"]?.intValue ?? 0
        let bytes = result["bytes"]?.intValue ?? 0
        var note = "\(base) (\(workspaces)): \(sessions) session(s), \(bytes) bytes"
        if result["dropped_content"]?.boolValue == true { note += "; content fields dropped to fit" }
        if result["flag"]?.objectValue?["on"]?.boolValue != true {
            note += "; machines.fleet is off, so nothing is sent"
        }
        FileHandle.standardError.write(Data("crow: \(note)\n".utf8))
        printJSON(result["body"]?.objectValue ?? [:])
    }
}
