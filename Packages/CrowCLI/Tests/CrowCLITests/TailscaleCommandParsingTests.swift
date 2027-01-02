import ArgumentParser
import CrowIPC
import Testing
@testable import CrowCLILib

@Test func tailscaleSwitchCommandsParse() throws {
    #expect(try Tailscale.parseAsRoot(["status"]) is TailscaleStatusCommand)
    #expect(try Tailscale.parseAsRoot(["on"]) is TailscaleOn)
    #expect(try Tailscale.parseAsRoot(["off"]) is TailscaleOff)
    #expect(try TailscaleStatusCommand.parse([]).params().isEmpty)
    #expect(try TailscaleStatusCommand.parse(["--refresh"]).params() == ["refresh": .bool(true)])
    #expect(TailscaleOn.params == ["enabled": .bool(true)])
    #expect(TailscaleOff.params == ["enabled": .bool(false)])
    // There is no way to ask for a public address.
    #expect(throws: (any Error).self) { _ = try TailscaleOn.parse(["--funnel"]) }
}
