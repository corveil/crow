import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `release-*` through the handlers (crow#2015). ``ReleaseRPC``'s own suites
/// are in CrowEngine; this is the wiring. git and GitHub are fakes.
@Suite("Release RPC (crow#2015)")
struct ReleaseRPCHandlerTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("release-rpc-\(UUID().uuidString)")
    static let sha = String(repeating: "a", count: 40)
    static let tagged = String(repeating: "b", count: 40)

    func handlers(approving: Bool = false) -> [String: CommandRouter.Handler] {
        let planner = ReleasePlanner(io: .init(
            clone: { _ in "/clone" },
            git: { _, args in
                switch args.first {
                case "ls-remote": """
                    ref: refs/heads/main\tHEAD
                    \(Self.sha)\tHEAD
                    \(Self.sha)\trefs/heads/main
                    \(Self.tagged)\trefs/tags/v0.5.0

                    """
                case "rev-parse": args.last?.hasPrefix(Self.tagged) == true ? Self.tagged : Self.sha
                case "rev-list": args.contains("--count") ? "1\n" : "\(Self.sha)\n\(Self.tagged)\n"
                case "log": "\(Self.sha)\tFix a typo\n"
                default: ""
                }
            },
            gh: { _ in #"{"data":{"repository":{"nameWithOwner":"acme/api","c0":{"associatedPullRequests":{"nodes":[]}}}}}"# }))
        return makeReleaseHandlers(releases: ReleaseRPC(
            store: ReleaseStore(directory: folder), planner: planner, approving: { approving }))
    }

    @Test func aPlanIsRecordedAndFoundAgain() async throws {
        let id: JSONValue = .string("acme/api@v0.6.0")
        let planned = try await handlers()["release-plan"]!(["release": id])
        #expect(planned["release"]?.objectValue?["commit"] == .string(Self.sha))
        let read = try await handlers()["release-get"]!(["release": id])
        #expect(read["release"] == planned["release"])
        let list = try await handlers()["release-list"]!([:])
        #expect(list["releases"]?.arrayValue?.first?.objectValue?["change_count"] == .int(1))
    }

    /// What a session noted is on the release's card (crow#2017).
    @Test func aNoteIsOnTheCard() async throws {
        let id: JSONValue = .string("acme/api@v0.6.0")
        _ = try await handlers()["release-plan"]!(["release": id])
        let noted = try await handlers()["release-note"]!([
            "release": id, "kind": .string("check"), "name": .string("CI"), "result": .string("passed"),
        ])
        let release = noted["release"]?.objectValue
        #expect(release?["notes"]?.arrayValue?.count == 1)
        #expect(release?["card"]?.objectValue?["headline"] == .string("Ready to tag"))
    }

    @Test func aRefusalIsInvalidParams() async throws {
        let error = await #expect(throws: DaemonRPCError.self) {
            _ = try await handlers()["release-recipe-set"]!([
                "repo": .string("acme/api"), "recipe": .object(["tag_starts": .array([]), "live": .array([.string("ls")])]),
            ])
        }
        #expect(error?.rpcErrorCode == RPCErrorCode.invalidParams)
        #expect(error?.localizedDescription.contains("never runs a command") == true)
    }

    @Test func aRouterWithoutRecordsAnswersWithAnError() async {
        for (method, handler) in makeReleaseHandlers(releases: nil) {
            await #expect(throws: DaemonRPCError.self, "\(method)") { _ = try await handler([:]) }
        }
    }

    /// `POST /rpc` and the Unix socket, so the CLI and an agent, are refused
    /// (crow#2016).
    @Test func onlyTheWebUIAllowsAVersionURL() async throws {
        let url = "https://api.example.com/version"
        let handlers = handlers()
        _ = try await handlers["release-recipe-set"]!([
            "repo": .string("acme/api"),
            "recipe": .object([
                "tag_starts": .array([.object(["workflow": .string("d.yml"), "does": .string("Deploys")])]),
                "deploy": .object(["kind": .string("github_job"), "workflow": .string("d.yml"), "job": .string("D")]),
                "live": .array([.object(["kind": .string("version_url"), "url": .string(url)])]),
                "lane": .string("acme-prod"),
            ]),
        ])
        let params: [String: JSONValue] = ["repo": .string("acme/api"), "url": .string(url), "allowed": .bool(true)]
        func allowed() async throws -> JSONValue? {
            try await handlers["release-urls"]!([:])["urls"]?.arrayValue?.first?.objectValue?["allowed"]
        }
        let error = await #expect(throws: DaemonRPCError.self) { _ = try await handlers["release-version-url-allow"]!(params) }
        #expect(error?.localizedDescription.contains("web UI") == true)
        #expect(try await allowed() == .bool(false))
        _ = try await RPCCaller.$isWebUI.withValue(true) { try await handlers["release-version-url-allow"]!(params) }
        #expect(try await allowed() == .bool(true))
    }

    /// The card and the Inbox read their lines from `list-sessions` (crow#2017).
    @Test @MainActor func listSessionsHasTheReleasesSessionsWorkOn() async throws {
        let session = UUID().uuidString
        _ = try await handlers()["release-plan"]!(["release": .string("acme/api@v0.6.0"), "session": .string(session)])
        let devRoot = FileManager.default.temporaryDirectory.appendingPathComponent("release-rows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: devRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: devRoot) }
        func rows(_ releases: ReleaseRPC?) async -> [JSONValue]? {
            let router = makeCommandRouter(
                appState: AppState(), store: JSONStore.temporary(), git: GitManager(), devRoot: devRoot.path, cockpit: nil,
                releases: releases)
            return await router.handle(request: JSONRPCRequest(id: 1, method: "list-sessions")).result?["releases"]?.arrayValue
        }
        let row = await rows(ReleaseRPC(
            store: ReleaseStore(directory: folder), planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" }))))?
            .first?.objectValue
        #expect(row?["id"] == .string("acme/api@v0.6.0"))
        #expect(row?["session_id"]?.stringValue?.lowercased() == session.lowercased())
        #expect(row?["headline"] == .string("Being planned"))
        #expect(row?["waits_on_you"] == .null)
        #expect(await rows(nil) == [])
    }

    // MARK: Approving (crow#2018)

    static let cardOnly = ["release-approve", "release-tag-cancel", "release-stop", "release-choose", "release-close", "release-later-answer"]

    /// Nothing an agent can call approves a release (ADR 0046): what does
    /// answers only the web UI, and has neither a verb nor an MCP tool.
    @Test func whatApprovesHasNoVerbAndNoTool() throws {
        let words = ["tag", "approve", "deploy", "push", "rollback", "stop", "choose", "close", "rerun", "cancel", "answer"]
        let found = makeReleaseHandlers(releases: nil).keys.filter { method in words.contains { method.contains($0) } }
        // The session writes a roll-back down. That approves and runs nothing.
        #expect(Set(found) == Set(Self.cardOnly + ["release-rollback"]))
        for method in Self.cardOnly {
            let row = try #require(ParityLedger.rpcMethods.first { $0.method == method })
            #expect(row.coverage.exemptionReason?.contains("operator's yes") == true && row.mcp == .none, "\(method)")
            // A signed-in phone may.
            #expect(RPCWebSocketHandler.localOnlyDenial(for: JSONRPCRequest(id: 1, method: method), devRoot: folder.path) == nil)
            #expect(RPCLanePolicy.lane(for: JSONRPCRequest(id: 1, method: method, params: ["release": .string("acme/api@v1")])) != nil)
        }
    }

    /// `POST /rpc`, the Unix socket and MCP: the CLI and an agent.
    @Test func onlyTheWebUIApproves() async throws {
        let id: JSONValue = .string("acme/api@v0.6.0")
        let handlers = handlers(approving: true)
        _ = try await handlers["release-recipe-set"]!(["repo": .string("acme/api"), "recipe": .object(["tag_starts": .array([])])])
        let planned = try await handlers["release-plan"]!(["release": id])
        let offer = try #require(planned["release"]?.objectValue?["card"]?.objectValue?["approvals"]?.objectValue?["offers"]?
            .arrayValue?.first?.objectValue)
        #expect(offer["id"] == .string("recipe-1"))
        let params: [String: JSONValue] = ["release": id, "id": offer["id"]!, "shown": offer["shown"]!, "stopped": .bool(true), "reason": .string("x")]
        for method in Self.cardOnly {
            let error = await #expect(throws: DaemonRPCError.self) { _ = try await handlers[method]!(params) }
            #expect(error?.localizedDescription.contains("release's card") == true, "\(method)")
        }
        let after = try await handlers["release-get"]!(["release": id])["release"]?.objectValue
        #expect(after?["approvals"] == .array([]) && after?["stopped"] == .null)

        let answer = try await RPCCaller.$isWebUI.withValue(true) { try await handlers["release-approve"]!(params) }
        #expect(answer["approved"] == .bool(true))
        #expect(try await handlers["release-recipe-get"]!(["repo": .string("acme/api")])["status"] == .string("approved"))
    }

    /// A hold from the card tells the session; the CLI's comes from the session.
    @Test func aHoldFromTheCardTellsTheSession() async throws {
        let id: JSONValue = .string("acme/api@v0.6.0")
        let handlers = handlers(approving: true)
        _ = try await handlers["release-plan"]!(["release": id, "session": .string(UUID().uuidString)])
        func messages() throws -> Int {
            try ReleaseStore(directory: folder).transaction { try $0.record(ReleaseID("acme/api@v0.6.0"))?.messages?.count ?? 0 }
        }
        _ = try await handlers["release-hold"]!(["release": id, "reason": .string("Wait")])
        #expect(try messages() == 0)
        _ = try await RPCCaller.$isWebUI.withValue(true) {
            try await handlers["release-hold"]!(["release": id, "reason": .string("Wait for legal")])
        }
        #expect(try messages() == 1)
    }
}
