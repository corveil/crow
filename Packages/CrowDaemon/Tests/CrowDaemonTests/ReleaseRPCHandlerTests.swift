import CrowCore
import CrowEngine
import CrowIPC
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

    func handlers() -> [String: CommandRouter.Handler] {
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
        return makeReleaseHandlers(releases: ReleaseRPC(store: ReleaseStore(directory: folder), planner: planner))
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

    /// Nothing an agent can call approves a release (ADR 0046).
    @Test func noMethodTagsApprovesOrDeploys() {
        let words = ["tag", "approve", "deploy", "push", "rollback"]
        for method in makeReleaseHandlers(releases: nil).keys {
            #expect(!words.contains { method.contains($0) }, "\(method)")
        }
    }
}
