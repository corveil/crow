import CrowCore
import Foundation
import Testing
@testable import CrowPersistence

/// crow#1821: `machine.json` is minted once, reused across crowd restarts, and
/// replaced when it was copied from other hardware. Every store here writes to
/// its own temp directory (ADR 0012).
@Suite("Machine identity store (crow#1821)")
struct MachineIdentityStoreTests {
    private let platformUUID = "0F3C9A2E-1B4D-4E6F-9A7B-8C9D0E1F2A3B"

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-machine-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(MachineIdentityStore.fileName)
    }

    private func store(_ url: URL, platform: String?, logs: LogLines = LogLines()) -> MachineIdentityStore {
        MachineIdentityStore(url: url, platformUUID: { platform }, log: { logs.append($0) })
    }

    @Test func mintedOnceAndReusedAcrossRestarts() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let logs = LogLines()
        let first = store(url, platform: platformUUID, logs: logs).current()
        #expect(UUID(uuidString: first.machineID) != nil)
        #expect(logs.lines.count == 1)
        #expect(logs.lines.first?.contains("minted machine id \(first.machineID)") == true)

        // A "restart": a new store over the same file keeps the id and logs nothing.
        let restartLogs = LogLines()
        let second = store(url, platform: platformUUID, logs: restartLogs).current()
        #expect(second == first)
        #expect(restartLogs.lines.isEmpty)
    }

    @Test func fileIsOwnerOnlyAndNeverHoldsThePlatformUUID() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let record = store(url, platform: platformUUID).current()
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.localizedCaseInsensitiveContains(platformUUID))
        #expect(record.hw == MachineIdentity.hardwareHash(platformUUID: platformUUID))
        #expect(text.contains(record.hw))
        // No temp file is left beside it.
        let siblings = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(siblings == [MachineIdentityStore.fileName])
    }

    /// ADR 0056: the Tailscale switch stays with the machine.
    @Test func theTailscaleSwitchIsKeptHereAndNotOnACopy() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let here = TailscaleServeSettings.Tailnet(name: "example.ts.net", nodeID: "n1")
        let on = TailscaleServeSettings(
            enabled: true, tailnet: here, routes: [.init(tailnet: here, port: 8443, crowdPort: 8787)])
        try store(url, platform: platformUUID).updateTailscale { $0 = on }
        #expect(store(url, platform: platformUUID).current().tailscale == on)
        // Off with a route left is kept, and with none there is nothing to keep.
        let again = store(url, platform: platformUUID)
        try again.updateTailscale { $0.enabled = false }
        #expect(again.current().tailscale?.routes == on.routes)
        try again.updateTailscale { $0.routes = [] }
        #expect(store(url, platform: platformUUID).current().tailscale == nil)
        try again.updateTailscale { $0 = on }
        #expect(store(url, platform: "another-machine").current().tailscale == nil)
        // A block that can't be read is off, not a new machine id.
        let id = store(url, platform: "another-machine").current().machineID
        try #"{"machine_id":"\#(id)","hw":"","tailscale":true}"#.write(to: url, atomically: true, encoding: .utf8)
        let odd = store(url, platform: "another-machine").current()
        #expect(odd.machineID == id && odd.tailscale == nil)
    }

    @Test func aCopyFromOtherHardwareGetsANewIdAndSaysSo() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // Minted on machine A, labelled there.
        let storeA = store(url, platform: "machine-a-platform-uuid")
        let original = storeA.current()
        try storeA.setLabel("laptop")

        // The same file, now read on machine B.
        let logs = LogLines()
        let onB = store(url, platform: platformUUID, logs: logs).current()
        #expect(onB.machineID != original.machineID)
        #expect(onB.label == nil)
        #expect(onB.hw == MachineIdentity.hardwareHash(platformUUID: platformUUID))
        #expect(logs.lines.contains { $0.contains("other hardware") && $0.contains(original.machineID) && $0.contains(onB.machineID) })

        // And B keeps its new id from then on.
        #expect(store(url, platform: platformUUID).current() == onB)
    }

    @Test func anUnreadableFileIsReplaced() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: url)
        let logs = LogLines()
        let record = store(url, platform: platformUUID, logs: logs).current()
        #expect(UUID(uuidString: record.machineID) != nil)
        #expect(logs.lines.contains { $0.contains("unreadable") })
        #expect(store(url, platform: platformUUID).current() == record)
    }

    @Test func labelIsStoredClearedAndValidated() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let s = store(url, platform: platformUUID)
        let id = s.current().machineID
        #expect(try s.setLabel("  Mac mini  ").label == "Mac mini")
        // Survives a restart, with the same id.
        let reread = store(url, platform: platformUUID).current()
        #expect(reread.label == "Mac mini")
        #expect(reread.machineID == id)
        #expect(throws: MachineIdentity.LabelError.controlCharacters) { try s.setLabel("a\tb") }
        #expect(s.current().label == "Mac mini")
        #expect(try s.setLabel("").label == nil)
        #expect(store(url, platform: platformUUID).current().label == nil)
    }

    @Test func dispatchOptInIsStoredBesideTheIdAndABadBlockReadsAsNone() throws {
        // crow#1824: `crow machine dispatch enable` writes into machine.json.
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let s = store(url, platform: platformUUID)
        let id = s.current().machineID
        let settings = MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work, .review], maxConcurrent: 3, perHour: 4,
            requireApproval: true)
        try s.setDispatch(settings)
        let reread = store(url, platform: platformUUID).current()
        #expect(reread.dispatch == settings)
        #expect(reread.machineID == id)

        // A dispatch block of the wrong shape never makes the file unreadable
        // (which would mint a new id): it reads as no opt-in.
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["dispatch"] = "garbage"
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let tolerant = store(url, platform: platformUUID).current()
        #expect(tolerant.machineID == id)
        #expect(tolerant.dispatch == nil)

        // A bad field inside the block falls back to its default.
        object["dispatch"] = ["enabled": true, "workspaces": ["Acme"], "kinds": ["work", "deploy"], "per_hour": "x"]
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let partial = try #require(store(url, platform: platformUUID).current().dispatch)
        #expect(partial.kinds == [.work])
        #expect(partial.perHour == MachineDispatchSettings.defaultPerHour)

        try s.setDispatch(nil)
        #expect(store(url, platform: platformUUID).current().dispatch == nil)
    }

    @Test func defaultURLIsScratchUnderTests() {
        // ADR 0012: a test process never touches the live Application Support.
        #expect(MachineIdentityStore.defaultURL.path.contains("crow-test-appsupport-"))
    }

    @Test func hostFactsAreReadable() {
        #expect(!MachineHost.shortHostName().isEmpty)
        #expect(!MachineHost.shortHostName().contains("."))
        #expect(MachineHost.osDescription().split(separator: " ").count == 2)
        #expect(["arm64", "x86_64"].contains(MachineHost.architecture()))
        _ = MachineHost.hasBattery()
        #if os(macOS)
        #expect(MachineHost.platformUUID() != nil)
        #endif
    }
}

final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.withLock { _lines } }
    func append(_ line: String) { lock.withLock { _lines.append(line) } }
}

/// crow#1832: the always-on override, this crowd's weights, and the live
/// host sample on whichever platform the tests run on (macOS here, Linux in CI).
@Suite("Machine picker store and host sample (crow#1832)")
struct MachinePickerStoreTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-machine-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(MachineIdentityStore.fileName)
    }

    @Test func alwaysOnAndWeightsAreKeptInMachineJSONAcrossRestarts() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MachineIdentityStore(url: url, platformUUID: { "hw" }, log: { _ in })
        let id = store.current().machineID
        try store.setAlwaysOn(true)
        try store.setWeight(.prefer, for: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")
        try store.setWeight(.manual, for: "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee")

        let again = MachineIdentityStore(url: url, platformUUID: { "hw" }, log: { _ in }).current()
        #expect(again.machineID == id)
        #expect(again.alwaysOn == true)
        // Keyed in lowercase, so either case finds it.
        #expect(again.weight(for: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee") == .prefer)
        #expect(again.weight(for: "BBBBBBBB-BBBB-4CCC-8DDD-EEEEEEEEEEEE") == .manual)

        // Normal (or nil) removes the entry; the last one gone drops the map.
        try store.setWeight(.normal, for: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        try store.setWeight(nil, for: "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        try store.setAlwaysOn(nil)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("weights") && !text.contains("always_on"))
        #expect(store.current().weights == nil)

        // A copy on other hardware keeps neither.
        try store.setAlwaysOn(false)
        try store.setWeight(.less, for: "cccccccc-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        let copied = MachineIdentityStore(url: url, platformUUID: { "other" }, log: { _ in }).current()
        #expect(copied.alwaysOn == nil && copied.weights == nil)
    }

    @Test func theLiveSampleReadsCoresCPUAndMemory() {
        #expect(MachineHost.cores() > 0)
        let ticks = MachineHost.cpuTicks()
        #expect(ticks != nil)
        if let ticks { #expect(ticks.total >= ticks.busy && ticks.total > 0) }
        let memory = MachineHost.memory()
        #expect(memory != nil)
        if let memory {
            #expect(memory.total > 0)
            #expect(memory.available >= 0 && memory.available <= memory.total)
        }
        // As crowd does: a reading at start, so the sample averages over a
        // span the counters have certainly moved in.
        let sampler = HostResourceSampler.live()
        sampler.prime()
        Thread.sleep(forTimeInterval: 1.1)
        let s = sampler.sample()
        #expect((s.cores ?? 0) > 0)
        #expect(s.cpuUtilization.map { (0...1).contains($0) } == true)
        #expect((s.memoryTotalBytes ?? 0) > 0)
        #expect(s.freeMemoryFraction != nil)
        #expect(s.sampledAt != nil)
        // Corveil accepts it as it is.
        #expect(s.clampedForCorveil() == s)
    }
}
