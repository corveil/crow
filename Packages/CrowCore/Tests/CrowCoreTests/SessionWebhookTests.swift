import Foundation
import Testing
@testable import CrowCore

/// Webhooks for finished sessions (ADR 0054): the route that wins, what may be
/// stored, and each format's body.
@Suite struct SessionWebhookTests {
    private let workspace = UUID()

    private func session(kind: String = "work", repo: String? = "Corveil/Crow") -> WebhookSession {
        WebhookSession(
            id: UUID(), name: "fix <b> & co", kind: kind, agent: "claude-code", workspaceID: workspace,
            workspace: "corveil", repo: repo, ticketURL: "https://example.com/issues/1",
            prURL: "https://example.com/pull/2")
    }

    @Test func theNearestRouteWins() {
        let s = session()
        var routes = WebhookRoutes()
        #expect(routes.choice(for: s) == .init(webhook: nil, scope: nil))
        routes.default = "bot"
        #expect(routes.choice(for: s) == .init(webhook: "bot", scope: .default))
        routes.workspaces[workspace.uuidString] = "team"
        #expect(routes.choice(for: s) == .init(webhook: "team", scope: .workspace))
        routes.repos["corveil/crow"] = "off"
        #expect(routes.choice(for: s) == .init(webhook: nil, scope: .repo), "off stops there; it doesn't fall through")
        routes.sessions[s.id.uuidString] = "mine"
        #expect(routes.choice(for: s) == .init(webhook: "mine", scope: .session))
        #expect(routes.users(of: "bot") == ["the default"])
    }

    @Test func aManagerFollowsOnlyItsOwnRoute() {
        let s = session(kind: "manager")
        var routes = WebhookRoutes(default: "bot", workspaces: [workspace.uuidString: "team"], repos: ["corveil/crow": "r"])
        #expect(routes.choice(for: s).webhook == nil)
        routes.sessions[s.id.uuidString] = "mine"
        #expect(routes.choice(for: s).webhook == "mine")
    }

    @Test func onlySafeAddressesNamesAndHeaders() {
        for good in ["https://hooks.slack.com/services/T/B/x", "http://localhost:9000/a", "http://127.0.0.1/", "http://[::1]:8/"] {
            #expect(WebhookRules.url(good) != nil, "\(good)")
        }
        for bad in ["http://example.com/", "http://localhost.evil.com/", "ftp://x/", "https://", "https://u:p@x.com/", "", "https://x.com/a b", "x"] {
            #expect(WebhookRules.url(bad) == nil, "\(bad)")
        }
        #expect(WebhookRules.isValidName("team-slack_1"))
        for bad in ["", "off", "Inherit", "a b", "é", String(repeating: "a", count: 41)] {
            #expect(!WebhookRules.isValidName(bad), "\(bad)")
        }
        #expect(WebhookRules.isValidHeader(name: "Authorization", value: "Bearer x"))
        #expect(!WebhookRules.isValidHeader(name: "X-A", value: "a\r\nX-B: c"))
        #expect(!WebhookRules.isValidHeader(name: "X A", value: "a"))
        #expect(!WebhookRules.isValidHeader(name: "Host", value: "a"))
    }

    @Test func theFormatFollowsTheAddress() {
        func format(_ raw: String) -> WebhookFormat { .detected(for: URL(string: raw)!) }
        #expect(format("https://hooks.slack.com/services/x") == .slack)
        #expect(format("https://discord.com/api/webhooks/1/x") == .discord)
        #expect(format("https://bot.example.com/hook") == .json)
    }

    private func object(_ message: WebhookMessage, _ format: WebhookFormat) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: message.body(format)) as? [String: Any])
    }

    @Test func jsonCarriesTheReplyAndTheSession() throws {
        let s = session()
        let body = try object(WebhookMessage(at: Date(timeIntervalSince1970: 0), session: s, response: "Fixed <it>."), .json)
        #expect(body["event"] as? String == "session.done")
        #expect(body["response"] as? String == "Fixed <it>.")
        #expect(body["response_truncated"] as? Bool == false)
        let sent = try #require(body["session"] as? [String: Any])
        #expect(sent["id"] as? String == s.id.uuidString)
        #expect(sent["repo"] as? String == "Corveil/Crow")
        let silent = try object(WebhookMessage(at: Date(), session: s, response: nil), .json)
        #expect(silent["response"] is NSNull, "null, not missing")
        let long = String(repeating: "a", count: WebhookMessage.maxJSONResponse + 1)
        #expect(try object(WebhookMessage(at: Date(), session: s, response: long), .json)["response_truncated"] as? Bool == true)
    }

    @Test func aReplyCantNotifyAChannel() throws {
        let message = WebhookMessage(at: Date(), session: session(), response: "<!channel> a & b @everyone")
        let slack = try #require(try object(message, .slack)["text"] as? String)
        #expect(slack.hasPrefix("*fix &lt;b&gt; &amp; co is done*\n&lt;!channel&gt; a &amp; b"))
        #expect(slack.hasSuffix("https://example.com/pull/2"))
        let discord = try object(message, .discord)
        let mentions = try #require(discord["allowed_mentions"] as? [String: Any])
        #expect((mentions["parse"] as? [String]) == [])
    }

    @Test func aLongReplyFitsDiscord() throws {
        let message = WebhookMessage(at: Date(), session: session(), response: String(repeating: "👩‍👩‍👧é", count: 900))
        let text = try #require(try object(message, .discord)["content"] as? String)
        #expect(text.utf16.count <= 2000)
        #expect(text.contains("…\nhttps://example.com/pull/2"))
    }

    @Test func aNeedSaysWhatItWaitsFor() throws {
        let s = session()
        let message = WebhookMessage(
            event: .needsYou, at: Date(timeIntervalSince1970: 0), session: s, response: nil,
            needs: [
                SessionNeed(.mergeAsk, message: "PR #2 is approved <!here>.", since: Date(timeIntervalSince1970: 0)),
                SessionNeed(.question, message: "Which one?"),
            ])
        let body = try object(message, .json)
        #expect(body["event"] as? String == "session.needs_you")
        let needs = try #require(body["needs"] as? [[String: Any]])
        #expect(needs.map { $0["kind"] as? String } == ["merge_ask", "question"])
        #expect(needs[0]["since"] as? String == "1970-01-01T00:00:00Z")
        let slack = try #require(try object(message, .slack)["text"] as? String)
        #expect(slack.hasPrefix("*fix &lt;b&gt; &amp; co needs you*\nPR #2 is approved &lt;!here&gt;.\nWhich one?"))
        #expect((try object(message, .discord)["content"] as? String)?.contains("Which one?") == true)
        let done = try object(WebhookMessage(at: Date(), session: s, response: "x"), .json)
        #expect(done["needs"] == nil, "only on session.needs_you")
    }
}
