import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowDaemon

/// Lane classification is a decision, not a default (#931). This is the gate:
/// it fails when a new write RPC ships without one, in the same spirit as
/// `RPCLedgerParityTests`.
@Suite struct RPCLanePolicyTests {

    private func request(_ method: String, _ params: [String: JSONValue]? = nil) -> JSONRPCRequest {
        JSONRPCRequest(id: 1, method: method, params: params)
    }

    /// The gate. `ParityLedger.rpcMethods` is already proven against the live
    /// router pair, so classifying against its write half classifies against the
    /// real surface — no second hand-maintained list of method names.
    @Test("every ledgered write declares a lane, and nothing else does")
    func everyWriteMethodIsClassified() {
        let writes = Set(ParityLedger.rpcMethods.filter(\.isWrite).map(\.method))
        let declared = Set(RPCLanePolicy.rules.keys)
        #expect(
            writes.subtracting(declared).isEmpty,
            "unclassified write RPCs: \(writes.subtracting(declared).sorted())")
        #expect(
            declared.subtracting(writes).isEmpty,
            "lane rules for methods that are not ledgered writes: \(declared.subtracting(writes).sorted())")
    }

    @Test func readsTakeNoLane() {
        for entry in ParityLedger.rpcMethods where !entry.isWrite {
            #expect(RPCLanePolicy.lane(for: request(entry.method)) == nil, "\(entry.method)")
        }
    }

    @Test func sessionWritesKeyOnTheirSessionID() {
        let sid = UUID().uuidString
        let lane = RPCLanePolicy.lane(for: request("set-status", ["session_id": .string(sid)]))
        #expect(lane == .param(name: "session_id", value: sid))
        // The pair from the issue shares it, so they cannot reorder.
        #expect(RPCLanePolicy.lane(for: request("complete-session", ["session_id": .string(sid)])) == lane)
        // A different session does not.
        #expect(
            RPCLanePolicy.lane(for: request("set-status", ["session_id": .string(UUID().uuidString)]))
                != lane)
    }

    @Test func aSessionWriteWithoutASessionIDTakesNoLane() {
        // The handler rejects it as invalidParams; bucketing every malformed
        // request into one lane would serialize them against each other.
        #expect(RPCLanePolicy.lane(for: request("set-status")) == nil)
        #expect(RPCLanePolicy.lane(for: request("set-status", ["session_id": .string("")])) == nil)
    }

    @Test func everyConfigMutationSharesOneLane() {
        // The lane that keeps `/rpc` from contending with itself for
        // `ConfigStore.withConfigLock` — an NSLock held across disk I/O.
        for method in [
            "set-config", "defaults-set", "job-add", "workspace-edit",
            "telemetry-set", "gateway-set", "run-setup",
        ] {
            #expect(RPCLanePolicy.lane(for: request(method)) == .config, "\(method)")
        }
    }

    @Test func reviewKickoffsShareOneLaneSoTheyCannotHoldEveryPermit() {
        #expect(RPCLanePolicy.lane(for: request("start-review")) == .reviewKickoff)
        #expect(RPCLanePolicy.lane(for: request("batch-start-review")) == .reviewKickoff)
    }

    @Test func managerWritesShareOneLane() {
        for method in [
            "create-manager", "restart-manager", "restart-tmux-server", "reload-tmux-config",
            "todo-explore", "todo-work", "todo-talk",
        ] {
            #expect(RPCLanePolicy.lane(for: request(method)) == .manager, "\(method)")
        }
    }

    /// crow#1988: a start from a ticket link waits for its whole setup, and the
    /// dispatcher has its own cap, so it holds up no other start.
    @Test func ticketStartsTakeNoLane() {
        for method in ["work-on-issue", "batch-work-on-issues", "start-preview", "start-options"] {
            #expect(RPCLanePolicy.lane(for: request(method)) == nil, "\(method)")
        }
    }

    /// A call that lasts as long as a setup takes none of the permits the
    /// tab's other calls need.
    @Test func onlyStartsThatWaitTakeAStartPermit() {
        #expect(RPCLanePolicy.permit(for: request("work-on-issue", ["wait": .bool(true)])) == .sessionStart)
        #expect(RPCLanePolicy.permit(for: request("spawn-child")) == .sessionStart)
        #expect(RPCLanePolicy.permit(for: request("start-work")) == .sessionStart)
        for method in ["work-on-issue", "batch-work-on-issues", "list-sessions", "approve", "send"] {
            #expect(RPCLanePolicy.permit(for: request(method)) == .ordinary, "\(method)")
        }
    }

    @Test func terminalAndJobWritesKeyOnTheirOwnIdentifiers() {
        let tid = UUID().uuidString
        #expect(
            RPCLanePolicy.lane(for: request("launch-agent", ["terminal_id": .string(tid)]))
                == .param(name: "terminal_id", value: tid))
        #expect(
            RPCLanePolicy.lane(for: request("retry-readiness", ["terminal_id": .string(tid)]))
                == .param(name: "terminal_id", value: tid))
        let jid = UUID().uuidString
        #expect(
            RPCLanePolicy.lane(for: request("job-run", ["job_id": .string(jid)]))
                == .param(name: "job_id", value: jid))
        #expect(
            RPCLanePolicy.lane(for: request("run-job", ["job_id": .string(jid)]))
                == .param(name: "job_id", value: jid))
    }

    @Test func ciQueueWritesTakeTheConfigLaneOrTheirRepo() {
        // The flag lives in config.json; operator actions rewrite one repo's
        // queue file and may call GitHub, so they key on the repo instead of
        // parking every Settings save behind a `gh` call (CROW-1787).
        #expect(RPCLanePolicy.lane(for: request("ci-queue-set")) == .config)
        let action = request("ci-queue-control", ["action": .string("hold"), "repo": .string("corveil/crow")])
        #expect(RPCLanePolicy.lane(for: action) == .param(name: "repo", value: "corveil/crow"))
        #expect(RPCLanePolicy.lane(for: request("ci-queue-control", ["action": .string("hold")])) == nil)
    }

    @Test func flagWritesTakeTheConfigLane() {
        // A trial's state is `experiments` in config.json (crow#1810); a
        // session override is one quick MainActor write behind it.
        #expect(RPCLanePolicy.lane(for: request("flag-set", ["key": .string("a.b")])) == .config)
        #expect(RPCLanePolicy.lane(for: request("flag-verdict", ["key": .string("a.b")])) == .config)
        #expect(RPCLanePolicy.lane(for: request("flag-list")) == nil, "reads take no lane")
    }

    /// It starts a process: in the session's lane a Stop or a message would
    /// wait for it.
    @Test func typingHoldsUpNoStopAndNoMessage() {
        #expect(RPCLanePolicy.lane(for: request("warm-agent", ["session_id": .string(UUID().uuidString)])) == nil)
    }

    @Test func selfGuardingMethodsAreDeliberatelyConcurrent() {
        // `IssueTracker.refresh()` early-returns on `isRefreshing` and
        // `ScorecardRebuilder` coalesces, so laning either would turn an
        // immediate return into a wait and make a client timeout *more* likely.
        #expect(RPCLanePolicy.lane(for: request("refresh-tickets")) == nil)
        #expect(RPCLanePolicy.lane(for: request("rebuild-scorecard")) == nil)
        // A brand-new id has nothing to order against.
        #expect(RPCLanePolicy.lane(for: request("new-session")) == nil)
    }

    @Test func anUnknownMethodTakesNoLane() {
        // methodNotFound returns instantly; there is nothing to order.
        #expect(RPCLanePolicy.lane(for: request("no-such-method")) == nil)
    }
}
