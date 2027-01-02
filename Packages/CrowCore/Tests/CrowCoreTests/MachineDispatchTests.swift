import Foundation
import Testing
@testable import CrowCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// crow#1824: the pure parts of dispatch: the opt-in, a run as Corveil sends
/// it, and the request builders. Nothing reaches the network.
@Suite("Machine dispatch (crow#1824)")
struct MachineDispatchTests {
    static let base = "https://corveil.example/"
    static let key = "sk-citadel-TESTTESTTEST"
    static let runID = "0B5C6A52-5F0E-4A43-9A51-6F1F0C2D9E10"

    // MARK: The opt-in

    @Test func enablingTrimsDedupesAndSorts() throws {
        let s = try MachineDispatchSettings.enabling(
            workspaces: [" Acme ", "Corveil", "Acme", ""], kinds: ["manager", "WORK", " review"],
            agents: ["codex", "codex"], maxConcurrent: nil, perHour: 10)
        #expect(s.enabled)
        #expect(s.workspaces == ["Acme", "Corveil"])
        #expect(s.kinds == [.work, .review, .manager])
        #expect(s.agents == ["codex"])
        #expect(s.maxConcurrent == MachineDispatchSettings.defaultMaxConcurrent)
        #expect(s.perHour == 10)
        #expect(!s.requireApproval)
    }

    @Test func enablingRefusesWhatItCantSave() {
        #expect(throws: MachineDispatchSettings.Problem.noWorkspaces) {
            try MachineDispatchSettings.enabling(workspaces: [" "], kinds: ["work"])
        }
        #expect(throws: MachineDispatchSettings.Problem.noKinds) {
            try MachineDispatchSettings.enabling(workspaces: ["Acme"], kinds: [])
        }
        #expect(throws: MachineDispatchSettings.Problem.unknownKind("deploy")) {
            try MachineDispatchSettings.enabling(workspaces: ["Acme"], kinds: ["deploy"])
        }
        #expect(throws: MachineDispatchSettings.Problem.badName("a,b")) {
            try MachineDispatchSettings.enabling(workspaces: ["a,b"], kinds: ["work"])
        }
        #expect(throws: MachineDispatchSettings.Problem.maxConcurrent(0)) {
            try MachineDispatchSettings.enabling(workspaces: ["Acme"], kinds: ["work"], maxConcurrent: 0)
        }
        #expect(throws: MachineDispatchSettings.Problem.perHour(61)) {
            try MachineDispatchSettings.enabling(workspaces: ["Acme"], kinds: ["work"], perHour: 61)
        }
    }

    @Test func theAdvertNamesNothingWhileDisabled() {
        var s = MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.work], agents: ["codex"],
                                        perHour: 2, requireApproval: true)
        #expect(s.advert == .init(enabled: true, workspaces: ["Acme"], kinds: ["work"]))
        s.enabled = false
        #expect(s.advert == .init(enabled: false, workspaces: [], kinds: []))
    }

    @Test func theFlagIsRegisteredGlobalAndNamesItsMetric() {
        let spec = ExperimentSpec.machinesDispatch
        #expect(spec.key == "machines.dispatch")
        #expect(spec.scope == .global)
        #expect(!spec.metric.isEmpty)
        #expect(ExperimentRegistry.all.contains { $0.key == spec.key })
        #expect(!ExperimentFlags.isOn(.machinesDispatch, in: AppConfig()))
    }

    @Test func theHeartbeatLeavesOutDispatchUntilItIsSet() throws {
        func capabilities(_ dispatch: MachineHeartbeatBody.Capabilities.Dispatch?) throws -> [String: Any] {
            let body = MachineHeartbeatBody(
                label: "studio", os: "macOS", arch: "arm64", crowVersion: "1", alwaysOn: true,
                capabilities: .init(workspaces: ["Acme"], agentKinds: ["codex"], dispatch: dispatch))
            let data = try JSONEncoder().encode(body)
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require(object["capabilities"] as? [String: Any])
        }
        #expect(try capabilities(nil)["dispatch"] == nil)
        let on = try #require(try capabilities(.init(enabled: true, workspaces: ["Acme"], kinds: ["work"]))["dispatch"]
            as? [String: Any])
        #expect(on["enabled"] as? Bool == true)
        #expect(on["kinds"] as? [String] == ["work"])
    }

    // MARK: A run

    @Test func aListingRowAndARunWithItsInputParse() throws {
        let list = #"{"runs":[{"id":"\#(Self.runID)","kind":"crow-session","status":"queued","attempts":0,"required_caps":["crow","host:M1","agent:codex"],"created_at":"2026-12-21T10:00:00.123Z"},{"id":"not-a-uuid"}]}"#
        let rows = CrowSessionRun.parseList(Data(list.utf8))
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.id == Self.runID.lowercased())
        #expect(!row.hasInput)
        #expect(row.pinnedHost == "M1")
        #expect(row.isPinned(to: "m1"))
        #expect(row.routedWorkspace == nil)
        #expect(row.createdAt != nil)

        let one = #"{"id":"\#(Self.runID)","kind":"crow-session","status":"queued","required_caps":["crow","ws:Acme"],"input":{"workspace":"Acme","mode":"work","ticket_url":"https://github.com/acme/widgets/issues/1","requested_by":"u1","source":"decision","autonomy":{"mode":"full-stop"},"prompt":"  "}}"#
        let run = try #require(CrowSessionRun.parseOne(Data(one.utf8)))
        #expect(run.hasInput)
        #expect(run.routedWorkspace == "Acme")
        #expect(run.workspace == "Acme")
        #expect(run.mode == "work")
        #expect(run.requestedBy == "u1")
        #expect(run.source == "decision")
        #expect(run.autonomyMode == "full-stop")
        #expect(run.prompt == nil)  // blank reads as absent
    }

    // MARK: Requests

    @Test func listingEncodesTheCapsAndSendsTheKey() throws {
        let caps = CorveilDispatchAPI.caps(machineID: "M1", workspaces: ["B ws", "A+b"], agents: ["codex"])
        #expect(caps == ["crow", "host:M1", "ws:A+b", "ws:B ws", "agent:codex"])
        let request = try #require(CorveilDispatchAPI.listClaimable(baseURL: Self.base, apiKey: Self.key, caps: caps))
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString
            == "https://corveil.example/api/worker-runs?claimable=true&kind=crow-session"
                + "&caps=crow,host:M1,ws:A%2Bb,ws:B%20ws,agent:codex&limit=25")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.key)")
    }

    @Test func fleetAsksForTheCallersOwnMachines() throws {
        let request = try #require(CorveilDispatchAPI.fleet(baseURL: Self.base, apiKey: Self.key))
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://corveil.example/api/crow/fleet?scope=mine&window=5m")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.key)")
    }

    @Test func fleetSessionsKeepNoConversationAndNoOneElsesMachines() throws {
        let body = #"""
        {"machines":[
          {"id":"AB1","is_yours":true,"sessions":[
            {"session_uid":"S1","name":"fix-it","activity":"working","stale":false,"pr_url":null,
             "last_user_message":"secret","current_tool":"secret"},
            {"session_uid":"S2","name":"no activity"}, {"name":"no id","activity":"idle"}, 7]},
          {"id":"AB2","is_yours":true},
          {"id":"AB3","is_yours":false,"sessions":[{"session_uid":"S3","activity":"working"}]},
          {"id":"AB4","sessions":[{"session_uid":"S4","activity":"working"}]}]}
        """#
        let sessions = try #require(CorveilDispatchAPI.parseFleetSessions(Data(body.utf8)))
        #expect(sessions.keys.sorted() == ["ab1", "ab2"])
        #expect(sessions["ab2"]?.isEmpty == true)
        #expect(sessions["ab1"]?.count == 1)
        let row = try #require(sessions["ab1"]?.first)
        #expect(row.keys.sorted() == ["activity", "id", "name", "stale"])
        #expect(row["id"] as? String == "S1")
        #expect(CorveilDispatchAPI.parseFleetSessions(Data("<html>".utf8)) == nil)
        #expect(CorveilDispatchAPI.parseFleetSessions(Data("{}".utf8)) == nil)
    }

    @Test func claimCompleteAndHeartbeatBodies() throws {
        func body(_ r: URLRequest?) throws -> [String: Any] {
            let data = try #require(r?.httpBody)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let worker = CorveilDispatchAPI.workerID(machineID: "M1")
        #expect(worker == "crow:M1")
        let claim = CorveilDispatchAPI.claim(
            baseURL: Self.base, apiKey: Self.key, runID: Self.runID, workerID: worker, leaseSeconds: 300)
        #expect(claim?.url?.path == "/api/worker-runs/\(Self.runID.lowercased())/claim")
        #expect(try body(claim)["lease_seconds"] as? Int == 300)
        let ok = CorveilDispatchAPI.complete(
            baseURL: Self.base, credential: "crv_run_TEST", runID: Self.runID, workerID: worker,
            output: ["session_id": "S"])
        #expect(ok?.value(forHTTPHeaderField: "Authorization") == "Bearer crv_run_TEST")
        #expect(try body(ok)["output"] as? [String: String] == ["session_id": "S"])
        let failed = CorveilDispatchAPI.complete(
            baseURL: Self.base, credential: "crv_run_TEST", runID: Self.runID, workerID: worker, error: "nope")
        #expect(try body(failed)["error"] as? String == "nope")
        #expect(try body(failed)["retryable"] as? Bool == false)
        #expect(try body(failed)["output"] == nil)
        // A run id that isn't a UUID, a blank key or a non-http base builds nothing.
        #expect(CorveilDispatchAPI.getRun(baseURL: Self.base, apiKey: Self.key, runID: "../x") == nil)
        #expect(CorveilDispatchAPI.whoami(baseURL: Self.base, apiKey: " ") == nil)
        #expect(CorveilDispatchAPI.machines(baseURL: "file:///etc", apiKey: Self.key) == nil)
    }

    @Test func enqueueSendsOnlyTheKeysGiven() throws {
        let request = try #require(CorveilDispatchAPI.enqueue(baseURL: Self.base, apiKey: Self.key, body: .init(
            workspace: "Acme", mode: "manager", prompt: "hi", target: "auto", expiresIn: "3600")))
        #expect(request.url?.path == "/api/crow/dispatch")
        let object = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(Set(object.keys) == ["workspace", "mode", "prompt", "target", "expires_in"])
        #expect(object["expires_in"] as? Int == 3600)
        let duration = try #require(CorveilDispatchAPI.enqueue(baseURL: Self.base, apiKey: Self.key, body: .init(
            workspace: "Acme", ticketURL: "https://github.com/a/b/issues/1", expiresIn: "24h")))
        let o2 = try #require(try JSONSerialization.jsonObject(with: duration.httpBody ?? Data()) as? [String: Any])
        #expect(o2["expires_in"] as? String == "24h")
    }

    @Test func aReplyReadsCorveilsErrorEnvelope() {
        let off = CorveilReply(status: 404, body: Data(
            #"{"error":{"message":"This feature is not enabled.","type":"feature_disabled"}}"#.utf8))
        #expect(off.featureDisabled)
        // The reply names no switch, so the caller's route does.
        #expect(CorveilFeature.offText(.machines) == "Corveil's crow_machines switch (the machine registry) is off for this org")
        #expect(CorveilFeature.offText(.dispatch).contains("crow_dispatch"))
        #expect(!CorveilFeature.offText(nil).contains("crow_"))
        #expect(!off.ok)
        #expect(off.errorText == "HTTP 404: This feature is not enabled.")
        #expect(CorveilReply(status: 503, body: Data()).transient)
        #expect(!CorveilReply(status: 403, body: Data()).transient)
    }
}
