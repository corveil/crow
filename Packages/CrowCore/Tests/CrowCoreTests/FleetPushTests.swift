import Foundation
import Testing
@testable import CrowCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// crow#1825: the live-state push's pure parts.
@Suite("Fleet push request")
struct FleetPushTests {
    static let machineID = "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F"
    static let key = "sk-citadel-TESTTESTTEST"

    @Test("On only with machines.fleet and machines.identity both on")
    func needsBothFlags() throws {
        var config = AppConfig()
        #expect(!FleetPush.isOn(in: config))
        try ExperimentFlags.startTrial(.machinesFleet, now: Date(), in: &config)
        #expect(!FleetPush.isOn(in: config))
        try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &config)
        #expect(FleetPush.isOn(in: config))
        ExperimentFlags.turnOff(.machinesFleet, in: &config)
        #expect(!FleetPush.isOn(in: config))
    }

    @Test("The flag is registered, off by default, global, and owned")
    func flagSpec() {
        let spec = ExperimentSpec.machinesFleet
        #expect(spec.key == "machines.fleet")
        #expect(spec.issue == 1825)
        #expect(spec.scope == .global)
        #expect(spec.metric.contains("Crows page"))
        #expect(ExperimentRegistry.all.contains { $0.key == spec.key })
        #expect(!ExperimentFlags.isOn(.machinesFleet, in: AppConfig()))
    }

    @Test("PUT to the machine's sessions route, the key as a bearer, the body as is")
    func request() throws {
        let body = Data(#"{"sessions":[]}"#.utf8)
        let request = try #require(FleetPush.makeRequest(
            baseURL: " https://corveil.example/ ", apiKey: Self.key + "\n", machineID: Self.machineID, body: body))
        #expect(request.httpMethod == "PUT")
        #expect(request.url?.absoluteString == "https://corveil.example/api/crow/machines/\(Self.machineID)/sessions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.key)")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.httpBody == body)
        #expect(request.timeoutInterval == 15)
    }

    @Test("No request for a blank or non-http base, a blank key, or a machine id that isn't a UUID")
    func noRequest() {
        let body = Data("{}".utf8)
        #expect(FleetPush.makeRequest(baseURL: "  ", apiKey: Self.key, machineID: Self.machineID, body: body) == nil)
        #expect(FleetPush.makeRequest(baseURL: "ftp://corveil.example", apiKey: Self.key, machineID: Self.machineID, body: body) == nil)
        #expect(FleetPush.makeRequest(baseURL: "https://corveil.example", apiKey: " ", machineID: Self.machineID, body: body) == nil)
        #expect(FleetPush.makeRequest(baseURL: "https://corveil.example", apiKey: Self.key, machineID: "../x", body: body) == nil)
    }

    @Test("feature_disabled pauses; a 409 is an ordinary rejection; a bare 403 and a 413 are rejections")
    func classify() {
        let disabled = Data(#"{"error":{"message":"off","type":"feature_disabled"}}"#.utf8)
        #expect(FleetPush.classify(status: 200, body: Data()) == .ok)
        #expect(FleetPush.classify(status: 404, body: disabled) == .featureDisabled)
        #expect(FleetPush.classify(status: 403, body: disabled) == .featureDisabled)
        let denied = Data(#"{"error":{"message":"machine not registered","type":"permission_denied"}}"#.utf8)
        #expect(FleetPush.classify(status: 403, body: denied) == .rejected(status: 403, message: "machine not registered"))
        #expect(FleetPush.classify(status: 409, body: Data(#"{"error":{"message":"x"}}"#.utf8))
            == .rejected(status: 409, message: "x"))
        if case .rejected(status: 413, _) = FleetPush.classify(status: 413, body: Data()) {} else {
            Issue.record("413 should be a rejection")
        }
        if case .transient = FleetPush.classify(status: 503, body: Data()) {} else {
            Issue.record("503 should be transient")
        }
    }
}
