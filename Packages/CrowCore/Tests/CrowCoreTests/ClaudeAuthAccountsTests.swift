import Foundation
import Testing
@testable import CrowCore

/// Claude accounts (crow#1616): one per distinct Claude config dir, the
/// default first, labelled with workspace names. Pure: real paths come from
/// an injected resolver, so nothing on disk is read.
@Suite("ClaudeAuthAccounts")
struct ClaudeAuthAccountsTests {
    static let home = "/Users/op"
    static let gateway = WorkspaceGateway(baseURL: "https://gw.example.test/v1", customHeaders: ["X-Key": "op://v/i/k"])

    static func ws(_ name: String, dir: String? = nil, gateway: WorkspaceGateway? = nil) -> WorkspaceInfo {
        WorkspaceInfo(name: name, sessionEnv: dir.map { [ClaudeAccount.configDirKey: $0] }, gateway: gateway)
    }

    /// `/link/work` is a symlink to `/real/work`.
    static func real(_ path: String) -> String {
        path.hasPrefix("/link/") ? "/real/" + path.dropFirst("/link/".count) : path
    }

    @Test("Default is the login shell's CLAUDE_CONFIG_DIR, else ~/.claude")
    func defaultDir() {
        #expect(ClaudeAccounts.defaultConfigDir(loginEnv: [:], home: Self.home) == "/Users/op/.claude")
        #expect(ClaudeAccounts.defaultConfigDir(loginEnv: ["CLAUDE_CONFIG_DIR": " "], home: Self.home)
            == "/Users/op/.claude")
        #expect(ClaudeAccounts.defaultConfigDir(loginEnv: ["CLAUDE_CONFIG_DIR": "~/alt"], home: Self.home)
            == "/Users/op/alt")
    }

    @Test("One account per distinct real dir; two workspaces on one dir share a row")
    func distinctDirs() {
        let accounts = ClaudeAccounts.resolve(
            workspaces: [
                Self.ws("Zeta", dir: "/link/work"),
                Self.ws("Alpha", dir: "/real/work"),
                Self.ws("Home"),
                Self.ws("Personal", dir: "~/.claude-personal"),
                Self.ws("Explicit", dir: "~/.claude"),
                Self.ws("Relative", dir: "relative/dir"),
            ],
            loginEnv: [:], home: Self.home, realPath: Self.real)
        #expect(accounts.map(\.name) == ["Default", "Alpha, Zeta", "Personal"])
        #expect(accounts[0].isDefault && accounts[0].configDir == nil)
        // A workspace that names the default dir, or none (or a relative one), uses the default.
        #expect(accounts[0].workspaces == ["Explicit", "Home", "Relative"])
        #expect(accounts[1].configDir == "/real/work") // first by name
        #expect(accounts[1].id == ClaudeAccounts.id(forRealPath: "/real/work"))
        #expect(accounts[2].configDir == "/Users/op/.claude-personal")
        // Ids are opaque and stable; no path in them.
        #expect(accounts[1].id.hasPrefix("dir-") && accounts[1].id.count == 20)
        #expect(!accounts.contains { $0.id.contains("/") })
        #expect(ClaudeAccounts.id(forRealPath: "/real/work") == ClaudeAccounts.id(forRealPath: "/real/work"))
        #expect(ClaudeAccounts.id(forRealPath: "/real/work") != ClaudeAccounts.id(forRealPath: "/real/other"))
    }

    @Test("With no workspaces there is exactly the default account")
    func onlyDefault() {
        let accounts = ClaudeAccounts.resolve(workspaces: [], loginEnv: [:], home: Self.home, realPath: Self.real)
        #expect(accounts.count == 1 && accounts[0].id == "default" && accounts[0].name == "Default")
    }

    @Test("A session's workspace picks its account; no workspace is the default")
    func accountForWorkspace() {
        let work = Self.ws("Work", dir: "/real/work")
        let home = Self.ws("Home")
        let accounts = ClaudeAccounts.resolve(
            workspaces: [work, home], loginEnv: [:], home: Self.home, realPath: Self.real)
        #expect(ClaudeAccounts.account(for: work, in: accounts).configDir == "/real/work")
        #expect(ClaudeAccounts.account(for: home, in: accounts).isDefault)
        #expect(ClaudeAccounts.account(for: nil, in: accounts).isDefault)
        #expect(ClaudeAccounts.account(for: nil, in: []).isDefault)
    }

    @Test("A gateway endpoint only when every workspace of a non-default account has one")
    func gatewayEndpoint() {
        let accounts = ClaudeAccounts.resolve(
            workspaces: [
                Self.ws("GW", dir: "/real/gw", gateway: Self.gateway),
                Self.ws("Mixed A", dir: "/real/mixed", gateway: Self.gateway),
                Self.ws("Mixed B", dir: "/real/mixed"),
                Self.ws("Home", gateway: Self.gateway),
            ],
            loginEnv: [:], home: Self.home, realPath: Self.real)
        let byName = Dictionary(uniqueKeysWithValues: accounts.map { ($0.name, $0) })
        #expect(byName["GW"]?.endpoint(environment: [:]) == .gateway(host: "gw.example.test"))
        #expect(byName["Mixed A, Mixed B"]?.endpoint(environment: [:]) == nil)
        // The default account also serves sessions outside any workspace.
        #expect(byName["Default"]?.endpoint(environment: [:]) == nil)
        #expect(byName["Default"]?.endpoint(environment: ["ANTHROPIC_BASE_URL": "https://proxy.test"]) == .custom)
        #expect(byName["Default"]?.endpoint(environment: ["ANTHROPIC_BASE_URL": " "]) == nil)
    }
}
