import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// Param decoding and response encoding for the `job-*` RPC handlers (CROW-604).
@Suite("Job RPC support")
struct JobRPCSupportTests {

    // MARK: - decodeSchedule

    @Test func decodeScheduleRoundTripsInterval() throws {
        let schedule = try JobRPC.decodeSchedule(
            .object(["type": .string("interval"), "seconds": .int(3600)])
        )
        #expect(schedule == .interval(seconds: 3600))
    }

    @Test func decodeScheduleRoundTripsDailyAt() throws {
        let schedule = try JobRPC.decodeSchedule(.object([
            "type": .string("dailyAt"),
            "hour": .int(9),
            "minute": .int(30),
            "weekdays": .array([.int(2), .int(6)]),
        ]))
        #expect(schedule == .dailyAt(hour: 9, minute: 30, weekdays: [2, 6]))
    }

    @Test func decodeScheduleRejectsMalformedShapes() {
        let bad: [JSONValue] = [
            .string("interval"),
            .object([:]),
            .object(["type": .string("weekly")]),
            .object(["type": .string("interval")]),  // missing seconds
        ]
        for value in bad {
            #expect(throws: RPCError.self) { _ = try JobRPC.decodeSchedule(value) }
        }
    }

    @Test func decodeScheduleRejectsOutOfRangeValues() {
        let bad: [JSONValue] = [
            .object(["type": .string("interval"), "seconds": .int(0)]),
            .object(["type": .string("dailyAt"), "hour": .int(24), "minute": .int(0), "weekdays": .array([])]),
            .object(["type": .string("dailyAt"), "hour": .int(9), "minute": .int(60), "weekdays": .array([])]),
            .object(["type": .string("dailyAt"), "hour": .int(9), "minute": .int(0), "weekdays": .array([.int(0)])]),
            .object(["type": .string("dailyAt"), "hour": .int(9), "minute": .int(0), "weekdays": .array([.int(8)])]),
        ]
        for value in bad {
            #expect(throws: RPCError.self) { _ = try JobRPC.decodeSchedule(value) }
        }
    }

    // MARK: - decodeName

    @Test func decodeNameTrimsWhitespace() throws {
        #expect(try JobRPC.decodeName(.string("  triage \n")) == "triage")
    }

    @Test func decodeNameRejectsMissingAndBlank() {
        #expect(throws: RPCError.self) { _ = try JobRPC.decodeName(nil) }
        #expect(throws: RPCError.self) { _ = try JobRPC.decodeName(.string("")) }
        #expect(throws: RPCError.self) { _ = try JobRPC.decodeName(.string("   ")) }
        #expect(throws: RPCError.self) { _ = try JobRPC.decodeName(.int(7)) }
    }

    // MARK: - validateRepoSlug

    @Test func validateRepoSlugAcceptsSlugsAndNestedGroups() throws {
        #expect(try JobRPC.validateRepoSlug("corveil/crow") == "corveil/crow")
        #expect(try JobRPC.validateRepoSlug("group/sub/project") == "group/sub/project")
        #expect(try JobRPC.validateRepoSlug("  owner/repo  ") == "owner/repo")
    }

    @Test func validateRepoSlugRejectsBareNamesAndPathLikeComponents() {
        // The slug's last component becomes an on-disk folder, so anything
        // path-like must be rejected before persist.
        for bad in ["", "   ", "api", "foo/..", "../foo", "foo/.", "./foo", "/repo", "owner/", "a//b"] {
            #expect(throws: RPCError.self, "expected '\(bad)' to be rejected") {
                _ = try JobRPC.validateRepoSlug(bad)
            }
        }
    }

    // MARK: - decodePrompts

    @Test func decodePromptsAcceptsStringArray() throws {
        let prompts = try JobRPC.decodePrompts(.array([.string("first"), .string("second")]))
        #expect(prompts == ["first", "second"])
    }

    @Test func decodePromptsRejectsMissingEmptyAndBlank() {
        #expect(throws: RPCError.self) { _ = try JobRPC.decodePrompts(nil) }
        #expect(throws: RPCError.self) { _ = try JobRPC.decodePrompts(.array([])) }
        #expect(throws: RPCError.self) { _ = try JobRPC.decodePrompts(.array([.string("  \n ")])) }
        #expect(throws: RPCError.self) { _ = try JobRPC.decodePrompts(.array([.int(1)])) }
        #expect(throws: RPCError.self) { _ = try JobRPC.decodePrompts(.string("not an array")) }
    }

    // MARK: - jobJSON

    @Test func jobJSONUsesSnakeCaseKeysAndISO8601Dates() throws {
        let created = Date(timeIntervalSince1970: 1_750_000_000)
        let job = JobConfig(
            name: "triage",
            workspace: "Corveil",
            repo: "corveil/api",
            prompts: ["go"],
            schedule: .interval(seconds: 3600),
            enabled: true,
            lastRunAt: nil,
            createdAt: created
        )
        let object = try #require(JobRPC.jobJSON(job).objectValue)
        #expect(object["id"] == .string(job.id.uuidString))
        #expect(object["name"] == .string("triage"))
        #expect(object["workspace"] == .string("Corveil"))
        #expect(object["repo"] == .string("corveil/api"))
        #expect(object["prompts"] == .array([.string("go")]))
        #expect(object["enabled"] == .bool(true))
        #expect(object["schedule"] == .object(["type": .string("interval"), "seconds": .int(3600)]))
        // Never run → no last_run_at key at all.
        #expect(object["last_run_at"] == nil)
        #expect(object["created_at"] == .string(ISO8601DateFormatter().string(from: created)))
        // Interval of 1h after createdAt.
        #expect(object["next_run_at"] == .string(
            ISO8601DateFormatter().string(from: created.addingTimeInterval(3600))
        ))
    }

    @Test func jobJSONIncludesLastRunAtWhenPresent() throws {
        let lastRun = Date(timeIntervalSince1970: 1_760_000_000)
        let job = JobConfig(
            name: "n", workspace: "w", repo: "o/r", prompts: ["p"],
            schedule: .interval(seconds: 60), lastRunAt: lastRun
        )
        let object = try #require(JobRPC.jobJSON(job).objectValue)
        #expect(object["last_run_at"] == .string(ISO8601DateFormatter().string(from: lastRun)))
        // next run is computed from lastRunAt, not createdAt.
        #expect(object["next_run_at"] == .string(
            ISO8601DateFormatter().string(from: lastRun.addingTimeInterval(60))
        ))
    }

    // MARK: - resolveManagerTarget (CROW-1606)

    private var managerConfig: AppConfig {
        AppConfig(workspaces: [WorkspaceInfo(id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, name: "Corveil")])
    }

    @Test func aManagerSessionIDTargetsThatManager() throws {
        let manager = UUID()
        let resolved = try JobRPC.resolveManagerTarget(
            manager.uuidString.lowercased(), managerSessionIDs: [manager], config: managerConfig)
        #expect(resolved.target == .manager(sessionID: manager))
        #expect(resolved.workspace == "")
    }

    @Test func aWorkspaceNameOrIDOpensAFreshManager() throws {
        let byName = try JobRPC.resolveManagerTarget(" corveil ", managerSessionIDs: [], config: managerConfig)
        #expect(byName.target == .newManager)
        #expect(byName.workspace == "Corveil")
        let byID = try JobRPC.resolveManagerTarget(
            "11111111-2222-3333-4444-555555555555", managerSessionIDs: [], config: managerConfig)
        #expect(byID.target == .newManager)
        #expect(byID.workspace == "Corveil")
    }

    @Test func aManagerRefThatNamesNothingIsRejected() {
        for ref in ["", "  ", "Nowhere", UUID().uuidString] {
            #expect(throws: RPCError.self, "\(ref)") {
                _ = try JobRPC.resolveManagerTarget(ref, managerSessionIDs: [UUID()], config: managerConfig)
            }
        }
    }

    @Test func jobJSONForAManagerJobHasNoRepo() throws {
        let manager = UUID()
        var job = JobConfig(
            name: "brief", workspace: "", repo: "", prompts: ["go"],
            schedule: .interval(seconds: 300), target: .manager(sessionID: manager))
        job.recordRun(JobRunRecord(
            at: Date(timeIntervalSince1970: 1_765_206_000), outcome: .skipped, sessionID: manager,
            waitedSeconds: 300, detail: "busy"), advancesSchedule: true)
        let object = try #require(JobRPC.jobJSON(job).objectValue)
        #expect(object["repo"] == nil)
        #expect(object["target"] == .string("manager"))
        #expect(object["manager_session_id"] == .string(manager.uuidString))
        let run = try #require(object["runs"]?.arrayValue?.first?.objectValue)
        #expect(run["outcome"] == .string("skipped"))
        #expect(run["waited_seconds"] == .int(300))
        #expect(run["session_id"] == .string(manager.uuidString))
        #expect(run["at"] == .string("2025-12-08T15:00:00Z"))
    }

    // MARK: - agent_runtime (crow#1633)

    @Test func decodeAgentRuntimeTakesTerminalSDKOrDefault() throws {
        #expect(try JobRPC.decodeAgentRuntime(nil) == nil, "absent: leave the job's choice alone")
        #expect(try JobRPC.decodeAgentRuntime(.string("terminal")) == .some(.terminal))
        #expect(try JobRPC.decodeAgentRuntime(.string("sdk")) == .some(.sdk))
        // default and null both clear the choice: the run follows byKind.job.
        #expect(try JobRPC.decodeAgentRuntime(.string("default")) == .some(nil))
        #expect(try JobRPC.decodeAgentRuntime(.null) == .some(nil))
    }

    @Test func decodeAgentRuntimeRejectsAnythingElse() throws {
        // A stray space or capital is what the caller meant.
        #expect(try JobRPC.decodeAgentRuntime(.string(" SDK ")) == .some(.sdk))
        #expect(try JobRPC.decodeAgentRuntime(.string("Default")) == .some(nil))
        for value: JSONValue in [.string("warp"), .string(""), .int(1), .bool(true), .array([])] {
            #expect(throws: RPCError.self, "\(value)") { _ = try JobRPC.decodeAgentRuntime(value) }
        }
    }

    @Test func jobJSONPrintsAgentRuntimeNullWhenDefault() throws {
        var job = JobConfig(
            name: "j", workspace: "ws", repo: "o/r", prompts: ["p"], schedule: .interval(seconds: 60))
        #expect(try #require(JobRPC.jobJSON(job).objectValue)["agent_runtime"] == .null)
        job.agentRuntime = .sdk
        #expect(try #require(JobRPC.jobJSON(job).objectValue)["agent_runtime"] == .string("sdk"))
        job.agentRuntime = .terminal
        #expect(try #require(JobRPC.jobJSON(job).objectValue)["agent_runtime"] == .string("terminal"))
    }

    @Test func jobJSONSaysWhetherTheJobIsFailing() throws {
        var job = JobConfig(name: "j", workspace: "ws", repo: "o/r", prompts: ["p"], schedule: .interval(seconds: 60))
        #expect(try #require(JobRPC.jobJSON(job).objectValue)["failing"] == .null)
        let session = UUID()
        for t in [0.0, 60] {
            job.recordRun(
                JobRunRecord(at: Date(timeIntervalSince1970: t), outcome: .failed, sessionID: session, detail: "gone"),
                advancesSchedule: true)
        }
        let failing: [String: JSONValue] = [
            "failures": .int(2), "since": .string("1970-01-01T00:00:00Z"), "error": .string("gone"),
            "session_id": .string(session.uuidString), "retrying": .bool(false),
        ]
        #expect(try #require(JobRPC.jobJSON(job).objectValue)["failing"] == .object(failing))
        let listed = JobRPC.failingJobsJSON([(job: job, streak: try #require(job.failing))])
        let extra: [String: JSONValue] = [
            "job_id": .string(job.id.uuidString), "name": .string("j"), "shared": .bool(false),
        ]
        #expect(listed == .array([.object(failing.merging(extra) { a, _ in a })]))
        #expect(try #require(JobRPC.sharedJobJSON(job, lastRun: nil, failing: nil).objectValue)["failing"] == .null)
    }

    @Test func runtimeRefusalOnlyForAManagerJobOnTheSDK() {
        func job(_ target: JobTarget, _ runtime: AgentRuntime?) -> JobConfig {
            JobConfig(
                name: "j", workspace: "ws", repo: "o/r", prompts: ["p"], schedule: .interval(seconds: 60),
                target: target, agentRuntime: runtime)
        }
        #expect(JobRPC.runtimeRefusal(job(.repo, .sdk)) == nil)
        #expect(JobRPC.runtimeRefusal(job(.newManager, nil)) == nil)
        #expect(JobRPC.runtimeRefusal(job(.newManager, .terminal)) == nil)
        #expect(JobRPC.runtimeRefusal(job(.newManager, .sdk)) == JobRPC.managerSDKRefusal)
        #expect(JobRPC.runtimeRefusal(job(.manager(sessionID: UUID()), .sdk)) == JobRPC.managerSDKRefusal)
    }
}
