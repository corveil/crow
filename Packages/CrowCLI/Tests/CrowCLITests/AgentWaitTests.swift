import Foundation
import Testing
import ArgumentParser
import CrowIPC
@testable import CrowCLILib

// MARK: - crow wait / send --wait-ready / --wait-ack (CROW-1475)

private let sessionUUID = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
private let terminalUUID = "b1b2c3d4-e5f6-7890-abcd-ef1234567890"

/// A fake clock: `sleep` advances `now` instead of blocking.
private final class FakeClock {
    var now = Date(timeIntervalSince1970: 0)
    var sleeps = 0
    func sleep(_ seconds: TimeInterval) { now.addTimeInterval(seconds); sleeps += 1 }
}

/// Serves snapshots in order, then repeats the last one.
private final class Script {
    var snaps: [AgentWait.Snapshot]
    var calls = 0
    init(_ states: [String?]) { snaps = states.map { AgentWait.Snapshot(agentState: $0) } }
    init(snaps: [AgentWait.Snapshot]) { self.snaps = snaps }
    func next() -> AgentWait.Snapshot {
        defer { calls += 1 }
        return snaps[min(calls, snaps.count - 1)]
    }
}

private func poll(
    _ script: Script, timeout: TimeInterval = 5, until target: String
) throws -> AgentWait.Outcome {
    let clock = FakeClock()
    return try AgentWait.poll(
        timeout: timeout, interval: 0.25,
        now: { clock.now }, sleep: clock.sleep,
        fetch: script.next, done: { $0.agentState == target })
}

@Test func waitReturnsOnceTheStateIsReached() throws {
    let script = Script(["starting", "starting", "idle"])
    #expect(try poll(script, until: "idle") == .reached(.init(agentState: "idle")))
    #expect(script.calls == 3)
}

@Test func waitTimesOutWithTheLastSnapshot() throws {
    let script = Script(["starting"])
    #expect(try poll(script, timeout: 1, until: "idle") == .timedOut(.init(agentState: "starting")))
    // 1s at 0.25s intervals: bounded, not a spin.
    #expect(script.calls <= 6)
}

@Test func waitStopsWhenTheAgentExits() throws {
    #expect(try poll(Script(["working", "exited"]), until: "idle") == .exited(.init(agentState: "exited")))
}

@Test func waitCanWaitForExit() throws {
    #expect(try poll(Script(["working", "exited"]), until: "exited") == .reached(.init(agentState: "exited")))
}

@Test func waitFailsFastWithNoAgentTerminal() throws {
    let script = Script([nil])
    #expect(try poll(script, until: "idle") == .noAgent)
    #expect(script.calls == 1)
}

@Test func snapshotReadsTheGetSessionFields() {
    let snap = AgentWait.Snapshot([
        "agent_state": .string("idle"),
        "last_prompt_at": .string("2026-11-20T10:00:00.123Z"),
        "agent_terminal_id": .string(terminalUUID),
    ])
    #expect(snap == AgentWait.Snapshot(
        agentState: "idle", lastPromptAt: "2026-11-20T10:00:00.123Z", agentTerminalID: terminalUUID))
    #expect(AgentWait.Snapshot(["agent_state": .null]).agentState == nil)
}

// MARK: - Ack

@Test func ackWhenAnIdleAgentStartsWorking() {
    let before = AgentWait.Snapshot(agentState: "idle")
    #expect(AgentWait.isAccepted(.init(agentState: "working"), before: before))
    #expect(AgentWait.isAccepted(.init(agentState: "waiting_permission"), before: before))
    #expect(!AgentWait.isAccepted(.init(agentState: "idle"), before: before))
}

@Test func ackWhenAQuickTurnFinishedBetweenPolls() {
    let before = AgentWait.Snapshot(agentState: "idle", lastPromptAt: "2026-11-20T10:00:00.000Z")
    let after = AgentWait.Snapshot(agentState: "idle", lastPromptAt: "2026-11-20T10:00:05.000Z")
    #expect(AgentWait.isAccepted(after, before: before))
}

@Test func busyBeforeTheSendNeedsANewPrompt() {
    // Text sent to a busy agent may only be queued in its composer.
    let before = AgentWait.Snapshot(agentState: "working", lastPromptAt: "2026-11-20T10:00:00.000Z")
    #expect(!AgentWait.isAccepted(.init(agentState: "working", lastPromptAt: "2026-11-20T10:00:00.000Z"), before: before))
    #expect(AgentWait.isAccepted(.init(agentState: "working", lastPromptAt: "2026-11-20T10:01:00.000Z"), before: before))
}

// MARK: - Parsing

@Test func waitParsesAndValidates() throws {
    let cmd = try Wait.parse(["--session", sessionUUID, "--until", "idle", "--timeout", "30"])
    #expect(cmd.until == "idle")
    #expect(cmd.timeout == 30)
    #expect(try Wait.parse(["--session", sessionUUID, "--until", "waiting_permission"]).timeout
        == AgentWait.defaultTimeout)
}

@Test func waitRejectsUnknownStatesAndBadTimeouts() {
    #expect(throws: (any Error).self) { _ = try Wait.parse(["--session", sessionUUID, "--until", "ready"]) }
    #expect(throws: (any Error).self) { _ = try Wait.parse(["--session", sessionUUID, "--until", "idle", "--timeout", "0"]) }
    #expect(throws: (any Error).self) { _ = try Wait.parse(["--session", sessionUUID, "--until", "idle", "--timeout", "4000"]) }
    #expect(throws: (any Error).self) { _ = try Wait.parse(["--session", "nope", "--until", "idle"]) }
}

@Test func sendParsesWaitFlags() throws {
    let plain = try Send.parse(["--session", sessionUUID, "--terminal", terminalUUID, "hi\n"])
    #expect(!plain.waitReady && !plain.waitAck)

    let waiting = try Send.parse([
        "--session", sessionUUID, "--terminal", terminalUUID,
        "--wait-ready", "--wait-ack", "--timeout", "90", "hi\n",
    ])
    #expect(waiting.waitReady && waiting.waitAck)
    #expect(waiting.timeout == 90)
    #expect(waiting.text == "hi\n")
}

@Test func failureMessagesNameTheState() {
    let timedOut = AgentWait.failure(.timedOut(.init(agentState: "starting")), waitingFor: "idle", timeout: 2.5)
    #expect(timedOut.message.contains("2.5s"))
    #expect(timedOut.message.contains("agent_state=starting"))
    #expect(timedOut.message.contains("no hook since launch"))
    #expect(AgentWait.failure(.exited(.init(agentState: "exited")), waitingFor: "idle", timeout: 1)
        .message.contains("exited"))
    #expect(AgentWait.failure(.noAgent, waitingFor: "idle", timeout: 1).message.contains("no agent terminal"))
}

// MARK: - SDK sessions (crow#1623)

/// An SDK session's `get-session`: no agent terminal, the runtime, and its
/// runner's turn.
private func sdkSession(state: String?, turn: String?, lastPrompt: String? = nil) -> [String: JSONValue] {
    var result: [String: JSONValue] = [
        "id": .string(sessionUUID),
        "agent_runtime": .string("sdk"),
        "agent_terminal_id": .null,
        "agent_state": state.map { .string($0) } ?? .null,
        "agent_runner": .object([
            "state": .string("running"), "connected": .bool(true),
            "turn_state": turn.map { .string($0) } ?? .null, "pending_requests": .array([]),
        ]),
    ]
    if let lastPrompt { result["last_prompt_at"] = .string(lastPrompt) }
    return result
}

@Test func snapshotReadsTheRuntimeAndTheRunnersTurn() {
    let snap = AgentWait.Snapshot(sdkSession(state: "working", turn: "running"))
    #expect(snap.isSDK)
    #expect(snap.agentTerminalID == nil)
    #expect(snap.turnState == "running")
    #expect(snap.isWorking)
    #expect(!AgentWait.Snapshot(sdkSession(state: "idle", turn: "idle")).isWorking)
    #expect(AgentWait.Snapshot(sdkSession(state: nil, turn: "running")).isWorking, "the runner's turn alone")
    #expect(AgentWait.Snapshot(sdkSession(state: "working", turn: nil)).isWorking, "the derived state alone")
    #expect(!AgentWait.Snapshot(["agent_state": .string("idle")]).isSDK)
}

@Test func anSDKSnapshotWithoutAgentStateReadsTheRunner() {
    func runner(_ state: String, connected: Bool = true, turn: String? = "idle", pending: Int = 0) -> [String: JSONValue] {
        [
            "agent_runtime": .string("sdk"), "agent_state": .null,
            "agent_runner": .object([
                "state": .string(state), "connected": .bool(connected),
                "turn_state": turn.map { .string($0) } ?? .null,
                "pending_requests": .array(Array(repeating: .string("request:claude:x"), count: pending)),
            ]),
        ]
    }
    #expect(AgentWait.Snapshot(runner("running", turn: "running")).agentState == "working")
    #expect(AgentWait.Snapshot(runner("running", turn: "idle")).agentState == "idle")
    #expect(AgentWait.Snapshot(runner("running", turn: "interrupted")).agentState == "idle")
    #expect(AgentWait.Snapshot(runner("running", turn: "running", pending: 1)).agentState == "waiting_permission")
    #expect(AgentWait.Snapshot(runner("running", connected: false)).agentState == "starting")
    #expect(AgentWait.Snapshot(runner("starting", connected: false)).agentState == "starting")
    #expect(AgentWait.Snapshot(runner("reconnecting", connected: false)).agentState == "starting")
    #expect(AgentWait.Snapshot(runner("stopped", connected: false)).agentState == nil)
    // crowd's own agent_state wins.
    var reported = runner("running", turn: "idle")
    reported["agent_state"] = .string("usage_limited")
    #expect(AgentWait.Snapshot(reported).agentState == "usage_limited")
    // A terminal session never reads a runner.
    var term = runner("running", turn: "running")
    term["agent_runtime"] = .string("terminal")
    #expect(AgentWait.Snapshot(term).agentState == nil)
}

@Test func waitTargetForAnSDKSessionIsTheAgentWithNoTerminal() throws {
    let sdk = AgentWait.Snapshot(sdkSession(state: "idle", turn: "idle"))
    try Send.checkWaitTarget(sdk, terminal: nil)
    #expect(throws: ValidationError.self) { try Send.checkWaitTarget(sdk, terminal: terminalUUID) }

    let term = AgentWait.Snapshot(agentState: "idle", agentTerminalID: terminalUUID)
    try Send.checkWaitTarget(term, terminal: nil)
    try Send.checkWaitTarget(term, terminal: terminalUUID.uppercased())
    #expect(throws: ValidationError.self) {
        try Send.checkWaitTarget(term, terminal: "c1b2c3d4-e5f6-7890-abcd-ef1234567890")
    }
    #expect(throws: ValidationError.self) {
        try Send.checkWaitTarget(AgentWait.Snapshot(agentState: nil), terminal: nil)
    }
}

@Test func waitReadyAndAckWorkOnSDKSnapshots() throws {
    let ready = Script(snaps: [
        AgentWait.Snapshot(sdkSession(state: "working", turn: "running")),
        AgentWait.Snapshot(sdkSession(state: "idle", turn: "idle")),
    ])
    #expect(try poll(ready, until: "idle") == .reached(AgentWait.Snapshot(sdkSession(state: "idle", turn: "idle"))))

    let before = AgentWait.Snapshot(sdkSession(state: "idle", turn: "idle", lastPrompt: "2026-12-08T10:00:00Z"))
    let after = AgentWait.Snapshot(sdkSession(state: "working", turn: "running", lastPrompt: "2026-12-08T10:00:05Z"))
    #expect(AgentWait.isAccepted(after, before: before))
    #expect(!AgentWait.isAccepted(before, before: before))
}

@Test func sendWithoutTerminalAndWithQueue() throws {
    let plain = try Send.parse(["--session", sessionUUID, "hi"])
    #expect(plain.terminal == nil)
    // No `$CROW_SESSION_ID`: the operator's own send (crow#1812).
    #expect(plain.params(environment: [:]) == ["session_id": .string(sessionUUID), "text": .string("hi")])

    let queued = try Send.parse(["--session", sessionUUID, "--queue", "after this"])
    #expect(queued.params["mode"] == .string("queue"))
    #expect(queued.params["terminal_id"] == nil)

    let typed = try Send.parse(["--session", sessionUUID, "--terminal", terminalUUID, "--allow-shell", "ls\n"])
    #expect(typed.params["terminal_id"] == .string(terminalUUID))
    #expect(typed.params["allow_shell"] == .bool(true))

    #expect(throws: (any Error).self) {
        _ = try Send.parse(["--session", sessionUUID, "--terminal", terminalUUID, "--queue", "x"])
    }
    #expect(throws: (any Error).self) { _ = try Send.parse(["--session", sessionUUID, "--terminal", "nope", "x"]) }
}

@Test func interruptWaitsUntilTheTurnStops() throws {
    let clock = FakeClock()
    let stops = Script(snaps: [
        AgentWait.Snapshot(sdkSession(state: "working", turn: "running")),
        AgentWait.Snapshot(sdkSession(state: "working", turn: "running")),
        AgentWait.Snapshot(sdkSession(state: "idle", turn: "interrupted")),
    ])
    let (stopped, last) = try Interrupt.waitUntilStopped(
        timeout: 20, interval: 0.25, now: { clock.now }, sleep: clock.sleep, fetch: stops.next)
    #expect(stopped)
    #expect(last.turnState == "interrupted")

    let stuckClock = FakeClock()
    let stuck = Script(snaps: [AgentWait.Snapshot(sdkSession(state: "working", turn: "running"))])
    let (didStop, _) = try Interrupt.waitUntilStopped(
        timeout: 20, interval: 0.25, now: { stuckClock.now }, sleep: stuckClock.sleep, fetch: stuck.next)
    #expect(!didStop)
    #expect(stuckClock.now.timeIntervalSince1970 >= 20, "it waited the whole 20 s")
}

@Test func interruptParsesForce() throws {
    #expect(try Interrupt.parse(["--session", sessionUUID]).params == ["session_id": .string(sessionUUID)])
    #expect(try Interrupt.parse(["--session", sessionUUID, "--force"]).params["force"] == .bool(true))
    #expect(throws: (any Error).self) { _ = try Interrupt.parse(["--session", "nope"]) }
}

@Test func approveValidatesTheDecisionAndTheFeedback() throws {
    // Every decision the view offers: accept, always, decline (with feedback) and cancel.
    for decision in ["accept", "always", "decline", "cancel"] {
        let cmd = try Approve.parse(["--session", sessionUUID, "--decision", decision])
        #expect(cmd.params == ["session_id": .string(sessionUUID), "decision": .string(decision)])
    }
    // The older spelling of always still works, and is sent as always.
    let older = try Approve.parse(["--session", sessionUUID, "--decision", "accept-for-session"])
    #expect(older.params["decision"] == .string("always"))
    let decline = try Approve.parse([
        "--session", sessionUUID, "--request", "request:claude:toolu_1",
        "--decision", "decline", "--feedback", "use rg instead",
    ])
    #expect(decline.params["request_id"] == .string("request:claude:toolu_1"))
    #expect(decline.params["message"] == .string("use rg instead"))
    let message = try Approve.parse(["--session", sessionUUID, "--decision", "decline", "--message", "no"])
    #expect(message.params["message"] == .string("no"), "--message is --feedback's other name")
    for bad in ["yes", "allow", "accept_always", "acceptForSession"] {
        #expect(throws: (any Error).self, "\(bad)") {
            _ = try Approve.parse(["--session", sessionUUID, "--decision", bad])
        }
    }
    #expect(throws: (any Error).self) {
        _ = try Approve.parse(["--session", sessionUUID, "--decision", "accept", "--feedback", "x"])
    }
    #expect(throws: (any Error).self) {
        _ = try Approve.parse(["--session", sessionUUID, "--decision", "cancel", "--message", "x"])
    }
    #expect(throws: (any Error).self) { _ = try Approve.parse(["--session", sessionUUID]) }
}

@Test func approveFillsInAFormWithAnswers() throws {
    // crow#1873: --answer id=answer, repeated for another field or another choice.
    let cmd = try Approve.parse([
        "--session", sessionUUID, "--decision", "accept",
        "--answer", "team=Web", "--answer", "labels=bug", "--answer", "labels=chore", "--answer", "note=a=b",
    ])
    #expect(cmd.params["answers"] == .object([
        "team": .array([.string("Web")]), "labels": .array([.string("bug"), .string("chore")]),
        "note": .array([.string("a=b")]),
    ]))
    #expect(try Approve.parse(["--session", sessionUUID, "--decision", "accept"]).params["answers"] == nil)
    // `id=` empties the field: crowd sends it empty, not with its default (crow#1873 review).
    let emptied = try Approve.parse(["--session", sessionUUID, "--decision", "accept", "--answer", "labels="])
    #expect(emptied.params["answers"] == .object(["labels": .array([.string("")])]))
    for bad in [["--decision", "decline", "--answer", "team=Web"], ["--decision", "accept", "--answer", "team"],
                ["--decision", "accept", "--answer", "=Web"]] {
        #expect(throws: (any Error).self, "\(bad)") { _ = try Approve.parse(["--session", sessionUUID] + bad) }
    }
}

@Test func answerQuestionParsesTheAnswersArray() throws {
    let cmd = try AnswerQuestion.parse([
        "--session", sessionUUID, "--request", "request:claude:toolu_q",
        "--answers", #"[{"selected":[1]},{"selected":[0,2],"other":"XL"}]"#,
    ])
    #expect(cmd.params["request_id"] == .string("request:claude:toolu_q"))
    #expect(cmd.params["tool_id"] == nil)
    #expect(cmd.params["answers"] == .array([
        .object(["selected": .array([.int(1)])]),
        .object(["selected": .array([.int(0), .int(2)]), "other": .string("XL")]),
    ]))
    let open = try AnswerQuestion.parse(["--session", sessionUUID, "--answers", #"[{"other":"yes"}]"#])
    #expect(open.params["tool_id"] == nil && open.params["request_id"] == nil, "crowd picks the one open question")
    for bad in [#"{}"#, #"[]"#, #"[1]"#, #"[{"selected":[-1]}]"#, #"[{"pick":[0]}]"#, #"[{"other":3}]"#, "nope"] {
        #expect(throws: (any Error).self, "\(bad)") {
            _ = try AnswerQuestion.parse(["--session", sessionUUID, "--answers", bad])
        }
    }
    #expect(throws: (any Error).self) {
        _ = try AnswerQuestion.parse([
            "--session", sessionUUID, "--tool-id", "t", "--request", "r", "--answers", #"[{"other":"x"}]"#,
        ])
    }
}

@Test func waitAckTakesTheRuntimesAckForAnSDKSend() {
    #expect(Send.acceptedByRuntime([
        "sent": .bool(true), "route": .string("sdk"), "mode": .string("steer"), "command_id": .string("c0ffee"),
    ]))
    #expect(!Send.acceptedByRuntime(["sent": .bool(true)]), "a terminal send waits for the agent")
    #expect(!Send.acceptedByRuntime(["sent": .bool(true), "route": .string("terminal")]))
    #expect(!Send.acceptedByRuntime(["sent": .bool(true), "route": .string("sdk")]), "no ack id, no acceptance")
}

// MARK: - A completed SDK session's stopped runner (crow#1685)

/// An SDK session whose runner has stopped: crowd reports it exited.
private func stoppedSDKSession(state: String? = "exited", runner: String = "stopped") -> [String: JSONValue] {
    [
        "id": .string(sessionUUID),
        "status": .string("completed"),
        "agent_runtime": .string("sdk"),
        "agent_terminal_id": .null,
        "agent_state": state.map { .string($0) } ?? .null,
        "agent_runner": .object(["state": .string(runner), "connected": .bool(false), "pending_requests": .array([])]),
    ]
}

@Test func aStoppedSDKRunnerStartsOnSend() {
    let stopped = AgentWait.Snapshot(stoppedSDKSession())
    #expect(stopped.runnerState == "stopped")
    #expect(stopped.startsOnSend)
    #expect(AgentWait.Snapshot(stoppedSDKSession(runner: "stopping")).startsOnSend)
    #expect(!AgentWait.Snapshot(stoppedSDKSession(state: "starting", runner: "starting")).startsOnSend,
            "a runner coming up is waited for")
    #expect(!AgentWait.Snapshot(sdkSession(state: "idle", turn: "idle")).startsOnSend)
    // A terminal session's agent that exited is relaunched, not started by a send.
    #expect(!AgentWait.Snapshot(agentState: "exited", agentTerminalID: terminalUUID).startsOnSend)
}

@Test func waitReadySendsToAStoppedSDKRunnerInsteadOfFailingOnExited() throws {
    #expect(Send.readyToSend(AgentWait.Snapshot(stoppedSDKSession())))
    // Read from the runner alone (a crowd without agent_state): no state,
    // which would otherwise fail as "no agent".
    #expect(Send.readyToSend(AgentWait.Snapshot(stoppedSDKSession(state: nil))))
    #expect(Send.readyToSend(AgentWait.Snapshot(sdkSession(state: "idle", turn: "idle"))))
    #expect(!Send.readyToSend(AgentWait.Snapshot(sdkSession(state: "working", turn: "running"))))
    #expect(!Send.readyToSend(AgentWait.Snapshot(agentState: "exited", agentTerminalID: terminalUUID)))

    let clock = FakeClock()
    let outcome = try AgentWait.poll(
        timeout: 5, interval: 0.25, now: { clock.now }, sleep: clock.sleep,
        fetch: { AgentWait.Snapshot(stoppedSDKSession()) }, done: Send.readyToSend)
    #expect(outcome == .reached(AgentWait.Snapshot(stoppedSDKSession())))
    #expect(clock.sleeps == 0, "no wait: the send starts the runner")
    try Send.checkWaitTarget(AgentWait.Snapshot(stoppedSDKSession()), terminal: nil)
}

/// An SDK session whose turn ended with a background command still running
/// (crow#1696), as `get-session` reports it: working, at its prompt.
private func sdkSessionWithBackgroundWork() -> [String: JSONValue] {
    var result = sdkSession(state: "idle", turn: "idle", lastPrompt: "2026-12-08T20:00:00.000Z")
    result["activity"] = .string("working")
    result["doing_now"] = .string("1 background command: npm")
    result["background_tasks"] = .array([.object([
        "task_id": .string("b1"), "kind": .string("shell"), "description": .string("npm"),
        "started_at": .string("2026-12-08T20:00:01.000Z"), "parent_task_id": .null,
    ])])
    if case .object(var runner)? = result["agent_runner"] {
        runner["live_tasks"] = .array([.string("b1")])
        result["agent_runner"] = .object(runner)
    }
    return result
}

@Test func backgroundWorkHoldsNeitherWaitReadyNorWaitUntilIdle() throws {
    // A dev server may run for good: the agent is at its prompt, and a
    // message starts a run beside it.
    let snap = AgentWait.Snapshot(sdkSessionWithBackgroundWork())
    #expect(!snap.isWorking)
    #expect(Send.readyToSend(snap))
    let clock = FakeClock()
    let outcome = try AgentWait.poll(
        timeout: 60, interval: 0.25, now: { clock.now }, sleep: clock.sleep,
        fetch: { snap }, done: { $0.agentState == "idle" })
    #expect(outcome == .reached(snap))
    #expect(clock.sleeps == 0)
    // --wait-ack: the run the message starts is the pickup.
    let picked = AgentWait.Snapshot(sdkSession(state: "working", turn: "running", lastPrompt: "2026-12-08T20:00:00.000Z"))
    #expect(AgentWait.isAccepted(picked, before: snap))
}

@Test func sendGivesTheRunnerStartTime() {
    #expect(Send.rpcTimeout == 190)
}

// MARK: - crow stop-agent-task (crow#1697)

/// The message `stop-agent-task` refuses `args` with, or nil when it parses.
private func stopAgentTaskRefusal(_ args: [String]) -> String? {
    do {
        _ = try StopAgentTask.parse(args)
        return nil
    } catch {
        return StopAgentTask.message(for: error)
    }
}

@Test func stopAgentTaskTakesATaskOrAllButNotBoth() throws {
    let neither = stopAgentTaskRefusal(["--session", sessionUUID])
    #expect(neither?.contains("Give --task <task_id> to stop one task, or --all to stop every running task.") == true,
            "\(neither ?? "parsed")")
    let blank = stopAgentTaskRefusal(["--session", sessionUUID, "--task", "  "])
    #expect(blank?.contains("to stop one task, or --all") == true, "a blank --task names no task: \(blank ?? "parsed")")
    let both = stopAgentTaskRefusal(["--session", sessionUUID, "--task", "b1", "--all"])
    #expect(both?.contains("Give --task <task_id> or --all, not both.") == true, "\(both ?? "parsed")")
    #expect(stopAgentTaskRefusal(["--session", "nope", "--all"]) != nil)
    #expect(stopAgentTaskRefusal(["--task", "b1"]) != nil, "--session is required")
}

@Test func stopAgentTaskSendsTheTaskIDOrAll() throws {
    let one = try StopAgentTask.parse(["--session", sessionUUID, "--task", " b1 "])
    #expect(one.params == ["session_id": .string(sessionUUID), "task_id": .string("b1")])
    let all = try StopAgentTask.parse(["--session", sessionUUID, "--all"])
    #expect(all.params == ["session_id": .string(sessionUUID), "all": .bool(true)])
    // A stop can wait behind a runner start, past the CLI's default 30 s.
    #expect(StopAgentTask.rpcTimeout == 190)
}

@Test func stopAgentTaskWarnsOnlyForATaskThatMayStillRun() {
    func one(_ fields: [String: JSONValue]) -> [String: JSONValue] {
        ["session_id": .string(sessionUUID), "task_id": .string("b1")].merging(fields) { $1 }
    }
    // Stopped, or found already ended: nothing may still run, so it exits 0.
    #expect(StopAgentTask.mayStillRun(one(["stopped": .bool(true), "status": .string("stopped")])).isEmpty)
    #expect(StopAgentTask.mayStillRun(one([
        "stopped": .bool(false), "reason": .string("not_running"), "status": .string("completed"),
    ])).isEmpty)
    // Every other reason may leave it running: one line each, naming the task and why.
    for reason in ["timeout", "unsupported", "unknown_task"] {
        let lines = StopAgentTask.mayStillRun(one(["stopped": .bool(false), "reason": .string(reason)]))
        #expect(lines == ["task b1 wasn't stopped (\(reason))."], "\(reason)")
    }
    let failed = StopAgentTask.mayStillRun(one([
        "stopped": .bool(false), "reason": .string("failed"), "error": .string("not allowed"),
    ]))
    #expect(failed == ["task b1 wasn't stopped (failed: not allowed)."])
    #expect(StopAgentTask.mayStillRun(one(["stopped": .bool(false)])) == ["task b1 wasn't stopped (no reason given)."])

    // --all reads tasks[]: nothing running answers an empty list, which exits 0.
    let none: [String: JSONValue] = [
        "session_id": .string(sessionUUID), "all": .bool(true), "stopped": .bool(true), "tasks": .array([]),
    ]
    #expect(StopAgentTask.mayStillRun(none).isEmpty)
    let mixed: [String: JSONValue] = [
        "session_id": .string(sessionUUID), "all": .bool(true), "stopped": .bool(false),
        "tasks": .array([
            .object(["task_id": .string("b1"), "stopped": .bool(true), "status": .string("stopped")]),
            .object(["task_id": .string("b2"), "stopped": .bool(false), "reason": .string("not_running"),
                     "status": .string("completed")]),
            .object(["task_id": .string("a1"), "stopped": .bool(false), "reason": .string("timeout")]),
        ]),
    ]
    #expect(StopAgentTask.mayStillRun(mixed) == ["task a1 wasn't stopped (timeout)."],
            "only the task that may still run, not the outer answer")
}
