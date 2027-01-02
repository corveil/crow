import CrowCore
import Foundation
import Testing

/// ADR 0057: a workspace gateway's Corveil machine key. Every key is a fake.
@Suite("Corveil machine key (ADR 0057)")
struct CorveilMachineKeyTests {
    static let key = "crv_machine_" + String(repeating: "0f", count: 24)

    static func gateway(_ machineKey: String?, base: String = "https://corveil.example") -> WorkspaceGateway {
        WorkspaceGateway(baseURL: base, customHeaders: ["x-citadel-api-key": "sk-citadel-TESTTESTTEST"],
                         machineKey: machineKey)
    }

    @Test func onlyAWholeMachineKeyOrAReferenceCanBeStored() {
        #expect(CorveilMachineKey.storageProblem(Self.key) == nil)
        #expect(CorveilMachineKey.storageProblem("  \(Self.key)\n") == nil)
        #expect(CorveilMachineKey.storageProblem("op://Vault/Item/key") == nil)
        for bad in ["", "  ", "crv_machine_", String(Self.key.dropLast()), Self.key + "0", Self.key + "\n" + Self.key,
                    "crv_machine_" + String(repeating: "zz", count: 24), "sk-citadel-TESTTESTTEST",
                    "Bearer \(Self.key)", "crv_run_TESTTESTTESTTEST"] {
            let problem = CorveilMachineKey.storageProblem(bad)
            #expect(problem != nil, "\(bad)")
            // The value may be another secret: never quoted.
            if bad.count > 20 { #expect(problem?.contains(bad) == false) }
        }
    }

    @Test func aConfigWithoutOneReadsAndWritesAsBefore() throws {
        let plain = try JSONEncoder().encode(Self.gateway(nil))
        #expect(!String(decoding: plain, as: UTF8.self).contains("machineKey"))
        #expect(try JSONDecoder().decode(WorkspaceGateway.self, from: plain).machineKey == nil)
        let with = try JSONEncoder().encode(Self.gateway(Self.key))
        #expect(try JSONDecoder().decode(WorkspaceGateway.self, from: with) == Self.gateway(Self.key))
    }

    /// A hand-edited value must not read as "no machine key": dispatch would
    /// go back to the full-access key without a word.
    @Test func aValueThatIsntAStringIsSetButUnusable() throws {
        func decoded(_ value: String) throws -> WorkspaceGateway {
            try JSONDecoder().decode(WorkspaceGateway.self, from: Data(
                #"{"baseURL":"https://c.example","customHeaders":{"a":"b"},"machineKey":\#(value)}"#.utf8))
        }
        #expect(try decoded("12").machineKey == "")
        #expect(try decoded("{}").machineKey == "")
        #expect(try decoded("null").machineKey == nil)
    }

    @Test func theBrowserNeverGetsItAndCantChangeIt() throws {
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(name: "Acme", gateway: Self.gateway(Self.key))]
        config.managerGateway = Self.gateway(Self.key)
        let sent = SettingsSecrets.strippedForTransport(config)
        #expect(!String(decoding: try JSONEncoder().encode(sent), as: UTF8.self).contains("crv_machine"))
        #expect(sent.workspaces[0].gateway?.machineKey == "")

        // Saved back as it was sent, or with a key of its own: the stored one stays.
        var edited = sent
        #expect(SettingsSecrets.preservingSecrets(incoming: edited, current: config).workspaces[0].gateway
            == config.workspaces[0].gateway)
        edited.workspaces[0].gateway?.machineKey = "op://Elsewhere/x/y"
        #expect(SettingsSecrets.preservingSecrets(incoming: edited, current: config).workspaces[0].gateway?.machineKey
            == Self.key)
    }

    @Test func itStaysWithItsCorveilOnly() {
        let stored = Self.gateway(Self.key)
        #expect(Self.gateway(nil).carryingMachineKey(from: stored).machineKey == Self.key)
        #expect(Self.gateway(nil, base: "https://corveil.example/").carryingMachineKey(from: stored).machineKey == Self.key)
        let moved = Self.gateway(nil, base: "https://elsewhere.example").carryingMachineKey(from: stored)
        #expect(moved.machineKey == nil)
        // A rotated gateway key keeps it.
        #expect(stored.rewritingGatewayKey(from: "sk-citadel-TESTTESTTEST", to: "sk-citadel-TESTROTATED").machineKey == Self.key)
    }
}
