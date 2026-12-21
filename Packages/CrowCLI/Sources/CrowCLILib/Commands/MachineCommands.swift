import ArgumentParser
import CrowIPC
import Foundation

// This machine's identity (crow#1821) as CLI verbs. `show` reads
// `machine-get`; `label` writes through `machine-set-label`, which is
// local-only, like the Corveil connection verbs. Settings → Integrations
// shows the same id, label and destinations.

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
        subcommands: [MachineShow.self, MachineLabel.self, MachineDispatch.self]
    )

    public init() {}
}

public struct MachineShow: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show the machine id, the label and each heartbeat destination's last result",
        discussion: """
        Prints {machine_id, label, label_source, flag, interval_seconds, \
        destinations}. label_source is host_name until crow machine label sets \
        one. destinations is empty while machines.identity is off; each entry \
        has base_url, workspaces, last_ok_at, last_attempt_at, last_error, \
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
