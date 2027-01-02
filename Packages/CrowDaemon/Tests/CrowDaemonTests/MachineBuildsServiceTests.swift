import CrowCore
import CrowIPC
@testable import CrowDaemon
import Foundation
import Testing

@Suite struct MachineBuildsServiceTests {
    private static let mine = BuildInfo(version: "1.0", gitSha: "aaaaaaa", buildDate: "2027-01-01")

    private static func peer(_ id: String, _ label: String, _ build: String, reachable: Bool = true) -> JSONValue {
        .object(["machine_id": .string(id), "label": .string(label), "build": .string(build), "reachable": .bool(reachable),
                 "last_ok_at": .string("2027-01-02T10:00:00Z")])
    }

    private static func registered(_ id: String, _ label: String, _ build: String, seen: String = "2027-01-02T09:00:00Z") -> [String: JSONValue] {
        ["machine_uid": .string(id), "label": .string(label), "crow_version": .string(build), "online": .bool(true), "last_seen_at": .string(seen)]
    }

    private final class Asked: @unchecked Sendable { var builds: [[String]] = []; var tailnet = 0 }

    private static func service(
        peers: [JSONValue] = [], others: [JSONValue] = [], rows: [[String: JSONValue]] = [], errors: [String] = [],
        tailscaleError: String? = nil, dates: [String: String] = [:], enabled: Bool = true, asked: Asked = Asked()
    ) -> MachineBuildsService {
        MachineBuildsService(
            build: mine, this: { ("ME", "Desk") },
            tailnet: { _ in
                asked.tailnet += 1
                return ["peers": .array(peers), "others": .array(others),
                        "tailscale": .object(["error": tailscaleError.map(JSONValue.string) ?? .null])]
            },
            corveil: { _ in (rows, errors) },
            compare: { builds, _ in
                asked.builds.append(builds.map(\.gitSha))
                return builds.map { build in
                    guard let date = dates[build.gitSha] else {
                        return VersionUpdateStatus(state: .upToDate, localVersion: build.version, localSha: build.gitSha, buildDate: "", behindBy: 0)
                    }
                    return VersionUpdateStatus(
                        state: .behind, localVersion: build.version, localSha: build.gitSha, buildDate: "", localDate: date, behindBy: 40)
                }
            },
            enabled: { enabled }, now: { Date(timeIntervalSince1970: 1_798_884_000) })  // 2 January 2027
    }

    private func machines(_ result: [String: JSONValue]) -> [[String: JSONValue]] {
        (result["machines"]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    @Test func itJoinsTailscaleAndCorveilByMachine() async {
        let result = await Self.service(
            peers: [Self.peer("ONE", "Studio", "1.0+bbbbbbb"), Self.peer("TWO", "Attic", "1.0+ccccccc", reachable: false)],
            rows: [Self.registered("one", "Studio", "0.9+ddddddd"), Self.registered("two", "Attic", "0.9+eeeeeee"), Self.registered("me", "Desk", "1.0+aaaaaaa")]
        ).list()
        let rows = machines(result)
        #expect(rows.map { $0["label"] } == ["Desk", "Attic", "Studio"].map(JSONValue.string))
        #expect(rows[0]["this_machine"] == .bool(true) && rows[0]["state"] == .string("up_to_date"))
        // A peer that answers now beats the heartbeat; one that doesn't, doesn't.
        #expect(rows[2]["sha"] == .string("bbbbbbb") && rows[1]["sha"] == .string("eeeeeee"))
        #expect(rows[2]["sources"] == .array([.string("corveil"), .string("tailscale")]))
    }

    @Test func anOldBuildIsStaleAndANewOneIsOnlyBehind() async {
        let service = Self.service(
            peers: [Self.peer("one", "Studio", "0.9+bbbbbbb"), Self.peer("two", "Attic", "1.0+ccccccc")],
            dates: ["bbbbbbb": "2026-12-01", "ccccccc": "2027-01-01", "aaaaaaa": "2026-12-01"])
        let rows = machines(await service.list())
        #expect(rows.map { $0["stale"] } == [.bool(true), .bool(false), .bool(true)])
        #expect(rows[1]["state"] == .string("behind") && rows[1]["behind_by"] == .int(40))
        // This machine has its own line in the banner.
        #expect(await service.staleMachines().arrayValue?.compactMap { $0.objectValue?["label"] } == [.string("Studio")])
    }

    @Test func oneSourceThatFailsHidesNothing() async {
        let result = await Self.service(
            others: [
                .object(["node": .string("den"), "online": .bool(true), "reason": .string("not_crow")]),
                .object(["node": .string("desk"), "online": .bool(true), "reason": .string("this_machine_id")]),
            ],
            rows: [Self.registered("one", "Studio", "nonsense")], errors: ["https://gateway.example: no answer"], tailscaleError: "not running"
        ).list()
        let rows = machines(result)
        #expect(rows.count == 2 && rows[1]["state"] == .string("unknown") && rows[1]["sha"] == .null)
        #expect(rows[1]["reason"]?.stringValue?.contains("didn't say") == true)
        #expect(result["errors"] == .array([.string("https://gateway.example: no answer"), .string("Tailscale: not running")]))
        #expect(result["unknown"]?.arrayValue?.compactMap { $0.objectValue?["node"] } == [.string("den")])
    }

    @Test func itKeepsAnAnswerAndAsksGitHubOncePerBuild() async {
        let asked = Asked()
        let service = Self.service(
            peers: [Self.peer("one", "A", "1.0+bbbbbbb"), Self.peer("two", "B", "1.0+bbbbbbb")], asked: asked)
        _ = await service.list()
        _ = await service.list()
        #expect(asked.tailnet == 1 && asked.builds == [["aaaaaaa", "bbbbbbb"]])
        _ = await service.list(refresh: true)
        #expect(asked.tailnet == 2)
    }

    @Test func withTheVersionCheckOffGitHubIsntAsked() async {
        let asked = Asked()
        let service = Self.service(enabled: false, asked: asked)
        let rows = machines(await service.list())
        #expect(asked.builds.isEmpty && rows[0]["sha"] == .string("aaaaaaa") && rows[0]["state"] == .string("unknown"))
    }

    @Test func aBuildIsAVersionAndAHash() {
        #expect(MachineBuildsService.parse("0.6.0+abc1234")?.gitSha == "abc1234")
        #expect(MachineBuildsService.parse("1.0+rc+abc1234")?.version == "1.0+rc")
        for text in ["", "0.6.0", "0.6.0+dev", "0.6.0+../../x", "unknown+unknown"] { #expect(MachineBuildsService.parse(text) == nil) }
    }
}
