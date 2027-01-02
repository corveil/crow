import ArgumentParser
import CrowIPC
import Foundation

/// `crow tailscale status|on|off`: the Tailscale switch in Settings → Web
/// access (ADR 0056).
public struct Tailscale: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "tailscale",
        abstract: "Open this Crow to your other devices over Tailscale, or close it",
        discussion: """
        crowd runs `tailscale serve`, checks that the HTTPS address reaches \
        this Crow, and sets it up again when it is gone. The address is \
        private to your tailnet: Crow never turns on Tailscale Funnel.
        """,
        subcommands: [TailscaleStatusCommand.self, TailscaleOn.self, TailscaleOff.self]
    )

    public init() {}
}

/// Up to four runs of `tailscale` and a web request, maybe behind a check that
/// is under way.
private let tailscaleTimeout = 90

public struct TailscaleStatusCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the address and whether it works",
        discussion: """
        Prints {version, enabled, password_set, state, reason, message, fix, \
        url, port, port_note, shared_note, checked_at}. state is off, checking (set up, no \
        answer yet), ok (url reaches this Crow), problem (reason and message \
        say what, fix says what to run or open) or removing. port_note is set \
        when the address isn't on port 443, where your other Crows look. \
        shared_note is set when another app is on a path of the address.
        """
    )

    @Flag(name: .customLong("refresh"), help: "Check now, instead of printing the last check")
    var refresh = false

    public init() {}

    func params() -> [String: JSONValue] { refresh ? ["refresh": .bool(true)] : [:] }

    public func run() throws {
        printJSON(try rpc("tailscale-serve-get", params: params(), timeoutSeconds: tailscaleTimeout))
    }
}

public struct TailscaleOn: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "on",
        abstract: "Set up this Crow's address on your tailnet and keep it working (local-only)",
        discussion: """
        Needs a web password (`crow web-password set`). Uses HTTPS port 443, \
        or 8443, 9443 or 10443 when another app has it: a port another app \
        uses is never taken. It is for the tailnet this machine is on now; \
        on another one, crowd sets nothing up. Prints what `crow tailscale status` prints. \
        When state is problem, the switch stays on and crowd tries again \
        every 30 seconds.
        """
    )

    public init() {}

    static let params: [String: JSONValue] = ["enabled": .bool(true)]

    public func run() throws {
        printJSON(try rpc("tailscale-serve-set", params: Self.params, timeoutSeconds: tailscaleTimeout))
    }
}

public struct TailscaleOff: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "off",
        abstract: "Take this Crow's address on your tailnet away (local-only)",
        discussion: """
        Removes only the route that opens this Crow. Other apps' routes, also \
        on the same port, stay.
        """
    )

    public init() {}

    static let params: [String: JSONValue] = ["enabled": .bool(false)]

    public func run() throws {
        printJSON(try rpc("tailscale-serve-set", params: Self.params, timeoutSeconds: tailscaleTimeout))
    }
}
