import ArgumentParser
import CrowIPC
import Testing
@testable import CrowCLILib

// crow#1824: `crow machine dispatch …`, `crow machines list`, `crow dispatch`
// and `crow dispatch-status` parse into the params their RPCs take.

@Test func machineDispatchGroupRoutesToSubcommands() throws {
    #expect(try Machine.parseAsRoot(["dispatch", "show"]) is MachineDispatchShow)
    #expect(try Machine.parseAsRoot(["dispatch", "enable", "--workspaces", "Acme"]) is MachineDispatchEnable)
    #expect(try Machine.parseAsRoot(["dispatch", "disable"]) is MachineDispatchDisable)
    #expect(try Machine.parseAsRoot(["dispatch", "approve", "0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10"])
        is MachineDispatchApprove)
    #expect(try Machine.parseAsRoot(["dispatch", "decline", "0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10"])
        is MachineDispatchDecline)
    #expect(try Machines.parseAsRoot(["list"]) is MachinesList)
}

@Test func enableSendsOnlyWhatWasGiven() throws {
    let all = try MachineDispatchEnable.parse([
        "--workspaces", "Acme, Corveil", "--kinds", "work,review", "--agents", "codex",
        "--max-concurrent", "3", "--per-hour", "4", "--require-approval",
    ]).params()
    #expect(all == [
        "enabled": .bool(true),
        "workspaces": .array([.string("Acme"), .string("Corveil")]),
        "kinds": .array([.string("work"), .string("review")]),
        "agents": .array([.string("codex")]),
        "max_concurrent": .int(3), "per_hour": .int(4), "require_approval": .bool(true),
    ])
    // A flag left out keeps crowd's current value.
    #expect(try MachineDispatchEnable.parse(["--per-hour", "2"]).params() == ["enabled": .bool(true), "per_hour": .int(2)])
    #expect(try MachineDispatchEnable.parse(["--no-require-approval"]).params()
        == ["enabled": .bool(true), "require_approval": .bool(false)])
}

@Test func dispatchSendsTheRequest() throws {
    let params = try DispatchSend.parse([
        "--host", "Mac mini", "--workspace", "Acme", "--url", "https://github.com/acme/widgets/issues/1",
        "--mode", "Explore", "--autonomy", "full-stop", "--expires-in", "2h",
    ]).params()
    #expect(params == [
        "host": .string("Mac mini"), "workspace": .string("Acme"),
        "url": .string("https://github.com/acme/widgets/issues/1"), "mode": .string("explore"),
        "autonomy": .string("full-stop"), "expires_in": .string("2h"),
    ])
    #expect(try DispatchSend.parse(["--workspace", "Acme", "--prompt", "hi"]).params()["host"] == .string("auto"))
    #expect(try DispatchStatus.parse(["0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10"]).runID
        == "0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")
}

@Test(arguments: [
    ["--workspace", "Acme"],
    ["--workspace", "Acme", "--url", "https://github.com/a/b/issues/1", "--prompt", "both"],
    ["--workspace", "Acme", "--prompt", "x", "--mode", "deploy"],
    ["--url", "https://github.com/a/b/issues/1"],
    // An autonomy the receiver doesn't know, or one for a session that isn't work.
    ["--workspace", "Acme", "--url", "https://github.com/a/b/issues/1", "--autonomy", "fullstop"],
    ["--workspace", "Acme", "--url", "https://github.com/a/b/pull/1", "--autonomy", "full-stop"],
    ["--workspace", "Acme", "--prompt", "x", "--autonomy", "full-send"],
    // A repo goes with a prompt.
    ["--workspace", "Acme", "--url", "https://github.com/a/b/issues/1", "--repo", "a/b"],
])
func dispatchRefusesBadArguments(args: [String]) {
    #expect(throws: (any Error).self) { try DispatchSend.parse(args) }
}

@Test func aPromptWithARepoIsTicketlessWorkAndTakesAnAutonomy() throws {
    let params = try DispatchSend.parse([
        "--workspace", "Acme", "--prompt", "Fix the flaky test", "--repo", "acme/widgets", "--autonomy", "full-send",
    ]).params()
    #expect(params["repo"] == .string("acme/widgets"))
    #expect(params["autonomy"] == .string("full-send"))
}

@Test func aCompletedRunsWarningsArePrinted() {
    #expect(DispatchSend.warning(output: nil) == nil)
    #expect(DispatchSend.warning(output: ["session_id": .string("s")]) == nil)
    #expect(DispatchSend.warning(output: ["autonomy_error": .string("couldn't set Hold")])
        == "the session started without the merge setting you asked for: couldn't set Hold")
    #expect(DispatchSend.warning(output: ["start_warning": .string("its agent didn't start")])
        == "its agent didn't start")
    #expect(DispatchSend.warning(output: [
        "autonomy_error": .string("couldn't set Hold"), "start_warning": .string("its agent didn't start"),
    ]) == "the session started without the merge setting you asked for: couldn't set Hold; its agent didn't start")
}

@Test func theWaitsWarningKeepsTheSendsOwn() {
    // crow#1832: why the run wasn't pinned matters most when nothing takes it.
    var routed: [String: JSONValue] = ["warning": .string("Mini's dispatch opt-in is unknown, so the run isn't pinned")]
    DispatchSend.add(warning: "still waiting after 900 s: crow dispatch-status r1", to: &routed)
    #expect(routed["warning"] == .string(
        "Mini's dispatch opt-in is unknown, so the run isn't pinned; still waiting after 900 s: crow dispatch-status r1"))
    var bare: [String: JSONValue] = [:]
    DispatchSend.add(warning: "its agent didn't start", to: &bare)
    #expect(bare["warning"] == .string("its agent didn't start"))
}

// crow#1832: the machine picker's verbs.

@Test func machinesGroupRoutesToThePickerVerbs() throws {
    #expect(try Machines.parseAsRoot(["weight", "Mini", "prefer"]) is MachinesWeight)
    #expect(try Machines.parseAsRoot(["picks"]) is MachinesPicks)
}

@Test func machinesListSendsOnlyTheScoringFiltersGiven() throws {
    #expect(try MachinesList.parse([]).params() == [:])
    #expect(try MachinesList.parse(["--workspace", "Acme", "--agent", "codex", "--mode", "Manager"]).params() == [
        "workspace": .string("Acme"), "agent": .string("codex"), "mode": .string("manager"),
    ])
    #expect(throws: (any Error).self) { try MachinesList.parse(["--mode", "deploy"]) }
}

@Test func machinesListAsksForSessionsOnlyWithTheFlagAndNoWorkspace() throws {
    #expect(try MachinesList.parse(["--sessions"]).params() == ["sessions": .bool(true)])
    #expect(throws: (any Error).self) { try MachinesList.parse(["--sessions", "--workspace", "Acme"]) }
}

@Test func machinesWeightTakesEachWeightByItsName() throws {
    for (arg, sent) in [("prefer", "prefer"), ("Normal", "normal"), ("less", "less"), ("less-often", "less"),
                        ("manual", "manual"), ("manual-only", "manual")] {
        #expect(try MachinesWeight.parse(["Mini", arg]).params() == ["machine": .string("Mini"), "weight": .string(sent)])
    }
    #expect(throws: (any Error).self) { try MachinesWeight.parse(["Mini", "high"]) }
    #expect(throws: (any Error).self) { try MachinesWeight.parse(["Mini"]) }
}

@Test func machinesPicksTakesDaysInRange() throws {
    #expect(try MachinesPicks.parse([]).days == 7)
    #expect(try MachinesPicks.parse(["--days", "30"]).days == 30)
    for days in ["0", "366"] {
        #expect(throws: (any Error).self) { try MachinesPicks.parse(["--days", days]) }
    }
}

@Test func machinesPeersAsksAgainOnlyWithRefresh() throws {
    #expect(try Machines.parseAsRoot(["peers"]) is MachinesPeers)
    #expect(try MachinesPeers.parse([]).params().isEmpty)
    #expect(try MachinesPeers.parse(["--refresh"]).params() == ["refresh": .bool(true)])
}
