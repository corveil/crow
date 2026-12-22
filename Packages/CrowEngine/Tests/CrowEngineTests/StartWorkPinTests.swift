import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// crow#1824: a Corveil dispatch run's `start-work` is pinned to the workspace
/// the run was approved for. Placement still decides; a pin only refuses.
@Suite("Start work: a pinned workspace (crow#1824)")
struct StartWorkPinTests {
    static let url = "https://github.com/acme/api/issues/45"

    /// Beta claims acme/api but holds no clone of it; Corveil holds the only
    /// clone, so step 2 places the ticket in Corveil.
    func runner(_ fake: FakeStartWorkIO) -> StartWorkRunner {
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(name: "Corveil"), WorkspaceInfo(name: "Beta", alwaysInclude: ["acme/api"])]
        return StartWorkRunner(devRoot: "/dev", config: config, io: fake.io, claims: StartWorkClaims())
    }

    @Test func aPinThePlacementDoesntMatchSetsNothingUp() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [StartWorkRunnerTests.ok]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url, workspace: "Beta"))
        #expect(result["status"] == .string("error"))
        #expect(result["step"] == .string("workspace_pin"))
        // The workspace it would have used isn't named.
        #expect(result["message"]?.stringValue?.contains("Corveil") == false)
        #expect(result["partial"] == .object([:]))
        #expect(fake.call(0).isEmpty)
    }

    @Test func aPinThatMatchesWithoutCaseRunsAsBefore() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [StartWorkRunnerTests.ok]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url, workspace: "corveil"))
        #expect(result["status"] == .string("ok"))
        #expect(StartWorkRunnerTests.value(fake.call(0), "--workspace") == "Corveil")
    }

    @Test func theDispatcherPassesThePinAndOpensNoManagerWhenItRefuses() async {
        let seen = PinRecorder()
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(name: "Corveil"), WorkspaceInfo(name: "Beta", alwaysInclude: ["acme/api"])]
        let fixed = config
        let dispatcher = DeterministicDispatcher(io: .init(
            run: { request in
                await seen.add(request)
                return StartWorkRunner.errorJSON(
                    StartWorkFailure("workspace_pin", "would be set up elsewhere"), retries: [])
            },
            sessionName: { _ in nil },
            notify: { _, _, _ in },
            config: { fixed },
            createManager: { _, _, _ in
                await seen.managerOpened()
                return DispatchFallbackManager(id: UUID(), name: "setup")
            },
            log: { _ in }))
        let outcome = await dispatcher.dispatch(DispatchRequest(url: Self.url, origin: .mcp, workspace: "Beta"))
        #expect(await seen.requests.map(\.workspace) == ["Beta"])
        #expect(outcome?.fallbackManager == nil)
        #expect(outcome?.noFallbackReason == DispatchFallback.skipReason(step: "workspace_pin"))
        #expect(await seen.managers == 0)
    }
}

actor PinRecorder {
    private(set) var requests: [StartWorkRequest] = []
    private(set) var managers = 0
    func add(_ request: StartWorkRequest) { requests.append(request) }
    func managerOpened() { managers += 1 }
}
