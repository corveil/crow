import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `start-work` (crow#1803): the RPC's params and that it answers with
/// `setup.sh`'s shape, against a temporary devRoot and a stub IO. Nothing
/// here reaches GitHub, git or `setup.sh` (ADR 0012).
@Suite("start-work RPC (crow#1803)")
struct StartWorkRPCHandlerTests {
    static let url = "https://github.com/acme/api/issues/45"

    func devRoot(workspaces: [WorkspaceInfo]) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("start-work-rpc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        var config = AppConfig()
        config.workspaces = workspaces
        try ConfigStore.saveConfig(config, devRoot: dir.path)
        return dir.path
    }

    /// Every read empty or failing, and no `setup.sh` run.
    static let offline = StartWorkIO(
        fetchIssue: { _, _ in .failure(StartWorkIOError("offline")) },
        signedInLogin: { _ in nil },
        defaultBranch: { _ in nil },
        openPRs: { _, _ in .success([]) },
        fetchPR: { _, _, _ in .failure(StartWorkIOError("offline")) },
        listClones: { _ in [] },
        readFile: { _ in nil },
        fileExists: { _ in false },
        writeFile: { _, _ in },
        git: { _, _ in .failure(StartWorkIOError("offline")) },
        runSetup: { _, _, _, _ in StartWorkSetupRun(exitCode: 99, stdout: "", stderr: "must not run") })

    @Test func paramsParse() throws {
        let plain = try startWorkRequest(["url": .string("  \(Self.url) ")])
        #expect(plain == StartWorkRequest(url: Self.url))
        let full = try startWorkRequest([
            "url": .string(Self.url), "explore": .bool(true), "unattended": .bool(true), "runtime": .string("sdk"),
        ])
        #expect(full == StartWorkRequest(url: Self.url, explore: true, unattended: true, runtime: "sdk"))
    }

    @Test func badParamsAreInvalidParams() {
        for params: [String: JSONValue] in [
            [:], ["url": .string("  ")], ["url": .int(3)],
            ["url": .string(Self.url), "explore": .string("yes")],
            ["url": .string(Self.url), "runtime": .string("tmux")],
        ] {
            #expect(throws: RPCError.self) { _ = try startWorkRequest(params) }
        }
    }

    @Test func aCascadeParsesAndRefusesWhatItCantRun() throws {
        let plain = try startWorkRequest(["url": .string(Self.url), "cascade": .bool(true)])
        #expect(plain == StartWorkRequest(url: Self.url, cascade: try EpicCascade()))
        let flags = try startWorkRequest([
            "url": .string(Self.url), "cascade": .bool(true), "cascade_flags": .string("--gate auto --wave 2"),
        ])
        #expect(flags.cascade?.flags == ["--gate", "auto", "--wave", "2"])
        #expect(try startWorkRequest(["url": .string(Self.url), "cascade": .bool(false)]).cascade == nil)
        for bad: [String: JSONValue] in [
            ["cascade": .string("yes")],
            ["cascade": .bool(true), "explore": .bool(true)],
            ["cascade": .bool(true), "cascade_flags": .string("--force")],
            ["cascade": .bool(true), "cascade_flags": .int(2)],
            ["cascade_flags": .string("--dry-run")],
        ] {
            #expect(throws: RPCError.self, "\(bad)") {
                _ = try startWorkRequest(bad.merging(["url": .string(Self.url)]) { a, _ in a })
            }
        }
    }

    @Test func anUnresolvableTicketIsAStructuredErrorNotAnRPCError() async throws {
        let root = try devRoot(workspaces: [WorkspaceInfo(name: "Corveil")])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let handlers = makeStartWorkHandlers(devRoot: root, io: Self.offline)
        let result = try await handlers["start-work"]!(["url": .string(Self.url)])
        #expect(result["status"] == .string("error"))
        #expect(result["step"] == .string("resolve_workspace"))
        #expect(result["partial"] == .object([:]))
    }

    @Test func aPullRequestURLIsRefusedAtParse() async throws {
        let root = try devRoot(workspaces: [WorkspaceInfo(name: "Corveil")])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let handlers = makeStartWorkHandlers(devRoot: root, io: Self.offline)
        let result = try await handlers["start-work"]!(["url": .string("https://github.com/acme/api/pull/46")])
        #expect(result["step"] == .string("parse_url"))
    }

    @Test func theLaneIsTheURL() {
        #expect(RPCLanePolicy.rules["start-work"] == .on("url"))
    }
}
