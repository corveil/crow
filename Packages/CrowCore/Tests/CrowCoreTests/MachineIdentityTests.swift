import Foundation
import Testing
@testable import CrowCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// crow#1821: the pure rules behind `machine.json` and the heartbeat request.
@Suite("Machine identity (crow#1821)")
struct MachineIdentityTests {
    private let idA = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private let idB = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")!
    private let platformUUID = "0F3C9A2E-1B4D-4E6F-9A7B-8C9D0E1F2A3B"

    private var hash: String { MachineIdentity.hardwareHash(platformUUID: platformUUID)! }

    @Test func hardwareHashIsSHA256OfTheNormalizedPlatformUUID() {
        // Never the raw value: a 64-char hex digest that doesn't contain it.
        #expect(hash.count == 64)
        #expect(!hash.localizedCaseInsensitiveContains(platformUUID))
        #expect(hash.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        // Case and surrounding whitespace don't change it.
        #expect(MachineIdentity.hardwareHash(platformUUID: " \(platformUUID.lowercased())\n") == hash)
        #expect(MachineIdentity.hardwareHash(platformUUID: "  ") == nil)
        // Known vector: sha256("abc").
        #expect(MachineIdentity.hardwareHash(platformUUID: "ABC")
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func firstStartMintsAnIdOnThisHardware() {
        let r = MachineIdentity.resolve(stored: nil, hardwareHash: hash, mint: { idA })
        #expect(r.minted == .missing)
        #expect(r.needsWrite)
        #expect(r.record == MachineIdentityRecord(machineID: idA.uuidString, hw: hash))
    }

    @Test func aRecordFromThisHardwareIsReusedUntouched() {
        let stored = MachineIdentityRecord(machineID: idA.uuidString, hw: hash, label: "studio")
        let r = MachineIdentity.resolve(stored: stored, hardwareHash: hash, mint: { idB })
        #expect(r.minted == nil)
        #expect(!r.needsWrite)
        #expect(r.record == stored)
    }

    @Test func aCopiedRecordGetsANewIdAndDropsTheOtherMachinesLabel() {
        let other = MachineIdentity.hardwareHash(platformUUID: "another-machine")!
        let stored = MachineIdentityRecord(machineID: idA.uuidString, hw: other, label: "laptop")
        let r = MachineIdentity.resolve(stored: stored, hardwareHash: hash, mint: { idB })
        #expect(r.minted == .hardwareMismatch)
        #expect(r.needsWrite)
        #expect(r.record == MachineIdentityRecord(machineID: idB.uuidString, hw: hash, label: nil))
    }

    @Test func anUnreadableOrInvalidRecordIsReplaced() {
        let unreadable = MachineIdentity.resolve(stored: nil, storedUnreadable: true, hardwareHash: hash, mint: { idB })
        #expect(unreadable.minted == .unreadable)
        let notAUUID = MachineIdentityRecord(machineID: "not-a-uuid", hw: hash)
        let invalid = MachineIdentity.resolve(stored: notAUUID, hardwareHash: hash, mint: { idB })
        #expect(invalid.minted == .unreadable)
        #expect(invalid.record.machineID == idB.uuidString)
    }

    @Test func withNoReadableHardwareTheStoredIdIsKept() {
        let stored = MachineIdentityRecord(machineID: idA.uuidString, hw: hash)
        let r = MachineIdentity.resolve(stored: stored, hardwareHash: nil, mint: { idB })
        #expect(r.minted == nil)
        #expect(r.record == stored)
        // A first start that can't read the hardware still mints, with no hw.
        let fresh = MachineIdentity.resolve(stored: nil, hardwareHash: nil, mint: { idB })
        #expect(fresh.record == MachineIdentityRecord(machineID: idB.uuidString, hw: ""))
    }

    @Test func aRecordWithNoHardwareHashAdoptsThisOne() {
        let stored = MachineIdentityRecord(machineID: idA.uuidString, hw: "", label: "mini")
        let r = MachineIdentity.resolve(stored: stored, hardwareHash: hash, mint: { idB })
        #expect(r.minted == nil)
        #expect(r.needsWrite)
        #expect(r.record == MachineIdentityRecord(machineID: idA.uuidString, hw: hash, label: "mini"))
    }

    @Test func recordCodesAsSnakeCase() throws {
        let record = MachineIdentityRecord(machineID: idA.uuidString, hw: hash, label: "mini")
        let json = try #require(String(data: try JSONEncoder().encode(record), encoding: .utf8))
        #expect(json.contains("\"machine_id\""))
        #expect(try JSONDecoder().decode(MachineIdentityRecord.self, from: Data(json.utf8)) == record)
        // `label` is optional on disk: the ticket's minimal file decodes.
        let minimal = Data("{\"machine_id\":\"\(idA.uuidString)\",\"hw\":\"\(hash)\"}".utf8)
        #expect(try JSONDecoder().decode(MachineIdentityRecord.self, from: minimal).label == nil)
    }

    @Test func labelsAreTrimmedAndCheckedOrClearedWhenBlank() throws {
        #expect(try MachineIdentity.normalizedLabel("  Mac mini (review)  ") == "Mac mini (review)")
        #expect(try MachineIdentity.normalizedLabel("") == nil)
        #expect(try MachineIdentity.normalizedLabel("   ") == nil)
        #expect(try MachineIdentity.normalizedLabel(nil) == nil)
        #expect(throws: MachineIdentity.LabelError.controlCharacters) {
            try MachineIdentity.normalizedLabel("two\nlines")
        }
        #expect(throws: MachineIdentity.LabelError.tooLong) {
            try MachineIdentity.normalizedLabel(String(repeating: "é", count: 101)) // 202 bytes
        }
        #expect(try MachineIdentity.normalizedLabel(String(repeating: "a", count: 200))?.count == 200)
    }

    @Test func shortHostNameDropsTheDomain() {
        #expect(MachineIdentity.shortHostName("Dustins-Mac-mini.local") == "Dustins-Mac-mini")
        #expect(MachineIdentity.shortHostName("build-01.example.com") == "build-01")
        #expect(MachineIdentity.shortHostName("studio") == "studio")
        #expect(MachineIdentity.shortHostName("") == "unknown-host")
    }
}

@Suite("Machine heartbeat (crow#1821)")
struct MachineHeartbeatTests {
    private let machineID = "11111111-2222-4333-8444-555555555555"
    private let key = "sk-citadel-TESTTESTTEST"

    private func body(workspaces: [String] = ["RadiusMethod"], agents: [String] = ["claude-code"]) -> MachineHeartbeatBody {
        MachineHeartbeatBody(
            label: "studio", os: "macOS 26.2.0", arch: "arm64", crowVersion: "1.2.3+abc1234",
            alwaysOn: true, capabilities: .init(workspaces: workspaces, agentKinds: agents))
    }

    @Test func requestIsAPutToTheMachineRouteWithTheKeyAsBearer() throws {
        let req = try #require(MachineHeartbeat.makeRequest(
            baseURL: "https://corveil.example/", apiKey: "  \(key)\n", machineID: machineID, body: body()))
        #expect(req.httpMethod == "PUT")
        // Trailing slash on the base is dropped.
        #expect(req.url?.absoluteString == "https://corveil.example/api/crow/machines/\(machineID)")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")
        // The key is a header, never in the URL or the body.
        #expect(req.url?.absoluteString.contains(key) == false)
        let sent = try #require(req.httpBody)
        #expect(String(data: sent, encoding: .utf8)?.contains(key) == false)
    }

    @Test func bodyCarriesTheContractFieldsInSnakeCase() throws {
        let req = try #require(MachineHeartbeat.makeRequest(
            baseURL: "https://corveil.example", apiKey: key, machineID: machineID,
            body: body(workspaces: ["b", "a", "a", " "], agents: ["codex", "claude-code"])))
        let sent = try #require(req.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
        #expect(Set(json.keys) == ["label", "os", "arch", "crow_version", "always_on", "capabilities"])
        #expect(json["label"] as? String == "studio")
        #expect(json["os"] as? String == "macOS 26.2.0")
        #expect(json["arch"] as? String == "arm64")
        #expect(json["crow_version"] as? String == "1.2.3+abc1234")
        #expect(json["always_on"] as? Bool == true)
        let caps = try #require(json["capabilities"] as? [String: Any])
        // Deduplicated, blanks dropped, sorted.
        #expect(caps["workspaces"] as? [String] == ["a", "b"])
        #expect(caps["agent_kinds"] as? [String] == ["claude-code", "codex"])
        // No platform UUID or hardware hash rides along.
        #expect(json["hw"] == nil && json["platform_uuid"] == nil)
    }

    @Test func listsAreCutToCorveilsLimits() {
        let many = (0..<100).map { "ws\($0)" }
        let kinds = (0..<30).map { "agent\($0)" }
        let out = MachineHeartbeat.normalized(body(workspaces: many, agents: kinds))
        #expect(out.capabilities.workspaces.count == MachineHeartbeat.maxWorkspaces)
        #expect(out.capabilities.agentKinds.count == MachineHeartbeat.maxAgentKinds)
    }

    @Test func theDispatchPollerAdvertisesWhatTheHeartbeatSends() {
        // Corveil checks a dispatch claim against the last heartbeat, so the
        // poller's caps must be the same lists, cut the same way.
        let long = String(repeating: "a", count: MachineHeartbeat.maxWorkspaceNameBytes + 1)
        let many = (0..<100).map { "ws\($0)" } + [long, " ws1 ", "ws1"]
        let kinds = (0..<30).map { "agent\($0)" } + ["agent1"]
        let out = MachineHeartbeat.normalized(body(workspaces: many, agents: kinds))
        #expect(MachineHeartbeat.advertised(workspaces: many) == out.capabilities.workspaces)
        #expect(MachineHeartbeat.advertised(agentKinds: kinds) == out.capabilities.agentKinds)
    }

    @Test func anEntryOverCorveilsByteLimitIsLeftOutNotCut() throws {
        // Corveil 400s the whole heartbeat for one entry past its limit, which
        // counts UTF-8 bytes: 43 three-byte characters are 129.
        let atLimit = String(repeating: "a", count: MachineHeartbeat.maxWorkspaceNameBytes)
        let overASCII = String(repeating: "a", count: MachineHeartbeat.maxWorkspaceNameBytes + 1)
        let overCJK = String(repeating: "語", count: 43)
        let longKind = String(repeating: "k", count: MachineHeartbeat.maxAgentKindBytes + 1)
        let sent = body(workspaces: ["Corveil", atLimit, overASCII, overCJK, "Corveil"],
                        agents: ["codex", longKind])

        let out = MachineHeartbeat.normalized(sent)
        #expect(out.capabilities.workspaces == ["Corveil", atLimit])
        #expect(out.capabilities.agentKinds == ["codex"])

        let left = MachineHeartbeat.tooLong(sent)
        #expect(left.workspaces == [overASCII, overCJK].sorted())
        #expect(left.agentKinds == [longKind])

        // The request still goes out, with the rest of the list.
        let req = try #require(MachineHeartbeat.makeRequest(
            baseURL: "https://corveil.example", apiKey: key, machineID: machineID, body: sent))
        let data = try #require(req.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let caps = try #require(json["capabilities"] as? [String: Any])
        #expect(caps["workspaces"] as? [String] == ["Corveil", atLimit])
    }

    @Test func requestIsNilWhenMisconfigured() {
        #expect(MachineHeartbeat.makeRequest(baseURL: "", apiKey: key, machineID: machineID, body: body()) == nil)
        #expect(MachineHeartbeat.makeRequest(baseURL: "https://c.example", apiKey: " ", machineID: machineID, body: body()) == nil)
        #expect(MachineHeartbeat.makeRequest(baseURL: "https://c.example", apiKey: key, machineID: "../etc", body: body()) == nil)
        #expect(MachineHeartbeat.makeRequest(baseURL: "ftp://c.example", apiKey: key, machineID: machineID, body: body()) == nil)
        #expect(MachineHeartbeat.makeRequest(baseURL: "not a url", apiKey: key, machineID: machineID, body: body()) == nil)
    }

    @Test func classifiesCorveilsAnswers() {
        let disabled = Data(#"{"error":{"message":"This feature is not enabled for your organization.","type":"feature_disabled"}}"#.utf8)
        let notFound = Data(#"{"error":{"message":"not found","type":"not_found"}}"#.utf8)
        let invalid = Data(#"{"error":{"message":"Invalid request body","type":"invalid_request"}}"#.utf8)
        #expect(MachineHeartbeat.classify(status: 200, body: Data()) == .ok)
        #expect(MachineHeartbeat.classify(status: 201, body: Data()) == .ok)
        // Corveil's gate answers 404; 403 is accepted too.
        #expect(MachineHeartbeat.classify(status: 404, body: disabled) == .featureDisabled)
        #expect(MachineHeartbeat.classify(status: 403, body: disabled) == .featureDisabled)
        #expect(MachineHeartbeat.classify(status: 404, body: notFound) == .rejected(status: 404, message: "not found"))
        #expect(MachineHeartbeat.classify(status: 403, body: Data()) == .rejected(status: 403, message: nil))
        #expect(MachineHeartbeat.classify(status: 409, body: Data()) == .conflict)
        #expect(MachineHeartbeat.classify(status: 400, body: invalid)
            == .rejected(status: 400, message: "Invalid request body"))
        #expect(MachineHeartbeat.classify(status: 401, body: Data("<html>".utf8)) == .rejected(status: 401, message: nil))
        #expect(MachineHeartbeat.classify(status: 429, body: Data()) == .transient(status: 429, message: nil))
        #expect(MachineHeartbeat.classify(status: 503, body: Data()) == .transient(status: 503, message: nil))
        #expect(MachineHeartbeatResult.featureDisabled.pauses)
        #expect(MachineHeartbeatResult.conflict.pauses)
        #expect(!MachineHeartbeatResult.transient(status: 503, message: nil).pauses)
    }

    @Test func errorMessagesDropControlCharactersAndAreBounded() {
        let long = String(repeating: "x", count: 500)
        let body = Data("{\"error\":{\"message\":\"bad\\u0007\\n\(long)\",\"type\":\"x\"}}".utf8)
        guard case .rejected(_, let message?) = MachineHeartbeat.classify(status: 400, body: body) else {
            Issue.record("expected a rejected result with a message"); return
        }
        #expect(message.count == 200)
        #expect(!message.contains("\n"))
    }

    @Test func backoffDoublesFromTheIntervalUpToFifteenMinutes() {
        #expect(MachineHeartbeat.delay(afterFailures: 0) == 30)
        #expect(MachineHeartbeat.delay(afterFailures: 1) == 60)
        #expect(MachineHeartbeat.delay(afterFailures: 2) == 120)
        #expect(MachineHeartbeat.delay(afterFailures: 4) == 480)
        #expect(MachineHeartbeat.delay(afterFailures: 5) == 900)
        #expect(MachineHeartbeat.delay(afterFailures: 50) == 900)
    }

    @Test func redactingRemovesEverySecret() {
        let text = "failed for Bearer \(key) at \(key)"
        #expect(MachineHeartbeat.redacting(text, [key, ""]) == "failed for Bearer [redacted] at [redacted]")
    }
}
