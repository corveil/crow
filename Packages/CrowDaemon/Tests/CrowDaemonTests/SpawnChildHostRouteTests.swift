import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowDaemon

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// crow#1941: `spawn-child` with `host`, New's Host select
/// and `crow spawn-child --host`. Over the picker suite's fixture (an
/// in-memory config, a temp `machine.json` and pick log, a scripted transport
/// and CPU), with a stand-in for the plain `spawn-child` and for reading a
/// clone's `owner/repo`. Nothing reaches the network or a git clone; the
/// real `owner/repo` lookup is ``SpawnChildRepoSlugTests``, over temp clones.
@Suite("spawn-child --host (crow#1941)")
struct SpawnChildHostRouteTests {
    typealias P = MachinePickerDaemonTests
    typealias Box = MachineHeartbeatServiceTests.Box

    static let sessionID = "5E55105E-0000-4000-8000-0000000000C2"
    static let runID = "0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10"

    struct Route {
        let f: P.Fixture
        /// The params each call to the plain `spawn-child` got.
        let spawned: Box<[[String: JSONValue]]>
        let call: CommandRouter.Handler
    }

    func route(
        cpu: Double = 0.5, pickerOn: Bool = true, answers: [MachineHeartbeatServiceTests.Transport.Answer] = [],
        slugs: [String: String] = ["acme/widgets": "acme/widgets"]
    ) throws -> Route {
        let f = try P().fixture(cpu: cpu, pickerOn: pickerOn, answers: answers)
        let spawned = Box<[[String: JSONValue]]>([])
        let original: CommandRouter.Handler = { params in
            spawned.value.append(params)
            return ["session_id": .string(Self.sessionID), "name": .string("widgets-fix-font-login-page"),
                    "agent_started": .bool(true)]
        }
        let call = makeSpawnChildHostRoute(original: original, picker: f.picker, repoSlug: { workspace, repo in
            slugs["\(workspace.lowercased())/\(repo.lowercased())"]
        })
        return Route(f: f, spawned: spawned, call: call)
    }

    /// What the draft sends: a workspace, a repo by its folder, and the prompt.
    static let draft: [String: JSONValue] = [
        "workspace": .string("Acme"), "repo": .string("widgets"), "task": .string("Fix the font on the login page"),
    ]

    static func with(_ extra: [String: JSONValue]) -> [String: JSONValue] {
        draft.merging(extra) { $1 }
    }

    // MARK: Without a host, and what a host is refused with

    @Test func withoutAHostSpawnChildIsUntouched() async throws {
        for on in [false, true] {
            let r = try route(pickerOn: on)
            let out = try await r.call(Self.draft)
            #expect(out["session_id"] == .string(Self.sessionID))
            #expect(out["host"] == nil)
            // A blank host, or null, is no host.
            _ = try await r.call(Self.with(["host": .string("  ")]))
            _ = try await r.call(Self.with(["host": .null]))
            #expect(r.spawned.value == [Self.draft, Self.draft, Self.with(["host": .null])])
            #expect(r.f.transport.requests.isEmpty)
            #expect(r.f.picks().isEmpty)
        }
    }

    @Test func aHostIsRefusedWithAParentAPullRequestOverMCPAndWithTheTrialOff() async throws {
        let r = try route(pickerOn: false)
        let refused: [(params: [String: JSONValue], says: String)] = [
            (Self.with(["host": .string("this")]), "crow flag on machines.picker"),
        ]
        for (params, says) in refused {
            do {
                _ = try await r.call(params)
                Issue.record("\(params) should have been refused")
            } catch {
                #expect(error.localizedDescription.contains(says), "\(error.localizedDescription)")
            }
        }
        r.f.setPicker(on: true)
        let parent = "5E55105E-0000-4000-8000-0000000000AA"
        let more: [(params: [String: JSONValue], says: String)] = [
            (Self.with(["host": .string("Mini"), "parent_session_id": .string(parent)]),
             "host is for a session with no parent"),
            (["workspace": .string("Acme"), "pr_url": .string("https://github.com/acme/widgets/pull/9"),
              "host": .string("this")], "host goes with task and repo"),
            (["repo": .string("widgets"), "task": .string("Fix it"), "host": .string("auto")], "host needs workspace"),
            (Self.with(["workspace": .string("Nowhere"), "host": .string("auto")]), "no workspace named Nowhere"),
            (Self.with(["host": .string("auto"),
                        "mcp_origin": .object(["kind": .string("stdio"), "tool": .string("spawn_child")])]),
             "host isn't accepted over MCP"),
        ]
        for (params, says) in more {
            do {
                _ = try await r.call(params)
                Issue.record("\(params) should have been refused")
            } catch {
                #expect(error.localizedDescription.contains(says), "\(error.localizedDescription)")
            }
        }
        #expect(r.spawned.value.isEmpty)
        #expect(r.f.transport.requests.isEmpty)
        #expect(r.f.picks().isEmpty)
    }

    // MARK: This machine

    @Test func thisMachineStartsItHereAndTheLogSaysSo() async throws {
        let r = try route(answers: [.status(200, P.machines([P.row()]))])
        let out = try await r.call(Self.with(["host": .string("this"), "name": .string("font-fix")]))
        // The plain spawn-child ran, without `host`.
        #expect(r.spawned.value == [Self.with(["name": .string("font-fix")])])
        #expect(out["session_id"] == .string(Self.sessionID))
        let host = try #require(out["host"]?.objectValue)
        #expect(host["this_machine"] == .bool(true))
        #expect(host["automatic"] == .bool(false))
        #expect(host["label"] == .string("laptop"))
        // Picked by hand, this machine needs nothing from the gateway.
        #expect(r.f.paths().isEmpty)

        let pick = try #require(r.f.picks().last)
        #expect(r.f.picks().count == 1)
        #expect(pick.via == "spawn-child")
        #expect(pick.mode == "manual")
        #expect(pick.kind == "work")
        #expect(pick.workspace == "Acme")
        #expect(pick.outcome == "started")
        #expect(pick.sessionID == Self.sessionID)
        #expect(pick.candidates.map(\.label) == ["laptop"])
    }

    @Test func automaticKeepsATicketlessSessionHereWithoutAskingTheGateway() async throws {
        // A confirmed, idle Mini would get a Manager (it scores 180 to this
        // machine's 100), but whether it can start a ticketless session
        // can't be seen from here.
        let r = try route(cpu: 0.5, answers: [.status(200, P.machines([P.row()])), .status(201, P.queued)])
        let out = try await r.call(Self.with(["host": .string("auto")]))
        #expect(r.spawned.value == [Self.draft])
        let host = try #require(out["host"]?.objectValue)
        #expect(host["this_machine"] == .bool(true))
        #expect(host["automatic"] == .bool(true))
        #expect(r.f.paths().isEmpty)
        let pick = try #require(r.f.picks().last)
        #expect(pick.mode == "automatic")
        #expect(pick.outcome == "started")
        #expect(pick.chosen?.thisMachine == true)

        // This machine over 95% CPU: Automatic has nowhere to put it, and
        // says how to send it elsewhere.
        let busy = try route(cpu: 0.97)
        do {
            _ = try await busy.call(Self.with(["host": .string("auto")]))
            Issue.record("a busy machine shouldn't take an automatic pick")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains("laptop (over 95% CPU)"), "\(message)")
            #expect(message.contains("Automatic doesn't send a ticketless session to another machine: pick one by "
                + "hand (crow spawn-child --host <machine>)"), "\(message)")
        }
        #expect(busy.spawned.value.isEmpty)
        #expect(busy.f.picks().last?.outcome == "no_fit")
        // By hand, this machine still starts it, however busy.
        _ = try await busy.call(Self.with(["host": .string("this")]))
        #expect(busy.spawned.value.count == 1)
    }

    /// crow#1988: New's agent and options go with a start on this machine, by
    /// hand or Automatic. Another machine would drop them, so it is refused.
    @Test func theAgentOptionsGoOnlyWithThisMachine() async throws {
        let options: [String: JSONValue] = [
            "agent_kind": .string("codex"), "model": .string("gpt-x"), "effort": .string("high"),
            "permission_mode": .string("auto"),
        ]
        for host in ["this", "auto"] {
            let r = try route()
            _ = try await r.call(Self.with(options.merging(["host": .string(host)]) { a, _ in a }))
            #expect(r.spawned.value == [Self.with(options)], "\(host)")
        }
        for (key, value) in options {
            let r = try route(answers: [.status(200, P.machines([P.row()])), .status(201, P.queued)])
            do {
                _ = try await r.call(Self.with(["host": .string("Mini"), key: value]))
                Issue.record("\(key) should have been refused")
            } catch {
                #expect(error.localizedDescription.contains("\(key) can't go with host Mini"), "\(error.localizedDescription)")
            }
            #expect(r.spawned.value.isEmpty)
            #expect(r.f.transport.requests.isEmpty)
        }
    }

    // MARK: Another machine

    @Test func anotherMachineGetsATicketlessWorkRunPinnedToIt() async throws {
        // As Corveil lists every machine today: no dispatch block.
        let r = try route(answers: [.status(200, P.machines([P.row(dispatch: nil)])), .status(201, P.queued)])
        let out = try await r.call(Self.with(["host": .string("Mini"), "name": .string("font-fix")]))
        #expect(r.spawned.value.isEmpty)
        #expect(r.f.paths() == ["/api/crow/machines", "/api/crow/dispatch"])
        // On Acme's own gateway, with its key.
        let send = r.f.transport.requests[1]
        #expect(send.value(forHTTPHeaderField: "Authorization") == "Bearer \(P.keyB)")
        let body = try r.f.body(send)
        #expect(body["target"] as? String == P.miniUID)
        #expect(body["mode"] as? String == "work")
        #expect(body["workspace"] as? String == "Acme")
        #expect(body["repo"] as? String == "acme/widgets")
        #expect(body["prompt"] as? String == "Fix the font on the login page")
        // The receiver starts Claude Code for a ticketless run, and refuses one
        // its opt-in's agent list leaves out: none is named.
        #expect(body["agent"] == nil)
        #expect(body["ticket_url"] == nil && body["pr_url"] == nil)

        #expect(out["dispatched"] == .bool(true))
        #expect(out["run_id"] == .string(Self.runID))
        #expect(out["base_url"] == .string("https://corveil.example"))
        #expect(out["workspace_name"] == .string("Acme"))
        #expect(out["repo"] == .string("acme/widgets"))
        #expect(out["session_id"] == nil)
        let host = try #require(out["host"]?.objectValue)
        #expect(host["label"] == .string("Mini"))
        #expect(host["this_machine"] == .bool(false))
        #expect(host["automatic"] == .bool(false))
        let warning = try #require(out["warning"]?.stringValue)
        #expect(warning.contains("Mini starts it only with the SDK runtime for work "
            + "sessions on there, acme/widgets tracked by workspace Acme, and a clone of it in that workspace's "
            + "folder there"), "\(warning)")
        #expect(warning.contains("Corveil doesn't say whether Mini takes dispatch"), "\(warning)")
        #expect(warning.contains("name weren't sent"), "\(warning)")
        #expect(warning.hasSuffix("crow dispatch-status \(Self.runID) shows whether it was taken"), "\(warning)")
        #expect(!"\(out)".contains("TESTTESTTEST"))

        let pick = try #require(r.f.picks().last)
        #expect(pick.via == "spawn-child")
        #expect(pick.mode == "manual")
        #expect(pick.kind == "work")
        #expect(pick.outcome == "queued")
        #expect(pick.runID == Self.runID)
        #expect(pick.chosen?.label == "Mini")
        #expect(pick.candidates.first { !$0.thisMachine }?.skip == "ticketless_unconfirmed")

        // A Mini whose opt-in Corveil reports gets no word about it; an
        // owner/repo named as such is sent as it is, clone or no clone here.
        let confirmed = try route(answers: [.status(200, P.machines([P.row()])), .status(201, P.queued)], slugs: [:])
        let second = try await confirmed.call(Self.with([
            "host": .string(P.miniUID.lowercased()), "repo": .string("acme/widgets"),
        ]))
        #expect(try confirmed.f.body(confirmed.f.transport.requests.last)["repo"] as? String == "acme/widgets")
        #expect(try confirmed.f.body(confirmed.f.transport.requests.last)["target"] as? String == P.miniUID)
        #expect(second["warning"]?.stringValue?.contains("takes dispatch") == false)
    }

    @Test func aRepoWhoseOwnerAndNameCantBeReadIsRefusedBeforeAnythingIsQueued() async throws {
        let r = try route(answers: [.status(200, P.machines([P.row()]))], slugs: [:])
        do {
            _ = try await r.call(Self.with(["host": .string("Mini")]))
            Issue.record("a repo with no owner/repo should be refused")
        } catch {
            #expect(error.localizedDescription.contains("Crow can't tell widgets's owner/repo"),
                    "\(error.localizedDescription)")
            #expect(error.localizedDescription.hasSuffix("name the repo as owner/repo"))
        }
        #expect(r.f.paths() == ["/api/crow/machines"])
        #expect(r.f.picks().last?.outcome == "failed")
    }

    @Test func aMachineThatCantTakeItIsRefusedWithItsReason() async throws {
        let rows = P.machines([
            P.row(), P.row("CCCC0000-0000-4000-8000-0000000000C1", label: "Tower", online: false),
        ])
        let r = try route(answers: [.status(200, rows)])
        let long = String(repeating: "a", count: MachinePicker.dispatchPromptMaxBytes + 1)
        let escape = String(UnicodeScalar(UInt8(27)))
        let refused: [(params: [String: JSONValue], says: String)] = [
            (Self.with(["host": .string("Tower")]), "Tower can't take it: offline"),
            (Self.with(["host": .string("Mini"), "task": .string(long)]), "Mini can't take it: first message over 16 KB"),
            (Self.with(["host": .string("Nope")]), "no machine named Nope"),
            (Self.with(["host": .string("Mini"), "task": .string("Fix" + escape + "[31m")]),
             "Mini would refuse it: prompt can't contain control characters"),
        ]
        for (params, says) in refused {
            r.f.transport.script([.status(200, rows)])
            do {
                _ = try await r.call(params)
                Issue.record("\(params) should have been refused")
            } catch {
                #expect(error.localizedDescription.contains(says), "\(error.localizedDescription)")
            }
        }
        #expect(r.f.paths().allSatisfy { $0 == "/api/crow/machines" })
        #expect(r.spawned.value.isEmpty)
        #expect(r.f.picks().count == refused.count)
    }

    @Test(arguments: [
        (MachineHeartbeatServiceTests.Transport.Answer.failure(.timedOut), true),
        (.failure(.cannotConnectToHost), false),
        (.status(502, "<html></html>"), true),
        (.status(500, "<html></html>"), false),
    ])
    func aSendWhoseAnswerIsLostSaysTheSessionMayStillBeQueued(
        answer: MachineHeartbeatServiceTests.Transport.Answer, mayBeQueued: Bool
    ) async throws {
        let r = try route(answers: [.status(200, P.machines([P.row()])), answer])
        do {
            _ = try await r.call(Self.with(["host": .string("Mini")]))
            Issue.record("a send with no answer should throw")
        } catch let error as DaemonRPCError {
            #expect(error.rpcErrorCode == (mayBeQueued ? DaemonRPCError.outcomeUnknownCode : RPCErrorCode.applicationError))
            let message = error.localizedDescription
            #expect(message.hasSuffix(
                "so the session may still be queued for Mini: check Mini's sidebar before you start it again")
                == mayBeQueued, "\(message)")
            let pick = try #require(r.f.picks().last)
            #expect(pick.chosen?.label == "Mini")
            #expect(pick.outcome == "failed")
            #expect(pick.error == message)
        }
        #expect(r.spawned.value.isEmpty)
    }

    // MARK: The listing the draft asks

    @Test func theListingScoresThisMachineAsStartingItHereAndAnotherAsUnconfirmed() async throws {
        // This machine isn't opted in to dispatch. Listed as dispatch would
        // reach it, it would be passed over; the draft's This machine starts
        // the session itself.
        let r = try route(cpu: 0.5)
        let rows = P.machines([P.row(r.f.me, label: "laptop", cpu: 0.5), P.row()])
        let draftParams: [String: JSONValue] = [
            "workspace": .string("Acme"), "mode": .string("work"), "route": .string("local"),
            "ticketless": .bool(true), "agent": .string("claude-code"), "has_prompt": .bool(true),
            "prompt_bytes": .int(30),
        ]
        r.f.transport.script([.status(200, rows)])
        let list = try await r.f.handlers["machines-list"]!(draftParams)
        let machines = (list["machines"]?.arrayValue ?? []).compactMap(\.objectValue)
        let here = try #require(machines.first { $0["this_machine"] == .bool(true) })
        let mini = try #require(machines.first { $0["label"] == .string("Mini") })
        #expect(here["skip"] == .null)
        #expect(here["pickable"] == .bool(true))
        #expect(mini["skip"] == .string("ticketless_unconfirmed"))
        #expect(mini["skip_text"] == .string("ticketless sessions not confirmed"))
        #expect(mini["pickable"] == .bool(true))
        #expect(mini["dispatch_confirmed"] == .bool(true))
        let auto = try #require(list["auto"]?.objectValue)
        #expect(auto["this_machine"] == .bool(true))
        // Never "the Mini would rank higher": Automatic wouldn't send it there
        // whatever its opt-in.
        #expect(list["best_unconfirmed"] == nil)

        // Without `route`, a work session is scored as dispatch reaches it.
        r.f.transport.script([.status(200, rows)])
        var asDispatch = draftParams
        asDispatch["route"] = nil
        let viaDispatch = try await r.f.handlers["machines-list"]!(asDispatch)
        let hereViaDispatch = (viaDispatch["machines"]?.arrayValue ?? []).compactMap(\.objectValue)
            .first { $0["this_machine"] == .bool(true) }
        #expect(hereViaDispatch?["skip"] == .string("dispatch_off"))

        do {
            _ = try await r.f.handlers["machines-list"]!(draftParams.merging(["route": .string("nearby")]) { $1 })
            Issue.record("an unknown route should be refused")
        } catch {
            #expect(error.localizedDescription.contains("route must be local or dispatch"))
        }
    }
}
