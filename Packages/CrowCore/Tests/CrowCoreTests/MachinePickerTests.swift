import Foundation
import Testing
@testable import CrowCore

/// crow#1832: the scorer (a port of T3 Code's `chooseLoadBalancedEnvironment`,
/// with a 90 s freshness window), the resources sample, weights, the sampler's
/// averaging and the pick log.
@Suite("Machine picker (crow#1832)")
struct MachinePickerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let gib: Int64 = 1 << 30

    /// A fresh, complete sample: `cores` cores at `cpu`, `free` of 16 GiB free.
    private func sample(cores: Int = 8, cpu: Double = 0.5, free: Double = 0.5, age: TimeInterval = 10) -> HostResources {
        HostResources(
            cores: cores, cpuUtilization: cpu, memoryTotalBytes: 16 * gib,
            memoryAvailableBytes: Int64(Double(16 * gib) * free), sampledAt: now.addingTimeInterval(-age))
    }

    private func machine(
        _ label: String, route: MachineCandidate.Route = .local, alwaysOn: Bool = false,
        weight: MachineWeight = .normal, resources: HostResources?
    ) -> MachineCandidate {
        MachineCandidate(
            machineUID: "uid-\(label)", label: label, route: route, alwaysOn: alwaysOn, weight: weight,
            resources: resources, workspaces: ["Crow"], agentKinds: ["claude-code"])
    }

    private func pick(_ candidates: [MachineCandidate], _ request: MachinePickRequest = .init()) -> MachinePick {
        MachinePicker.pick(candidates, for: request, now: now)
    }

    // MARK: - T3's rules

    @Test func scoreIsWeightTimesCoresTimesIdleTimesFreeMemory() {
        let e = MachinePicker.evaluate(machine("a", resources: sample(cores: 8, cpu: 0.25, free: 0.5)),
                                       for: .init(), now: now)
        #expect(e.skip == nil)
        #expect(e.score == 50 * 8 * 0.75 * 0.5)
        #expect(e.cpu == 0.25)
        #expect(e.freeMemory == 0.5)
        let preferred = MachinePicker.evaluate(
            machine("a", weight: .prefer, resources: sample(cores: 8, cpu: 0.25, free: 0.5)), for: .init(), now: now)
        #expect(preferred.score == 100 * 8 * 0.75 * 0.5)
    }

    @Test func theHighestScoreWins() {
        let p = pick([
            machine("busy", resources: sample(cores: 8, cpu: 0.9)),
            machine("idle", resources: sample(cores: 8, cpu: 0.1)),
            machine("small", resources: sample(cores: 2, cpu: 0.1)),
        ])
        #expect(p.chosen?.candidate.label == "idle")
    }

    @Test func aSampleOlderThanNinetySecondsIsSkipped() {
        // 90 s is three heartbeats, not T3's 15 s: a 60 s old sample still counts.
        #expect(pick([machine("a", resources: sample(age: 60))]).chosen?.candidate.label == "a")
        #expect(pick([machine("a", resources: sample(age: 90))]).chosen?.candidate.label == "a")
        let stale = pick([machine("a", resources: sample(age: 91))])
        #expect(stale.chosen == nil)
        #expect(stale.evaluations[0].skip == .staleSample)
        #expect(stale.evaluations[0].score == nil)
    }

    @Test func aSampleMoreThanFiveSecondsInTheFutureIsSkipped() {
        #expect(pick([machine("a", resources: sample(age: -5))]).chosen != nil)
        let future = pick([machine("a", resources: sample(age: -6))])
        #expect(future.chosen == nil)
        #expect(future.evaluations[0].skip == .futureSample)
    }

    @Test func ninetyFivePercentCPUOrMoreIsSkipped() {
        #expect(pick([machine("a", resources: sample(cpu: 0.949))]).chosen != nil)
        let busy = pick([machine("a", resources: sample(cpu: 0.95))])
        #expect(busy.chosen == nil)
        #expect(busy.evaluations[0].skip == .busy)
    }

    @Test func fivePercentFreeMemoryOrLessIsSkipped() {
        #expect(pick([machine("a", resources: sample(free: 0.06))]).chosen != nil)
        let low = pick([machine("a", resources: sample(free: 0.05))])
        #expect(low.chosen == nil)
        #expect(low.evaluations[0].skip == .lowMemory)
    }

    @Test func weightZeroIsManualOnly() {
        let p = pick([machine("a", weight: .manual, resources: sample())])
        #expect(p.chosen == nil)
        #expect(p.evaluations[0].skip == .manualOnly)
        // Still scored, so the CLI can show what it would have been.
        #expect(p.evaluations[0].score == 0)
    }

    @Test func noSampleOrAnIncompleteOneIsSkipped() {
        #expect(pick([machine("a", resources: nil)]).evaluations[0].skip == .noSample)
        var noCPU = sample()
        noCPU.cpuUtilization = nil
        #expect(pick([machine("a", resources: noCPU)]).evaluations[0].skip == .noSample)
        var noCores = sample()
        noCores.cores = 0
        #expect(pick([machine("a", resources: noCores)]).evaluations[0].skip == .noSample)
        var noMemory = sample()
        noMemory.memoryTotalBytes = 0
        #expect(pick([machine("a", resources: noMemory)]).evaluations[0].skip == .noSample)
    }

    @Test func anAlwaysOnMachineBeatsOneThatIsntWhateverTheScore() {
        let p = pick([
            machine("laptop", resources: sample(cores: 16, cpu: 0.0, free: 0.9)),
            machine("mini", alwaysOn: true, weight: .less, resources: sample(cores: 2, cpu: 0.9, free: 0.1)),
        ])
        #expect(p.chosen?.candidate.label == "mini")
        // Order doesn't matter.
        let reversed = pick(p.evaluations.map(\.candidate).reversed())
        #expect(reversed.chosen?.candidate.label == "mini")
        // Between two always-on machines, the score decides again.
        let both = pick([
            machine("mini", alwaysOn: true, resources: sample(cores: 2)),
            machine("studio", alwaysOn: true, resources: sample(cores: 8)),
        ])
        #expect(both.chosen?.candidate.label == "studio")
    }

    @Test func anAlwaysOnMachineThatIsSkippedDoesntWin() {
        let p = pick([
            machine("laptop", resources: sample()),
            machine("mini", alwaysOn: true, resources: sample(cpu: 0.99)),
        ])
        #expect(p.chosen?.candidate.label == "laptop")
    }

    @Test func aTieGoesToTheFirstCandidate() {
        let p = pick([machine("here", resources: sample()), machine("there", resources: sample())])
        #expect(p.evaluations[0].score == p.evaluations[1].score)
        #expect(p.chosen?.candidate.label == "here")
        let swapped = pick([machine("there", resources: sample()), machine("here", resources: sample())])
        #expect(swapped.chosen?.candidate.label == "there")
    }

    @Test func nothingFitsSaysWhyEachWasSkipped() {
        let p = pick([machine("a", resources: sample(cpu: 0.99)), machine("b", resources: nil)])
        #expect(p.chosen == nil)
        #expect(p.noFitMessage == "No machine can take it: a (over 95% CPU), b (no load sample)")
    }

    // MARK: - What the session needs

    /// A dispatch block that takes every kind of session in Crow.
    private static let takesAll = MachineHeartbeatBody.Capabilities.Dispatch(
        enabled: true, workspaces: ["Crow"], kinds: ["manager", "work", "explore", "review"])

    /// Another machine. `dispatch: nil` is one whose opt-in Corveil doesn't report.
    private func remote(
        _ label: String = "mini", online: Bool = true, alwaysOn: Bool = false, resources: HostResources? = nil,
        dispatch: MachineHeartbeatBody.Capabilities.Dispatch? = MachinePickerTests.takesAll,
        lastSeenAt: Date? = nil
    ) -> MachineCandidate {
        MachineCandidate(
            machineUID: "uid-\(label)", label: label, route: .dispatch, online: online, alwaysOn: alwaysOn,
            resources: resources ?? sample(), workspaces: ["Crow"], agentKinds: ["claude-code"], dispatch: dispatch,
            lastSeenAt: lastSeenAt)
    }

    @Test func aMachineThatCantRunTheSessionIsSkippedAndCantBePickedByHand() {
        let request = MachinePickRequest(workspace: "crow", agent: "claude-code", mode: .manager, hasPrompt: true)
        // Workspace names match without case.
        #expect(MachinePicker.evaluate(remote(), for: request, now: now).skip == nil)
        let limit = MachinePicker.dispatchPromptMaxBytes
        let cases: [(MachineCandidate, MachinePickRequest, MachineSkip)] = [
            (remote(online: false), request, .offline),
            (remote(), .init(workspace: "Other", mode: .manager), .workspaceMissing),
            (remote(), .init(workspace: "Crow", agent: "codex", mode: .manager), .agentMissing),
            (remote(dispatch: .init(enabled: false, workspaces: [], kinds: [])), request, .dispatchOff),
            (remote(dispatch: .init(enabled: true, workspaces: ["Other"], kinds: ["manager"])), request, .dispatchOff),
            (remote(dispatch: .init(enabled: true, workspaces: ["Crow"], kinds: ["review"])), request, .dispatchOff),
            (remote(), .init(workspace: "Crow", mode: .manager, hasPrompt: false), .needsPrompt),
            // Corveil queues a first message of up to 16 KB.
            (remote(), .init(workspace: "Crow", mode: .manager, promptBytes: limit + 1), .promptTooLong),
            // A blocking reason shows before an unknown opt-in, so it isn't hidden.
            (remote(dispatch: nil), .init(workspace: "Crow", mode: .manager, hasPrompt: false), .needsPrompt),
        ]
        for (candidate, req, expected) in cases {
            let e = MachinePicker.evaluate(candidate, for: req, now: now)
            #expect(e.skip == expected)
            #expect(!e.pickable)
        }
        #expect(MachinePicker.evaluate(remote(), for: .init(workspace: "Crow", mode: .manager, promptBytes: limit),
                                       now: now).skip == nil)
        // A work session needs no first message.
        #expect(MachinePicker.evaluate(remote(), for: .init(workspace: "Crow", mode: .work, hasPrompt: false),
                                       now: now).skip == nil)
    }

    @Test func aMachineWhoseDispatchOptInIsUnknownIsLeftForAPickByHand() {
        // Corveil doesn't report another machine's opt-in. One that isn't
        // opted in never polls, so a run pinned to it would wait unclaimed:
        // Automatic doesn't choose it, however always-on, and keeps it here.
        var here = machine("laptop", resources: sample(cpu: 0.1))
        here.isThisMachine = true
        let request = MachinePickRequest(workspace: "Crow", mode: .manager, hasPrompt: true)
        let mini = remote(alwaysOn: true, resources: sample(cpu: 0.9), dispatch: nil)
        let p = MachinePicker.pick([here, mini], for: request, now: now)
        #expect(p.chosen?.candidate.label == "laptop")
        #expect(p.evaluations[1].skip == .dispatchUnconfirmed)
        #expect(p.evaluations[1].score != nil)
        // Still yours to pick.
        #expect(p.evaluations[1].pickable)
        // It was passed over for that alone: dispatch leaves such a run to
        // Corveil rather than pinning it to the laptop.
        #expect(p.unconfirmedBest?.candidate.label == "mini")
        #expect(p.leftToCorveil)
        // One that would lose anyway changes nothing.
        let behind = MachinePicker.pick([here, remote(resources: sample(cpu: 0.9), dispatch: nil)], for: request, now: now)
        #expect(behind.chosen?.candidate.label == "laptop")
        #expect(behind.unconfirmedBest == nil)
        #expect(!behind.leftToCorveil)
        // Confirmed, the always-on Mini wins as before.
        #expect(MachinePicker.pick([here, remote(alwaysOn: true, resources: sample(cpu: 0.9))], for: request, now: now)
            .chosen?.candidate.label == "mini")

        // With only unconfirmed machines left, nothing is chosen, and dispatch
        // leaves the run to Corveil's routing rather than pinning it.
        var busyHere = here
        busyHere.resources = sample(cpu: 0.99)
        let none = MachinePicker.pick([busyHere, mini], for: request, now: now)
        #expect(none.chosen == nil)
        #expect(none.leftToCorveil)
        #expect(none.noFitMessage == "No machine can take it: laptop (over 95% CPU), mini (dispatch not confirmed)")
        // Not when every machine has a reason of its own.
        #expect(!MachinePicker.pick([busyHere, remote(online: false, dispatch: nil)], for: request, now: now)
            .leftToCorveil)
        // Manual only is shown before an unknown opt-in: it is yours.
        var manual = mini
        manual.weight = .manual
        #expect(MachinePicker.evaluate(manual, for: request, now: now).skip == .manualOnly)
    }

    @Test func automaticDoesntKeepItHereForAnAgentThatIsntInstalledHere() {
        // create-manager would start its default agent instead, so this
        // machine isn't Automatic's for an agent it lacks.
        let here = machine("laptop", resources: sample(cpu: 0.1))
        var mini = remote(resources: sample(cpu: 0.6))
        mini.agentKinds = ["cursor"]
        let cursor = MachinePickRequest(workspace: "Crow", agent: "cursor", mode: .manager)
        let p = pick([here, mini], cursor)
        #expect(p.evaluations[0].skip == .agentMissing)
        #expect(p.evaluations[0].pickable)  // By hand, still yours.
        #expect(p.chosen?.candidate.label == "mini")
        #expect(pick([here], cursor).chosen == nil)
        // An agent installed here: it wins on load as before.
        #expect(pick([here, mini], .init(workspace: "Crow", agent: "claude-code", mode: .manager))
            .chosen?.candidate.label == "laptop")
    }

    @Test func thisMachineIsntPickedForARunItsOwnPolicyWouldRefuse() {
        // This machine is idle and takes dispatch, but its policy would refuse
        // the run (crowd asks it: here, the session.autonomy trial is off).
        var here = remote("laptop", resources: sample(cpu: 0.0))
        here.isThisMachine = true
        let reason = "it asks for Full send, but the session.autonomy trial is off on this machine"
        here.dispatchRefusal = reason
        let mini = remote(resources: sample(cpu: 0.6))
        let request = MachinePickRequest(workspace: "Crow", mode: .work)
        let p = pick([here, mini], request)
        #expect(p.evaluations[0].skip == .refusedHere)
        #expect(!p.evaluations[0].pickable)
        #expect(p.evaluations[0].reason == reason)
        #expect(p.chosen?.candidate.label == "mini")
        // Nowhere else to go: the message gives the policy's own words.
        let alone = pick([here], request)
        #expect(alone.chosen == nil)
        #expect(alone.noFitMessage == "No machine can take it: laptop (\(reason))")
        // A blocking reason it can see itself still shows first.
        #expect(MachinePicker.evaluate(here, for: .init(workspace: "Other", mode: .work), now: now).skip
            == .workspaceMissing)
        // Without a refusal, it wins on load as before.
        here.dispatchRefusal = nil
        #expect(pick([here, mini], request).chosen?.candidate.label == "laptop")
    }

    @Test func anUnconfirmedMachineWithNoSampleMightRankFirst() {
        // Its own machines.picker is off (or it runs an older Crow), so it
        // sends no load; Corveil doesn't report its opt-in either.
        var here = machine("laptop", resources: sample(cpu: 0.9))
        here.isThisMachine = true
        let request = MachinePickRequest(workspace: "Crow", mode: .work)
        var silent = remote(alwaysOn: true, dispatch: nil)
        silent.resources = nil
        let p = MachinePicker.pick([here, silent], for: request, now: now)
        #expect(p.chosen?.candidate.label == "laptop")
        // The missing sample is what's shown; the unknown opt-in is still known.
        #expect(p.evaluations[1].skip == .noSample)
        #expect(p.evaluations[1].dispatchUnconfirmed)
        #expect(p.evaluations[1].pickable)
        // Its rank can't be known, so dispatch mustn't pin the run past it.
        #expect(p.unconfirmedBest?.candidate.label == "mini")
        #expect(p.leftToCorveil)
        // Nothing else fits: still left to Corveil, not refused.
        var busy = here
        busy.resources = sample(cpu: 0.99)
        #expect(MachinePicker.pick([busy, silent], for: request, now: now).leftToCorveil)
        // A stale sample is the same.
        var stale = silent
        stale.resources = sample(age: 600)
        let old = MachinePicker.pick([here, stale], for: request, now: now)
        #expect(old.evaluations[1].skip == .staleSample)
        #expect(old.leftToCorveil)

        // An always-on pick beats one that isn't, whatever its score.
        var stays = here
        stays.alwaysOn = true
        silent.alwaysOn = false
        #expect(!MachinePicker.pick([stays, silent], for: request, now: now).leftToCorveil)
        // Manual only, or confirmed, it isn't in question.
        var manual = silent
        manual.weight = .manual
        #expect(!MachinePicker.pick([here, manual], for: request, now: now).leftToCorveil)
        var confirmed = silent
        confirmed.dispatch = Self.takesAll
        #expect(!MachinePicker.pick([here, confirmed], for: request, now: now).leftToCorveil)
        #expect(!MachinePicker.evaluate(confirmed, for: request, now: now).dispatchUnconfirmed)
    }

    @Test func anotherMachinesClockRunningAheadIsReadByCorveilsReceipt() {
        // Its sample is stamped a minute ahead; Corveil got it 10 s ago.
        let ahead = sample(age: -60)
        #expect(MachinePicker.evaluate(remote(resources: ahead), for: .init(), now: now).skip == .futureSample)
        let read = MachinePicker.evaluate(
            remote(resources: ahead, lastSeenAt: now.addingTimeInterval(-10)), for: .init(), now: now)
        #expect(read.skip == nil)
        #expect(read.score != nil)
        // An old sample stays old, however recent the heartbeat.
        let stale = MachinePicker.evaluate(
            remote(resources: sample(age: 200), lastSeenAt: now.addingTimeInterval(-10)), for: .init(), now: now)
        #expect(stale.skip == .staleSample)
    }

    @Test func thisMachineStartingLocallyIsCheckedOnlyForLoadAndWeight() {
        var here = remote("here", online: false, dispatch: .init(enabled: false, workspaces: [], kinds: []))
        here.route = .local
        here.isThisMachine = true
        let e = MachinePicker.evaluate(here, for: .init(workspace: "Other", mode: .manager, hasPrompt: false), now: now)
        #expect(e.skip == nil)
        // Busy, it is passed over by Automatic but can still be picked by hand.
        here.resources = sample(cpu: 0.99)
        let busy = MachinePicker.evaluate(here, for: .init(), now: now)
        #expect(busy.skip == .busy)
        #expect(busy.pickable)
        // Not so through dispatch.
        here.route = .dispatch
        #expect(!MachinePicker.evaluate(here, for: .init(), now: now).pickable)
    }

    @Test func automaticNeverSendsATicketlessSessionToAnotherMachine() {
        // crow#1941: whether another machine can start one (threads.children,
        // the SDK runtime for work, the repo tracked) isn't advertised.
        var here = machine("laptop", resources: sample(cpu: 0.6))
        here.isThisMachine = true
        let request = MachinePickRequest(
            workspace: "Crow", agent: "claude-code", mode: .work, hasPrompt: true, promptBytes: 40, ticketless: true)
        // An idle, always-on, confirmed Mini would win anything else.
        let mini = remote(alwaysOn: true, resources: sample(cpu: 0.0))
        let p = MachinePicker.pick([here, mini], for: request, now: now)
        #expect(p.chosen?.candidate.label == "laptop")
        #expect(p.evaluations[1].skip == .ticketlessUnconfirmed)
        #expect(p.evaluations[1].score != nil)
        // Still yours to pick.
        #expect(p.evaluations[1].pickable)
        // Not a machine that might have ranked first: Automatic wouldn't send
        // it there whatever its opt-in or sample.
        #expect(p.unconfirmedBest == nil)
        let unknown = MachinePicker.pick(
            [here, remote(alwaysOn: true, resources: HostResources(
                cores: nil, cpuUtilization: nil, memoryTotalBytes: nil, memoryAvailableBytes: nil, sampledAt: nil),
                dispatch: nil)],
            for: request, now: now)
        #expect(unknown.evaluations[1].skip == .ticketlessUnconfirmed)
        #expect(unknown.evaluations[1].dispatchUnconfirmed)
        #expect(unknown.unconfirmedBest == nil)
        // What rules a machine out still shows first, and still blocks a pick by hand.
        let busy = MachinePicker.evaluate(remote(resources: sample(cpu: 0.99)), for: request, now: now)
        #expect(busy.skip == .busy)
        #expect(!busy.pickable)
        #expect(MachinePicker.evaluate(remote(online: false), for: request, now: now).skip == .offline)
        // This machine starts it itself: unaffected.
        #expect(p.evaluations[0].skip == nil)
        // Without `ticketless`, a work session goes to the Mini as before.
        var plain = request
        plain.ticketless = false
        #expect(MachinePicker.pick([here, mini], for: plain, now: now).chosen?.candidate.label == "mini")
    }

    @Test func onlyTheSampleWeightAndOptInReasonsLeaveAMachinePickableByHand() {
        let byHand: Set<MachineSkip> = [
            .manualOnly, .ticketlessUnconfirmed, .dispatchUnconfirmed, .noSample, .staleSample, .futureSample,
        ]
        for skip in MachineSkip.allCases {
            #expect(skip.blocksManualPick == !byHand.contains(skip))
            #expect(!skip.text.isEmpty)
        }
        // Another machine's CPU wins over Manual only: busy, it can't be picked by hand either.
        let e = MachinePicker.evaluate(machine("a", route: .dispatch, weight: .manual, resources: sample(cpu: 0.99)),
                                       for: .init(), now: now)
        #expect(e.skip == .busy)
        #expect(!e.pickable)
    }

    // MARK: - Weights

    @Test func weightsAreT3sFourSteps() {
        #expect(MachineWeight.allCases.map(\.value) == [100, 50, 25, 0])
        #expect(MachineWeight.allCases.map(\.label) == ["Prefer", "Normal", "Less often", "Manual only"])
        #expect(MachineWeight(argument: "PREFER") == .prefer)
        #expect(MachineWeight(argument: "less-often") == .less)
        #expect(MachineWeight(argument: "Manual only") == .manual)
        #expect(MachineWeight(argument: "sometimes") == nil)
    }

    @Test func theRecordKeepsWeightsAndTheAlwaysOnOverrideAndToleratesJunk() throws {
        var record = MachineIdentityRecord(machineID: "11111111-2222-4333-8444-555555555555", hw: "h")
        #expect(record.weight(for: "ANY") == .normal)
        record.alwaysOn = true
        record.weights = ["aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee": .prefer]
        let data = try JSONEncoder().encode(record)
        let back = try JSONDecoder().decode(MachineIdentityRecord.self, from: data)
        #expect(back == record)
        #expect(back.weight(for: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE") == .prefer)

        let junk = #"{"machine_id":"11111111-2222-4333-8444-555555555555","hw":"h","always_on":"yes","#
            + #""weights":{"a":"prefer","b":"sometimes"}}"#
        let tolerant = try JSONDecoder().decode(MachineIdentityRecord.self, from: Data(junk.utf8))
        #expect(tolerant.alwaysOn == nil)
        #expect(tolerant.weights == ["a": .prefer])
        let notAMap = #"{"machine_id":"11111111-2222-4333-8444-555555555555","hw":"h","weights":[1]}"#
        #expect(try JSONDecoder().decode(MachineIdentityRecord.self, from: Data(notAMap.utf8)).weights == nil)
        // Neither is written while unset, so an old machine.json reads the same.
        let plain = try JSONEncoder().encode(MachineIdentityRecord(machineID: "x", hw: "h"))
        let text = String(decoding: plain, as: UTF8.self)
        #expect(!text.contains("always_on") && !text.contains("weights"))
    }

    // MARK: - The resources sample

    @Test func theHeartbeatCarriesResourcesOnlyWhenSet() throws {
        let caps = MachineHeartbeatBody.Capabilities(workspaces: ["Crow"], agentKinds: ["claude-code"])
        var body = MachineHeartbeatBody(label: "l", os: "o", arch: "a", crowVersion: "v", alwaysOn: true,
                                        capabilities: caps)
        let off = try #require(MachineHeartbeat.makeRequest(
            baseURL: "https://c.example", apiKey: "k", machineID: "11111111-2222-4333-8444-555555555555", body: body))
        let offJSON = try #require(JSONSerialization.jsonObject(with: off.httpBody ?? Data()) as? [String: Any])
        #expect(offJSON["resources"] == nil)

        body.resources = HostResources(cores: 10, cpuUtilization: 0.25, memoryTotalBytes: 16 * gib,
                                       memoryAvailableBytes: 4 * gib, sampledAt: now)
        let on = try #require(MachineHeartbeat.makeRequest(
            baseURL: "https://c.example", apiKey: "k", machineID: "11111111-2222-4333-8444-555555555555", body: body))
        let json = try #require(JSONSerialization.jsonObject(with: on.httpBody ?? Data()) as? [String: Any])
        let r = try #require(json["resources"] as? [String: Any])
        #expect(r["cores"] as? Int == 10)
        #expect(r["cpu_utilization"] as? Double == 0.25)
        #expect((r["memory_total_bytes"] as? NSNumber)?.int64Value == 16 * gib)
        #expect((r["memory_available_bytes"] as? NSNumber)?.int64Value == 4 * gib)
        #expect(r["sampled_at"] as? String == "2027-01-15T08:00:00Z")
        // Read back the way Corveil's list returns it.
        #expect(HostResources.parse(r) == body.resources)
    }

    @Test func aSampleOutsideCorveilsLimitsIsKeptInsideThem() {
        let bad = HostResources(cores: 0, cpuUtilization: 1.4, memoryTotalBytes: 8 * gib,
                                memoryAvailableBytes: 9 * gib, sampledAt: now)
        let fixed = bad.clampedForCorveil()
        #expect(fixed.cores == nil)
        #expect(fixed.cpuUtilization == 1)
        #expect(fixed.memoryAvailableBytes == 8 * gib)
        #expect(HostResources(cores: 8, cpuUtilization: .nan, memoryTotalBytes: -1, memoryAvailableBytes: nil,
                              sampledAt: nil).clampedForCorveil()
            == HostResources(cores: 8, cpuUtilization: nil, memoryTotalBytes: nil, memoryAvailableBytes: nil,
                             sampledAt: nil))
        // The heartbeat normalizes it.
        let body = MachineHeartbeatBody(label: "l", os: "o", arch: "a", crowVersion: "v", alwaysOn: false,
                                        capabilities: .init(workspaces: [], agentKinds: []), resources: bad)
        #expect(MachineHeartbeat.normalized(body).resources == fixed)
    }

    @Test func corveilsTimesReadWithAnyFraction() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func near(_ raw: String, _ offset: TimeInterval) -> Bool {
            guard let d = MachinePicker.parseDate(raw) else { return false }
            return abs(d.timeIntervalSince(base) - offset) < 0.0005
        }
        #expect(MachinePicker.parseDate("2027-01-15T08:00:00Z") == base)
        #expect(near("2027-01-15T08:00:00.5Z", 0.5))
        #expect(near("2027-01-15T08:00:00.123456789Z", 0.123))
        #expect(near("2027-01-15T09:00:00.250+01:00", 0.25))
        #expect(MachinePicker.parseDate("yesterday") == nil)
        #expect(HostResources.parse(["cores": true, "sampled_at": "nope"]) ==
            HostResources(cores: nil, cpuUtilization: nil, memoryTotalBytes: nil, memoryAvailableBytes: nil,
                          sampledAt: nil))
        #expect(HostResources.parse(NSNull()) == nil)
    }

    @Test func anIdleMachinesZeroAndASingleCoreReadAsNumbersNotBooleans() throws {
        // As Corveil writes them: Go marshals a float64 0 as `0`.
        let text = #"{"cores":1,"cpu_utilization":0,"memory_total_bytes":100,"memory_available_bytes":1,"#
            + #""sampled_at":"2027-01-15T08:00:00Z"}"#
        let r = try #require(HostResources.parse(try JSONSerialization.jsonObject(with: Data(text.utf8))))
        #expect(r.cores == 1)
        #expect(r.cpuUtilization == 0)
        #expect(r.memoryAvailableBytes == 1)
        let full = try JSONSerialization.jsonObject(with: Data(#"{"cpu_utilization":1}"#.utf8))
        #expect(HostResources.parse(full)?.cpuUtilization == 1)
        let flags = try JSONSerialization.jsonObject(with: Data(#"{"cores":true,"cpu_utilization":false}"#.utf8))
        #expect(HostResources.parse(flags)?.cores == nil)
        #expect(HostResources.parse(flags)?.cpuUtilization == nil)
    }

    // MARK: - The sampler

    @Test func procStatCountsIdleAndIowaitAsIdleAndLeavesGuestOut() {
        let text = "cpu  100 20 30 400 50 6 4 10 7 3\ncpu0 1 2 3 4\nintr 1"
        // busy = user + nice + system + irq + softirq + steal = 170; total adds idle + iowait.
        #expect(HostResourceParsing.procStat(text) == CPUTicks(busy: 170, total: 620))
        #expect(HostResourceParsing.procStat("cpu  1 2 3\n") == nil)
        #expect(HostResourceParsing.procStat("intr 1\n") == nil)
    }

    @Test func meminfoReadsMemAvailableOrFallsBackToFreeBuffersAndCached() {
        let modern = "MemTotal:       16384000 kB\nMemFree:         1000000 kB\nMemAvailable:    8192000 kB\n"
        #expect(HostResourceParsing.meminfo(modern) == MemoryReading(total: 16_384_000 * 1024, available: 8_192_000 * 1024))
        let old = "MemTotal: 1000 kB\nMemFree: 100 kB\nBuffers: 50 kB\nCached: 200 kB\n"
        #expect(HostResourceParsing.meminfo(old) == MemoryReading(total: 1000 * 1024, available: 350 * 1024))
        #expect(HostResourceParsing.meminfo("MemFree: 1 kB\n") == nil)
    }

    @Test func macOSAvailableMemoryCountsEachPageOnce() {
        // A real reading from a 64 GB Mac (16 KB pages). Its 15,230
        // speculative pages are inside free_count and inside
        // external_page_count: active + inactive + speculative was 3,438,849
        // pages, and so was external + internal.
        let page: UInt64 = 16384
        let total: UInt64 = 4_194_304 * page
        let available = HostResourceParsing.darwinAvailable(
            freeCount: 111_720, speculativeCount: 15_230, externalPageCount: 1_628_482, pageSize: page, total: total)
        #expect(available == (111_720 - 15_230 + 1_628_482) * page)
        // Adding the speculative pages to free_count + external, as the first
        // version did, counted them three times.
        #expect(available < (111_720 + 15_230 + 1_628_482) * page)
        // Counters read a moment apart can disagree: never below zero empty pages.
        #expect(HostResourceParsing.darwinAvailable(
            freeCount: 10, speculativeCount: 12, externalPageCount: 100, pageSize: page, total: total) == 100 * page)
        // Never over the total, and no overflow.
        #expect(HostResourceParsing.darwinAvailable(
            freeCount: 5_000_000, speculativeCount: 0, externalPageCount: 0, pageSize: page, total: total) == total)
        #expect(HostResourceParsing.darwinAvailable(
            freeCount: .max / 2, speculativeCount: 0, externalPageCount: 0, pageSize: page, total: total) == total)
    }

    @Test func utilizationIsTheBusyShareBetweenTwoReadings() {
        let a = CPUTicks(busy: 100, total: 1000)
        #expect(HostResourceParsing.utilization(from: a, to: CPUTicks(busy: 400, total: 2000)) == 0.3)
        #expect(HostResourceParsing.utilization(from: a, to: a) == nil)
        #expect(HostResourceParsing.utilization(from: a, to: CPUTicks(busy: 50, total: 2000)) == nil)
    }

    /// A sampler over scripted readings, on a clock the test moves.
    private final class Script: @unchecked Sendable {
        var clock: Date
        var busy: UInt64 = 0
        var total: UInt64 = 0
        var pauses: [TimeInterval] = []
        /// Ticks added per second: `busyRate` of `rate` are busy.
        var rate: UInt64 = 400
        var busyRate: UInt64 = 100
        init(_ start: Date) { clock = start }

        func advance(_ seconds: TimeInterval) {
            clock = clock.addingTimeInterval(seconds)
            total += UInt64(Double(rate) * seconds)
            busy += UInt64(Double(busyRate) * seconds)
        }

        func sampler() -> HostResourceSampler {
            HostResourceSampler(
                cores: { 8 },
                ticks: { CPUTicks(busy: self.busy, total: self.total) },
                memory: { MemoryReading(total: 100, available: 40) },
                now: { self.clock },
                pause: { self.pauses.append($0); self.advance($0) })
        }
    }

    @Test func theFirstSampleReadsTwiceAShortWaitApart() {
        let script = Script(now)
        let s = script.sampler().sample()
        #expect(script.pauses == [HostResourceSampler.shortWait])
        #expect(s.cpuUtilization == 0.25)
        #expect(s.cores == 8)
        #expect(s.memoryTotalBytes == 100 && s.memoryAvailableBytes == 40)
        #expect(s.sampledAt == now.addingTimeInterval(HostResourceSampler.shortWait))
    }

    @Test func eachSampleAveragesOverAboutTheLastMinute() {
        let script = Script(now)
        let sampler = script.sampler()
        sampler.prime()
        script.busyRate = script.rate  // flat out for the first 30 s
        script.advance(30)
        let first = sampler.sample()
        // Nothing a minute old yet: the average runs from the primed reading.
        #expect(first.cpuUtilization == 1)
        #expect(script.pauses.isEmpty)

        script.busyRate = 0  // idle from here on
        script.advance(30)
        // The primed reading is now 60 s old: half busy, half idle.
        #expect(sampler.sample().cpuUtilization == 0.5)
        script.advance(30)
        // The newest reading at least 60 s old is the 30 s one: all idle since.
        #expect(sampler.sample().cpuUtilization == 0)
        #expect(script.pauses.isEmpty)
    }

    @Test func aSampleLongAfterTheLastAveragesSinceItWithoutPausing() {
        // No heartbeat (machines.identity off): sampled only when the picker
        // scores this machine, minutes apart.
        let script = Script(now)
        let sampler = script.sampler()
        sampler.prime()
        script.busyRate = script.rate  // flat out for 30 s
        script.advance(30)
        _ = sampler.sample()
        script.busyRate = 0  // then idle for ten minutes
        script.advance(600)
        // Both older readings are past `keep`; the newer one is kept as the
        // base, so the average is over the idle ten minutes, with no pause.
        #expect(sampler.sample().cpuUtilization == 0)
        #expect(script.pauses.isEmpty)
    }

    @Test func unreadableCountersGiveASampleWithNoCPU() {
        let sampler = HostResourceSampler(cores: { 4 }, ticks: { nil }, memory: { nil }, now: { self.now },
                                          pause: { _ in })
        let s = sampler.sample()
        #expect(s.cpuUtilization == nil)
        #expect(s.cores == 4)
        #expect(s.memoryTotalBytes == nil)
        #expect(s.sampledAt == now)
    }

    // MARK: - The pick log

    private func entry(
        _ at: TimeInterval, automatic: Bool = true, chosen: String?, outcome: String = "queued",
        candidates: [MachinePickLogEntry.Candidate] = []
    ) -> MachinePickLogEntry {
        MachinePickLogEntry(
            at: now.addingTimeInterval(at), automatic: automatic, via: "create-manager", workspace: "Crow",
            kind: "manager", agent: nil,
            chosen: chosen.map { .init(machineUID: "uid-\($0)", label: $0, thisMachine: $0 == "laptop") },
            candidates: candidates, outcome: outcome)
    }

    @Test func aLogLineRoundTripsAndABrokenLineIsSkipped() throws {
        let e = MachinePickLogEntry(
            at: now, automatic: true, via: "dispatch", workspace: "Crow", kind: "work", agent: "claude-code",
            chosen: .init(machineUID: "uid-mini", label: "mini", thisMachine: false),
            candidates: [.init(machineUID: "uid-mini", label: "mini", thisMachine: false, online: true,
                               weight: "prefer", cpu: 0.1, freeMemory: 0.5, score: 360, skip: nil),
                         .init(machineUID: "uid-laptop", label: "laptop", thisMachine: true, online: true,
                               weight: "normal", skip: "stale_sample")],
            outcome: "queued", runID: "run-1")
        let line = try #require(e.line())
        #expect(!line.contains("\n"))
        #expect(line.contains(#""at":"2027-01-15T08:00:00Z""#))
        #expect(line.contains(#""mode":"automatic""#))
        let parsed = MachinePickLogEntry.parse(line + "\n{\"at\":\"2027-01\n" + line)
        #expect(parsed == [e, e])
        // A pick among this machine alone says why the others weren't asked.
        var alone = e
        alone.othersUnasked = "the gateway didn't answer in 15 s"
        let aloneLine = try #require(alone.line())
        #expect(aloneLine.contains(#""others_unasked":"the gateway didn't answer in 15 s""#))
        #expect(MachinePickLogEntry.parse(aloneLine) == [alone])
        #expect(!line.contains("others_unasked"))
    }

    @Test func theSummaryCountsEachMachinesShareOfLandedPicks() {
        let busy = MachinePickLogEntry.Candidate(machineUID: "uid-mini", label: "mini", thisMachine: false,
                                                 online: true, weight: "normal", skip: "busy")
        let entries = [
            entry(-8 * 86_400, chosen: "mini"),  // before the window
            entry(-3600, chosen: "mini"),
            entry(-3000, chosen: "mini"),
            entry(-2000, automatic: false, chosen: "laptop", outcome: "started"),
            entry(-1000, chosen: nil, outcome: "no_fit"),
            entry(-500, chosen: "mini", outcome: "failed"),
            entry(-100, automatic: false, chosen: "mini", candidates: [busy]),
            entry(-50, chosen: "mini", candidates: [busy]),
            // crow dispatch --host auto with no machine confirmed: Corveil routed it.
            entry(-20, chosen: nil, outcome: "queued"),
            // Left to Corveil's routing, and the send failed: failed, not no fit.
            entry(-15, chosen: nil, outcome: "failed"),
        ]
        let s = MachinePickSummary.summarize(entries, since: now.addingTimeInterval(-7 * 86_400))
        #expect(s.total == 9)
        #expect(s.landed == 5)
        #expect(s.automatic == 7)
        #expect(s.manual == 2)
        #expect(s.noFit == 1)
        #expect(s.corveilRouted == 1)
        #expect(s.failed == 2)
        #expect(s.othersUnasked == 0)
        var alone = entry(-10, chosen: "laptop", outcome: "started")
        alone.othersUnasked = "the gateway didn't answer in 15 s"
        #expect(MachinePickSummary.summarize(entries + [alone], since: now.addingTimeInterval(-7 * 86_400))
            .othersUnasked == 1)
        #expect(s.machines.map(\.label) == ["mini", "laptop"])
        #expect(s.machines[0].picks == 4 && s.machines[0].automatic == 3 && s.machines[0].manual == 1)
        #expect(s.machines[0].share == 0.8)
        #expect(s.machines[1].thisMachine)
        #expect(MachinePickSummary.summarize([], since: now).machines.isEmpty)
    }

    @Test func thePickerFlagIsRegisteredAndSound() {
        #expect(ExperimentRegistry.spec("machines.picker") == .machinesPicker)
        #expect(ExperimentSpec.machinesPicker.scope == .global)
        #expect(ExperimentSpec.machinesPicker.metric.contains("crow machines picks"))
        #expect(ExperimentRegistry.problems(in: ExperimentRegistry.all).isEmpty)
    }
}
