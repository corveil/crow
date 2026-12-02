import CrowCore
import CrowIPC
import Foundation
import Testing

@testable import CrowDaemon

/// The daemon's part of the `sessions:prompt` credential rules (CROW-1562,
/// ADR 0019 CROW-1561 decision 1): a token that reaches an agent must expire,
/// and `/mcp` knows which credential is calling so crowd can key its guards on
/// it. Pure: no server, no config file.
@Suite("MCP sessions:prompt credentials")
struct MCPPromptCredentialTests {

    @Test("A sessions:prompt token can't be minted without an expiry")
    func noExpiryRefused() throws {
        #expect(throws: MCPTokenRPC.Invalid.self) {
            _ = try MCPTokenRPC.mint(
                name: "pager", rawScopes: ["sessions:read", "sessions:prompt"],
                noExpiry: true, expiresInSeconds: nil)
        }
        let minted = try MCPTokenRPC.mint(
            name: "pager", rawScopes: ["sessions:prompt"], noExpiry: false, expiresInSeconds: 3600)
        #expect(minted.record.expiresAt != nil)
        // Other scopes keep the explicit "never" they had.
        let forever = try MCPTokenRPC.mint(
            name: "ci", rawScopes: ["board:read", "todos:write"], noExpiry: true, expiresInSeconds: nil)
        #expect(forever.record.expiresAt == nil)
    }

    @Test("authenticate returns the matched record, so an OAuth caller is keyed on its grant")
    func authenticateReturnsRecord() {
        let grant = UUID()
        let minted = MCPTokenStore.mint(
            name: "Claude", scopes: [.sessionsPrompt], expiresAt: Date().addingTimeInterval(3600))
        var access = minted.record
        access.grantID = grant
        let other = MCPTokenStore.mint(name: "x", scopes: [.boardRead], expiresAt: nil)
        let records = [other.record, access]

        let matched = MCPTokenStore.authenticate(minted.plaintext, in: records)
        #expect(matched?.record.id == access.id)
        #expect(matched?.scopes == [.sessionsPrompt])
        let caller = matched.map { MCPCaller(record: $0.record) }
        #expect(caller?.kind == .oauth)
        #expect(caller?.credentialID == grant)

        #expect(MCPTokenStore.authenticate("crow_mcp_nope", in: records) == nil)
        #expect(MCPTokenStore.scopes(for: minted.plaintext, in: records) == [.sessionsPrompt])

        let expired = MCPTokenStore.mint(
            name: "old", scopes: [.sessionsPrompt], expiresAt: Date().addingTimeInterval(-1))
        #expect(MCPTokenStore.authenticate(expired.plaintext, in: [expired.record]) == nil)
    }
}
