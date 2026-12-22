import Foundation
import Testing
@testable import CrowCore

/// The Agent SDK runtime host check's pure half (crow#1615): version parsing,
/// the Node floor, and the Claude Code warning. No process is run.
@Suite("AgentRuntimeHost")
struct AgentRuntimeHostTests {

    @Test("Versions parse from node, claude and versions.json, and garbage doesn't")
    func parsing() {
        #expect(AgentRuntimeVersion("v22.11.0") == AgentRuntimeVersion(major: 22, minor: 11, patch: 0))
        #expect(AgentRuntimeVersion("18.14.0") == AgentRuntimeVersion(major: 18, minor: 14, patch: 0))
        #expect(AgentRuntimeVersion(" 2.1.332 ") == AgentRuntimeVersion(major: 2, minor: 1, patch: 332))
        #expect(AgentRuntimeVersion("22.0.0-rc.1") == AgentRuntimeVersion(major: 22, minor: 0, patch: 0))
        for garbage in ["", "garbage", "v", "22", "22.11", "v22.x.0", "1.2.3.4x", "1.2.3x", "-1.2.3", "a.b.c",
                        "1..3", "99999999999.0.0"] {
            #expect(AgentRuntimeVersion(garbage) == nil, "\(garbage)")
        }
        #expect(AgentRuntimeHost.parseVersion("v22.11.0\n") == AgentRuntimeVersion(major: 22, minor: 11, patch: 0))
        #expect(AgentRuntimeHost.parseVersion("2.1.332 (Claude Code)\n")
            == AgentRuntimeVersion(major: 2, minor: 1, patch: 332))
        // A notice before the version line is skipped.
        #expect(AgentRuntimeHost.parseVersion("Update available!\n2.1.300 (Claude Code)")
            == AgentRuntimeVersion(major: 2, minor: 1, patch: 300))
        #expect(AgentRuntimeHost.parseVersion("command not found: node") == nil)
        #expect(AgentRuntimeHost.parseVersion("") == nil)
    }

    @Test("Versions compare field by field, not as text")
    func comparison() {
        let floor = AgentRuntimeHost.defaultNodeMinimum
        #expect(floor.description == "18.14.0")
        #expect(AgentRuntimeVersion("v18.13.0")! < floor)
        #expect(AgentRuntimeVersion("v18.14.0")! >= floor)
        #expect(AgentRuntimeVersion("v18.9.0")! < floor)
        #expect(AgentRuntimeVersion("v18.100.0")! > floor)
        #expect(AgentRuntimeVersion("v9.99.99")! < floor)
        #expect(AgentRuntimeVersion("v22.11.0")! > floor)
    }

    @Test("Node: v18.13.0 fails, v18.14.0 and v22.11.0 pass, garbage and absence fail")
    func node() {
        let old = AgentRuntimeHost.checkNode(path: "/n", output: "v18.13.0\n")
        #expect(!old.ok && old.found && old.version == "v18.13.0")
        #expect(old.problem?.contains("v18.13.0 is older than 18.14.0") == true)

        for good in ["v18.14.0\n", "v22.11.0\n"] {
            let s = AgentRuntimeHost.checkNode(path: "/n", output: good)
            #expect(s.ok && s.problem == nil && s.warning == nil, "\(good)")
        }
        #expect(AgentRuntimeHost.checkNode(path: "/n", output: "v22.11.0").version == "v22.11.0")

        let garbage = AgentRuntimeHost.checkNode(path: "/n", output: "garbage")
        #expect(!garbage.ok && garbage.found && garbage.version == nil)
        #expect(garbage.problem?.contains("5 s") == true)
        #expect(!AgentRuntimeHost.checkNode(path: "/n", output: nil).ok)

        let missing = AgentRuntimeHost.checkNode(path: nil, output: nil)
        #expect(!missing.ok && !missing.found)
        #expect(missing.problem?.contains("CROW_AGENT_SDK_NODE") == true)

        // The bundle's versions.json can raise the floor.
        let raised = AgentRuntimeHost.checkNode(
            path: "/n", output: "v20.0.0", minimum: AgentRuntimeVersion(major: 20, minor: 1, patch: 0))
        #expect(!raised.ok)
    }

    @Test("Claude Code: older than the SDK's version warns but passes; below the floor, absent or silent fails")
    func claude() {
        let expected = AgentRuntimeVersion("2.1.348")
        let current = AgentRuntimeHost.checkClaude(path: "/c", output: "2.1.348 (Claude Code)", expected: expected)
        #expect(current.ok && current.warning == nil && current.version == "2.1.348")
        let newer = AgentRuntimeHost.checkClaude(path: "/c", output: "2.2.0 (Claude Code)", expected: expected)
        #expect(newer.ok && newer.warning == nil)

        let older = AgentRuntimeHost.checkClaude(path: "/c", output: "2.1.340 (Claude Code)", expected: expected)
        #expect(older.ok && older.problem == nil)
        #expect(older.warning?.contains("2.1.340 is older than 2.1.348") == true)

        // The floor itself passes, with the warning (crow#1759).
        let floor = AgentRuntimeHost.checkClaude(path: "/c", output: "2.1.327 (Claude Code)", expected: expected)
        #expect(floor.ok && floor.problem == nil && floor.warning != nil)

        // Below the floor the runner's query can't start: a problem, not a warning.
        let tooOld = AgentRuntimeHost.checkClaude(path: "/c", output: "2.1.326 (Claude Code)", expected: expected)
        #expect(!tooOld.ok && tooOld.found && tooOld.version == "2.1.326" && tooOld.warning == nil)
        #expect(tooOld.problem?.contains("2.1.326 is older than 2.1.327") == true)

        // No bundle, so nothing to compare against: no warning, but the floor holds.
        #expect(AgentRuntimeHost.checkClaude(path: "/c", output: "2.1.330", expected: nil).warning == nil)
        #expect(!AgentRuntimeHost.checkClaude(path: "/c", output: "2.1.300", expected: nil).ok)
        #expect(AgentRuntimeHost.claudeMinimum == AgentRuntimeVersion("2.1.327"))

        let silent = AgentRuntimeHost.checkClaude(path: "/c", output: "", expected: expected)
        #expect(!silent.ok && silent.found && silent.problem?.contains("20 s") == true)
        let missing = AgentRuntimeHost.checkClaude(path: nil, output: nil, expected: expected)
        #expect(!missing.ok && !missing.found && missing.problem != nil)
    }

    @Test("node comes from CROW_AGENT_SDK_NODE, else the login-shell PATH")
    func nodeBinary() {
        var looked: [String] = []
        let find: (String) -> String? = { looked.append($0); return "/path/node" }
        #expect(AgentRuntimeHost.nodeBinary(env: ["CROW_AGENT_SDK_NODE": " /opt/node "], findExecutable: find) == "/opt/node")
        #expect(looked.isEmpty)
        #expect(AgentRuntimeHost.nodeBinary(env: ["CROW_AGENT_SDK_NODE": ""], findExecutable: find) == "/path/node")
        #expect(AgentRuntimeHost.nodeBinary(env: [:], findExecutable: { _ in nil }) == nil)
        #expect(looked == ["node"])
    }

    @Test("Ready needs the bundle, Node and Claude Code; warnings don't block it")
    func ready() {
        let bundle = AgentRuntimeBundleStatus(present: true, protocolVersion: 1, sdkVersion: "0.3.332")
        let ok = AgentRuntimeComponentStatus(found: true, version: "v22.11.0", ok: true)
        let warned = AgentRuntimeComponentStatus(found: true, version: "2.1.1", ok: true, warning: "old")
        #expect(AgentRuntimeStatus(bundle: bundle, node: ok, claude: warned).ready)
        #expect(AgentRuntimeStatus(bundle: bundle, node: ok, claude: warned).warnings == ["old"])

        let missing = AgentRuntimeBundleStatus(present: false, problem: "bundle missing")
        let status = AgentRuntimeStatus(
            bundle: missing, node: ok,
            claude: AgentRuntimeComponentStatus(found: false, ok: false, problem: "no claude"))
        #expect(!status.ready)
        #expect(status.problems == ["bundle missing", "no claude"])

        var mismatch = bundle
        mismatch.problem = "protocol 2"
        #expect(!AgentRuntimeStatus(bundle: mismatch, node: ok, claude: ok).ready)
    }

    @Test("codex --version is judged against ADR 0042's floor (crow#1872)")
    func codex() {
        #expect(AgentRuntimeHost.codexMinimum == AgentRuntimeVersion("0.171.0"))
        let current = AgentRuntimeHost.checkCodex(path: "/x", output: "codex-cli 0.179.0\n")
        #expect(current == AgentRuntimeComponentStatus(found: true, version: "0.179.0", ok: true))
        #expect(AgentRuntimeHost.checkCodex(path: "/x", output: "codex-cli 0.171.0").ok)
        let old = AgentRuntimeHost.checkCodex(path: "/x", output: "codex-cli 0.170.2")
        #expect(!old.ok && old.found && old.version == "0.170.2")
        #expect(old.problem == "Codex 0.170.2 is older than 0.171.0, the oldest the Agent SDK runtime can start. Update Codex.")
        // A bundle whose client wants more raises the floor.
        let floor = AgentRuntimeVersion(major: 0, minor: 180, patch: 0)
        #expect(!AgentRuntimeHost.checkCodex(path: "/x", output: "codex-cli 0.179.0", minimum: floor).ok)
        let silent = AgentRuntimeHost.checkCodex(path: "/x", output: "")
        #expect(silent.found && !silent.ok && silent.problem?.contains("reported no version") == true)
        let missing = AgentRuntimeHost.checkCodex(path: nil, output: nil)
        #expect(!missing.found && !missing.ok && missing.problem?.hasPrefix("Codex (`codex`) was not found") == true)
    }

    @Test("Each harness is ready on its own; a host with Codex and no Claude Code runs Codex (crow#1872)")
    func readyPerHarness() {
        // A runner that starts both.
        let bundle = AgentRuntimeBundleStatus(
            present: true, protocolVersion: 1, sdkVersion: "0.3.332", harnesses: ["claude", "codex"])
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let noClaude = AgentRuntimeComponentStatus(found: false, ok: false, problem: "no claude")
        let oldCodex = AgentRuntimeComponentStatus(found: true, version: "0.160.0", ok: false, problem: "old codex")
        let noCodex = AgentRuntimeHost.checkCodex(path: nil, output: nil)

        let codexOnly = AgentRuntimeStatus(bundle: bundle, node: ok, claude: noClaude, codex: ok)
        #expect(codexOnly.ready)
        #expect(codexOnly.ready(for: .codex))
        #expect(!codexOnly.ready(for: .claude))
        #expect(codexOnly.problems.isEmpty)
        #expect(codexOnly.problems(for: .claude) == ["no claude"])
        #expect(codexOnly.problems(for: .codex).isEmpty)

        let claudeOnly = AgentRuntimeStatus(bundle: bundle, node: ok, claude: ok)
        #expect(claudeOnly.codex == noCodex, "no codex by default")
        #expect(claudeOnly.ready && claudeOnly.ready(for: .claude) && !claudeOnly.ready(for: .codex))
        #expect(claudeOnly.warnings.isEmpty, "a codex that isn't installed is no warning")
        #expect(claudeOnly.problems(for: .codex) == [noCodex.problem!])

        // An installed Codex below the floor is worth a warning while Claude Code runs.
        let stale = AgentRuntimeStatus(bundle: bundle, node: ok, claude: ok, codex: oldCodex)
        #expect(stale.ready && stale.warnings == ["old codex"])

        // Neither: Claude Code's problem, and Codex's only when one was found.
        #expect(AgentRuntimeStatus(bundle: bundle, node: ok, claude: noClaude).problems == ["no claude"])
        #expect(AgentRuntimeStatus(bundle: bundle, node: ok, claude: noClaude, codex: oldCodex).problems
            == ["no claude", "old codex"])

        // The bundle and Node gate every harness.
        let missing = AgentRuntimeBundleStatus(present: false, problem: "bundle missing")
        let noBundle = AgentRuntimeStatus(bundle: missing, node: ok, claude: ok, codex: ok)
        #expect(!noBundle.ready(for: .codex) && !noBundle.ready(for: .claude))
        #expect(noBundle.problems(for: .codex) == ["bundle missing"])
        #expect(!codexOnly.ready(for: .unknown("opencode")))
        #expect(codexOnly.problems(for: .unknown("opencode")) == ["The SDK runtime doesn't run opencode."])
    }

    /// crow#1872 review: a Codex on the host is no use while the bundle's
    /// runner can't start it, so the status says Codex can't run, and why.
    @Test("A runner that starts Claude only keeps Codex from being ready, whatever the host's codex")
    func runnerHarnessesGateTheHost() {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let noClaude = AgentRuntimeComponentStatus(found: false, ok: false, problem: "no claude")
        let refusal = "This Crow's SDK runtime runner can't start codex (it runs claude)."
        #expect(AgentRuntimeHarness.runnerRefusal(.codex, runs: ["claude"]) == refusal)

        // A bundle built before crow#1872 names none: claude only.
        for listed in [nil, ["claude"]] as [[String]?] {
            let bundle = AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: listed)
            #expect(bundle.runnerHarnesses == ["claude"])
            #expect(bundle.runs(.claude) && !bundle.runs(.codex))

            let both = AgentRuntimeStatus(bundle: bundle, node: ok, claude: ok, codex: ok)
            #expect(both.ready && both.ready(for: .claude) && !both.ready(for: .codex))
            #expect(both.problems(for: .codex) == [refusal])
            // An installed Codex that can't run yet is a warning beside Claude Code.
            #expect(both.warnings == [refusal])

            let codexOnly = AgentRuntimeStatus(bundle: bundle, node: ok, claude: noClaude, codex: ok)
            #expect(!codexOnly.ready)
            #expect(codexOnly.problems == ["no claude", refusal])
        }
        // A bundle that is missing says only that.
        let missing = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: false, problem: "bundle missing"), node: ok, claude: ok, codex: ok)
        #expect(missing.problems(for: .codex) == ["bundle missing"])
    }
}
