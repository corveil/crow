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
        #expect(!codexOnly.ready(for: .unknown("later")))
        #expect(codexOnly.problems(for: .unknown("later")) == ["The SDK runtime doesn't run later."])
        // OpenCode (crow#2037): one that isn't installed is no problem of a
        // host that runs another, and a start names what is missing.
        let listed = AgentRuntimeBundleStatus(
            present: true, protocolVersion: 1, sdkVersion: "0.3.332", harnesses: ["claude", "codex", "opencode"])
        let host = AgentRuntimeStatus(bundle: listed, node: ok, claude: ok, codex: ok)
        #expect(host.ready && !host.ready(for: .opencode))
        #expect(host.problems.isEmpty && host.warnings.isEmpty)
        #expect(host.problems(for: .opencode) == [AgentRuntimeHost.checkOpencode(path: nil, output: nil).problem!])

        let openOnly = AgentRuntimeStatus(bundle: listed, node: ok, claude: noClaude, opencode: ok)
        #expect(openOnly.ready && openOnly.ready(for: .opencode) && openOnly.problems.isEmpty)
        #expect(!AgentRuntimeStatus(bundle: bundle, node: ok, claude: ok, opencode: ok).ready(for: .opencode),
                "a runner that doesn't list it")
        let old = AgentRuntimeHost.checkOpencode(path: "/x", output: "1.1.29")
        #expect(AgentRuntimeStatus(bundle: listed, node: ok, claude: ok, opencode: old).warnings == [old.problem!])
        #expect(AgentRuntimeStatus(bundle: listed, node: ok, claude: noClaude, opencode: old).problems
            == ["no claude", old.problem!])
    }

    @Test("opencode --version is judged against 2.6.7, in either form OpenCode prints it (crow#2037)")
    func opencode() {
        #expect(AgentRuntimeHost.opencodeMinimum == AgentRuntimeVersion("2.6.7"))
        #expect(AgentRuntimeHost.checkOpencode(path: "/x", output: "opencode v2.6.7\n")
            == AgentRuntimeComponentStatus(found: true, version: "2.6.7", ok: true))
        #expect(AgentRuntimeHost.checkOpencode(path: "/x", output: "2.10.0").ok)
        let old = AgentRuntimeHost.checkOpencode(path: "/x", output: "opencode v2.6.6")
        #expect(old.found && !old.ok)
        #expect(old.problem == "OpenCode 2.6.6 is older than 2.6.7, the oldest the Agent SDK runtime can start. Update OpenCode.")
        let one = AgentRuntimeHost.checkOpencode(path: "/x", output: "1.1.29\n")
        #expect(!one.ok && one.version == "1.1.29" && one.problem?.contains("OpenCode 1 has a different API") == true)
        #expect(!AgentRuntimeHost.checkOpencode(
            path: "/x", output: "opencode v2.6.7", minimum: AgentRuntimeVersion(major: 2, minor: 7, patch: 0)).ok)
        let silent = AgentRuntimeHost.checkOpencode(path: "/x", output: "")
        #expect(silent.found && !silent.ok && silent.problem?.contains("reported no version") == true)
        let missing = AgentRuntimeHost.checkOpencode(path: nil, output: nil)
        #expect(!missing.found && !missing.ok && missing.problem?.hasPrefix("OpenCode (`opencode`) was not found") == true)
    }

    @Test("grok --version is judged against the floor of its own major (crow#2042)")
    func grok() {
        #expect(AgentRuntimeHost.grokMinimums.map(\.description) == ["1.0.122", "2.0.31"])
        // The banner 2.x prints names the 1.x it was built with too.
        #expect(AgentRuntimeHost.checkGrok(path: "/x", output: "grok 2.0.31 (6601fc1d2a9d, public 1.0.122) [unified]\n")
            == AgentRuntimeComponentStatus(found: true, version: "2.0.31", ok: true))
        for good in ["grok 1.0.122 (6601fc1d2a9d)", "grok 1.4.0", "grok 2.1.0 (x, public 1.0.1)", "grok 3.0.0"] {
            #expect(AgentRuntimeHost.checkGrok(path: "/x", output: good).ok, "\(good)")
        }
        // 2.0.7 is newer than 1.x's floor, and still too old.
        for (banner, floor) in [
            ("grok 1.0.121", "1.0.122, the oldest 1.x"), ("grok 2.0.7 (abc, public 1.0.122) [unified]", "2.0.31, the oldest 2.x"),
            ("grok 0.9.9", "1.0.122, the oldest 1.x"),
        ] {
            let old = AgentRuntimeHost.checkGrok(path: "/x", output: banner)
            #expect(old.found && !old.ok && old.problem?.contains("is older than \(floor)") == true, "\(old)")
        }
        #expect(!AgentRuntimeHost.checkGrok(
            path: "/x", output: "grok 2.0.31", minimums: [AgentRuntimeVersion(major: 2, minor: 1, patch: 0)]).ok)
        for silent in ["", "command failed", nil] {
            let status = AgentRuntimeHost.checkGrok(path: "/x", output: silent)
            #expect(status.found && !status.ok && status.problem?.contains("reported no version") == true)
        }
        let missing = AgentRuntimeHost.checkGrok(path: nil, output: nil)
        #expect(!missing.found && !missing.ok)
        #expect(missing.problem?.hasPrefix("Grok Build (`grok`) was not found. Install Grok Build 1.0.122 (or 2.0.31) or newer") == true)
    }

    @Test("Grok Build's sign-in: parsed from the probe's last line, and signed out is only a warning (crow#2042)")
    func grokAccount() {
        let at = Date(timeIntervalSince1970: 0)
        func answer(_ fields: String) -> String { "(node:1) a warning\n{\"type\":\"grok_account\",\(fields)}\n" }
        for state in ["signed_in", "environment"] {
            let status = GrokAccountStatus(probeOutput: answer("\"ok\":true,\"state\":\"\(state)\""), checkedAt: at)
            #expect(status.state?.rawValue == state && status.warning == nil)
        }
        let out = GrokAccountStatus(probeOutput: answer(#""ok":true,"state":"signed_out""#), checkedAt: at)
        #expect(out.state == .signedOut && out.warning?.contains("run `grok login`") == true)
        // No answer, half an answer, and a state this crowd doesn't know: a
        // problem to read, never a state.
        for bad in ["", "not json", "{\"type\":\"grok_account\",\"ok\":tr", "{\"type\":\"codex_account\",\"ok\":true,\"state\":\"signed_in\"}",
                    answer(#""ok":true,"state":"later""#), answer(#""ok":false,"problem":"it broke""#)] {
            let status = GrokAccountStatus(probeOutput: bad, checkedAt: at)
            #expect(status.state == nil && status.problem != nil && status.warning?.contains("couldn't ask") == true, "\(bad)")
        }

        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        func host(_ runs: [String]) -> AgentRuntimeStatus {
            AgentRuntimeStatus(
                bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: runs),
                node: ok, claude: ok, grok: ok, grokAccount: out)
        }
        let ready = host(["claude", "grok"])
        #expect(ready.ready(for: .grok) && ready.problems.isEmpty && ready.warnings == [out.warning!])
        #expect(!host(["claude"]).warnings.contains(out.warning!), "not of a Grok Build that can't start here")
    }

    @Test("agy --version is judged against 1.6.1, the oldest that was tried (crow#2044)")
    func antigravity() {
        #expect(AgentRuntimeHost.antigravityMinimum.description == "1.6.1")
        for (banner, version) in [("1.6.1\n", "1.6.1"), ("agy 1.6.5\n", "1.6.5"), ("1.7.0", "1.7.0"), ("2.0.0", "2.0.0")] {
            #expect(AgentRuntimeHost.checkAntigravity(path: "/x", output: banner)
                == AgentRuntimeComponentStatus(found: true, version: version, ok: true))
        }
        for banner in ["1.6.0", "1.5.4", "0.9.9"] {
            let old = AgentRuntimeHost.checkAntigravity(path: "/x", output: banner)
            #expect(old.found && !old.ok && old.problem?.contains("\(banner) is older than 1.6.1") == true, "\(old)")
        }
        #expect(!AgentRuntimeHost.checkAntigravity(
            path: "/x", output: "1.6.5", minimum: AgentRuntimeVersion(major: 1, minor: 7, patch: 0)).ok)
        for silent in ["", "command failed", nil] {
            let status = AgentRuntimeHost.checkAntigravity(path: "/x", output: silent)
            #expect(status.found && !status.ok && status.problem?.contains("reported no version") == true)
        }
        let missing = AgentRuntimeHost.checkAntigravity(path: nil, output: nil)
        #expect(!missing.found && !missing.ok)
        #expect(missing.problem?.hasPrefix("Antigravity (`agy`) was not found. Install Antigravity 1.6.1 or newer") == true)
    }

    @Test("Antigravity's sign-in: parsed from the probe's last line, and signed out is only a warning (crow#2044)")
    func antigravityAccount() {
        let at = Date(timeIntervalSince1970: 0)
        func answer(_ fields: String) -> String { "(node:1) a warning\n{\"type\":\"antigravity_account\",\(fields)}\n" }
        let signedIn = AntigravityAccountStatus(probeOutput: answer(#""ok":true,"state":"signed_in""#), checkedAt: at)
        #expect(signedIn.state == .signedIn && signedIn.warning == nil)
        let out = AntigravityAccountStatus(probeOutput: answer(#""ok":true,"state":"signed_out""#), checkedAt: at)
        #expect(out.state == .signedOut && out.warning?.contains("run `agy login`") == true)
        for bad in ["", "not json", "{\"type\":\"antigravity_account\",\"ok\":tr", "{\"type\":\"grok_account\",\"ok\":true,\"state\":\"signed_in\"}",
                    answer(#""ok":true,"state":"later""#), answer(#""ok":false,"problem":"it broke""#)] {
            let status = AntigravityAccountStatus(probeOutput: bad, checkedAt: at)
            #expect(status.state == nil && status.problem != nil && status.warning?.contains("couldn't ask") == true, "\(bad)")
        }

        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        func host(_ runs: [String]) -> AgentRuntimeStatus {
            AgentRuntimeStatus(
                bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: runs),
                node: ok, claude: ok, antigravity: ok, antigravityAccount: out)
        }
        let ready = host(["claude", "antigravity"])
        #expect(ready.ready(for: .antigravity) && ready.problems.isEmpty && ready.warnings == [out.warning!])
        #expect(!host(["claude"]).warnings.contains(out.warning!), "not of an Antigravity that can't start here")
    }

    @Test("Crow's OpenCode's sign-ins: parsed from the probe's last line, and signed out is only a warning (crow#2037)")
    func opencodeAccount() {
        let at = Date(timeIntervalSince1970: 0)
        let command = #"OPENCODE_DB="$HOME/x/crow.db" XDG_DATA_HOME="$HOME/x/data" opencode auth login --standalone"#
        func answer(_ fields: String) -> String {
            let quoted = command.replacingOccurrences(of: "\"", with: "\\\"")
            return "(node:1) a warning\n{\"type\":\"opencode_account\",\"sign_in_command\":\"\(quoted)\",\(fields)}\n"
        }
        let signedIn = OpencodeAccountStatus(
            probeOutput: answer(#""ok":true,"state":"signed_in","providers":[{"name":"Anthropic","source":"stored"},{"name":"OpenAI","source":"environment","variable":"OPENAI_API_KEY"}]"#),
            checkedAt: at)
        #expect(signedIn.state == .signedIn && signedIn.warning == nil && signedIn.signInCommand == command)
        #expect(signedIn.providers == [
            .init(name: "Anthropic", source: "stored"),
            .init(name: "OpenAI", source: "environment", variable: "OPENAI_API_KEY"),
        ])
        let environment = OpencodeAccountStatus(
            probeOutput: answer(#""ok":true,"state":"environment","providers":[]"#), checkedAt: at)
        #expect(environment.state == .environment && environment.warning == nil)

        let out = OpencodeAccountStatus(probeOutput: answer(#""ok":true,"state":"signed_out","providers":[]"#), checkedAt: at)
        #expect(out.warning?.contains(command) == true && out.warning?.contains("apart from yours") == true)
        // No answer, half an answer, and a state this crowd doesn't know: a
        // problem to read, never a state.
        for bad in ["", "not json", "{\"type\":\"opencode_account\",\"ok\":tr", "{\"type\":\"codex_account\",\"ok\":true,\"state\":\"signed_in\"}",
                    answer(#""ok":true,"state":"later""#), answer(#""ok":false,"problem":"it broke""#)] {
            let status = OpencodeAccountStatus(probeOutput: bad, checkedAt: at)
            #expect(status.state == nil && status.problem != nil && status.warning?.contains("couldn't ask") == true, "\(bad)")
        }

        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        func host(_ runs: [String]) -> AgentRuntimeStatus {
            AgentRuntimeStatus(
                bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: runs),
                node: ok, claude: ok, opencode: ok, opencodeAccount: out)
        }
        let ready = host(["claude", "opencode"])
        #expect(ready.ready(for: .opencode) && ready.problems.isEmpty && ready.warnings == [out.warning!])
        #expect(!host(["claude"]).warnings.contains(out.warning!), "not of an OpenCode that can't start here")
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

/// Codex's sign-in and usage (crow#1875): the bundle runner's
/// `--codex-account` answer, parsed, and the ledger of plan windows that
/// answer and every Codex session's rate-limit updates feed. The answers are
/// hand-written: no test signs a Codex in.
@Suite("CodexAccountStatus")
struct CodexAccountStatusTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("The probe's last codex_account line is read; a ChatGPT sign-in carries its plan windows")
    func signedIn() throws {
        let out = """
            (node:1) ExperimentalWarning: something Node printed first
            {"type":"other","ok":true,"state":"signed_out"}
            {"type":"codex_account","ok":true,"codex_version":"0.171.0","state":"signed_in","method":"chatgpt","plan_type":"plus","requires_openai_auth":true,"usage":{"rate_limits":[{"window":"five_hour","status":"allowed","used_percent":12.5,"resets_at":"2026-12-22T15:00:00Z"}],"rate_limits_available":true},"problem":null}

            """
        let account = CodexAccountStatus(probeOutput: out, checkedAt: now)
        #expect(account.state == .signedIn && account.method == "chatgpt" && account.planType == "plus")
        #expect(account.hasPlanWindows)
        #expect(account.rateLimits == [
            AgentRuntimeRateLimit(window: "five_hour", status: .allowed, usedPercent: 12.5, resetsAt: "2026-12-22T15:00:00Z"),
        ])
        #expect(account.warning == nil && account.problem == nil)
        #expect(account.checkedAt == now)
    }

    @Test("Signed out says to run codex login; an API key or a provider that needs none has no plan windows")
    func signedOutAndNoPlan() {
        let out = #"{"type":"codex_account","ok":true,"state":"signed_out","method":null,"plan_type":null,"usage":null,"problem":null}"#
        let signedOut = CodexAccountStatus(probeOutput: out, checkedAt: now)
        #expect(signedOut.state == .signedOut && !signedOut.hasPlanWindows)
        #expect(signedOut.warning == CodexAccountStatus.signedOutWarning)
        #expect(CodexAccountStatus.signedOutWarning.contains("run `codex login`"))
        #expect(CodexAccountStatus.signedOutWarning.contains("doesn't sign Codex in or read its credentials"))

        let key = CodexAccountStatus(
            probeOutput: #"{"type":"codex_account","ok":true,"state":"signed_in","method":"apiKey","usage":{"rate_limits":[]}}"#,
            checkedAt: now)
        #expect(key.state == .signedIn && !key.hasPlanWindows && key.rateLimits == nil && key.warning == nil)
        let none = CodexAccountStatus(
            probeOutput: #"{"type":"codex_account","ok":true,"state":"not_required"}"#, checkedAt: now)
        #expect(none.state == .notRequired && none.warning == nil)
    }

    @Test("A refused probe, garbage, nothing or an unknown state is a problem and a warning, not a state")
    func failures() {
        let cases: [(String, String)] = [
            (#"{"type":"codex_account","ok":false,"state":null,"problem":"Codex didn't answer account/read in 12 s"}"#,
             "didn't answer account/read"),
            (#"{"type":"codex_account","ok":true,"state":"half_signed_in"}"#, "Codex didn't say."),
            ("", "didn't answer"),
            ("node: bad option: --codex-account\n", "didn't answer"),
            ("{not json", "didn't answer"),
        ]
        for (out, expected) in cases {
            let account = CodexAccountStatus(probeOutput: out, checkedAt: now)
            #expect(account.state == nil, "\(out)")
            #expect(account.problem?.contains(expected) == true, "\(account.problem ?? "nil")")
            #expect(account.warning?.hasPrefix("Crow couldn't ask Codex whether it's signed in: ") == true)
        }
    }

    @Test("Status warns of a sign-out only for a Codex it can start, and a sign-out never blocks readiness")
    func statusWarnings() {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let bundle = AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "codex"])
        let signedOut = CodexAccountStatus(state: .signedOut, checkedAt: now)
        let status = AgentRuntimeStatus(bundle: bundle, node: ok, claude: ok, codex: ok, codexAccount: signedOut)
        #expect(status.ready && status.ready(for: .codex))
        #expect(status.warnings == [CodexAccountStatus.signedOutWarning])
        #expect(status.problems(for: .codex).isEmpty)

        // A runner that can't start Codex: its reason, not the sign-in.
        let claudeOnly = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude"]),
            node: ok, claude: ok, codex: ok, codexAccount: signedOut)
        #expect(!claudeOnly.warnings.contains(CodexAccountStatus.signedOutWarning))
    }

    @Test("The ledger keeps each window's newest reading, never rolls one back, and lists five_hour and seven_day first")
    func ledger() {
        let ledger = CodexUsageLedger()
        let t0 = now
        let t1 = now.addingTimeInterval(60)
        ledger.record([
            AgentRuntimeRateLimit(window: "seven_day", status: .allowed, usedPercent: 30),
            AgentRuntimeRateLimit(window: "five_hour", status: .allowed, usedPercent: 10),
            AgentRuntimeRateLimit(window: "gpt-5-codex:primary", status: .allowed, usedPercent: 1),
        ], at: t0)
        // Sparse: an update that names only five_hour leaves seven_day as it was.
        ledger.record([AgentRuntimeRateLimit(window: "five_hour", status: .rejected, usedPercent: 100)], at: t1)
        // A late reading from before never rolls five_hour back.
        ledger.record([AgentRuntimeRateLimit(window: "five_hour", status: .allowed, usedPercent: 5)], at: t0)
        let readings = ledger.snapshot()
        #expect(readings.map(\.limit.window) == ["five_hour", "seven_day", "gpt-5-codex:primary"])
        #expect(readings[0].limit.usedPercent == 100 && readings[0].limit.status == .rejected)
        #expect(readings[0].observedAt == t1)
        #expect(readings[1].limit.usedPercent == 30 && readings[1].observedAt == t0)
        ledger.clear()
        #expect(ledger.snapshot().isEmpty)
    }

    @Test("A window that has reset since its reading is left out of the ledger's current windows")
    func ledgerLeavesOutAResetWindow() throws {
        let ledger = CodexUsageLedger()
        let reset = "2026-12-22T15:00:00.000Z"
        let resetAt = try #require(AgentRuntimeRateLimit.date(reset))
        ledger.record([
            AgentRuntimeRateLimit(window: "five_hour", status: .rejected, usedPercent: 100, resetsAt: reset),
            AgentRuntimeRateLimit(window: "seven_day", status: .allowed, usedPercent: 41, resetsAt: "2026-12-28T09:00:00Z"),
            AgentRuntimeRateLimit(window: "gpt-5-codex:primary", status: .allowed, usedPercent: 1),
        ], at: resetAt.addingTimeInterval(-3600))
        #expect(ledger.snapshot(at: resetAt.addingTimeInterval(-1)).map(\.limit.window)
            == ["five_hour", "seven_day", "gpt-5-codex:primary"])
        // From its reset on, the 5-hour reading (and its "limit reached") is stale.
        #expect(ledger.snapshot(at: resetAt).map(\.limit.window) == ["seven_day", "gpt-5-codex:primary"])
        // A window with no reset time stays; with no time given, every window does.
        #expect(ledger.snapshot().count == 3)
        // The next reading brings it back.
        ledger.record([AgentRuntimeRateLimit(window: "five_hour", status: .allowed, usedPercent: 2,
                                             resetsAt: "2026-12-22T20:00:00.000Z")], at: resetAt.addingTimeInterval(60))
        #expect(ledger.snapshot(at: resetAt.addingTimeInterval(120)).first?.limit.usedPercent == 2)
        #expect(AgentRuntimeRateLimit.date("2026-12-22T15:00:00Z") == resetAt, "with or without milliseconds")
    }
}
