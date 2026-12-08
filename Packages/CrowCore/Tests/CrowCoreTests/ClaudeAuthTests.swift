import Foundation
import Testing
@testable import CrowCore

/// Claude sign-in's pure rules (crow#1616): the link and code rules, `claude
/// auth status` parsing, plan labels, the signed-in rule and method / label
/// precedence. No process is run.
@Suite("ClaudeAuth")
struct ClaudeAuthTests {

    // MARK: Links

    @Test("https on each allowed host, and its subdomains, passes")
    func allowedLinks() {
        for link in [
            "https://claude.ai/oauth/authorize?code=true&client_id=abc&state=xyz",
            "https://claude.com/cai/oauth/authorize?x=1",
            "https://anthropic.com/login",
            "https://console.anthropic.com/oauth/authorize?scope=a%20b",
            "https://platform.claude.com/x",
            "HTTPS://CLAUDE.AI/upper",
            "  https://claude.ai/padded \n",
        ] {
            #expect(ClaudeAuth.signInURL(link) != nil, "\(link)")
        }
        #expect(ClaudeAuth.signInURL("  https://claude.ai/x\n") == "https://claude.ai/x")
    }

    @Test("http, userinfo, whitespace, over-long links and look-alike hosts fail")
    func rejectedLinks() {
        let long = "https://claude.ai/" + String(repeating: "a", count: ClaudeAuth.maxURLLength)
        for link in [
            "http://claude.ai/oauth/authorize",
            "https://user@claude.ai/x",
            "https://user:pw@claude.ai/x",
            "https://:pw@claude.ai/x",
            "https://claude.ai/a b",
            "https://claude.ai/a\tb",
            long,
            "https://evilclaude.ai/x",
            "https://claude.ai.evil.com/x",
            "https://anthropic.com.evil.com/x",
            "https://notanthropic.com/x",
            "https://claude.ai@evil.com/x",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "https:///nohost",
            "claude.ai/x",
            "",
            "   ",
        ] {
            #expect(ClaudeAuth.signInURL(link) == nil, "\(link.prefix(60))")
        }
        // Exactly at the cap still passes.
        let atCap = "https://claude.ai/" + String(repeating: "a", count: ClaudeAuth.maxURLLength - 18)
        #expect(atCap.count == ClaudeAuth.maxURLLength)
        #expect(ClaudeAuth.signInURL(atCap) != nil)
    }

    @Test("A printed link is a stdout line that starts with https:// and passes the rule")
    func printedLinks() {
        #expect(ClaudeAuth.printedLink("   https://claude.ai/oauth/authorize?x=1  ")
            == "https://claude.ai/oauth/authorize?x=1")
        #expect(ClaudeAuth.printedLink("Open https://claude.ai/oauth/authorize") == nil)
        #expect(ClaudeAuth.printedLink("https://example.com/oauth") == nil)
        #expect(ClaudeAuth.printedLink("http://claude.ai/x") == nil)
        #expect(ClaudeAuth.printedLink("") == nil)
    }

    // MARK: Codes

    @Test("Codes are trimmed, non-empty, capped and whitespace-free")
    func codes() {
        #expect(ClaudeAuth.signInCode("  abc123#state-xyz \n") == "abc123#state-xyz")
        #expect(ClaudeAuth.signInCode("") == nil)
        #expect(ClaudeAuth.signInCode("   \n") == nil)
        #expect(ClaudeAuth.signInCode("abc def") == nil)
        #expect(ClaudeAuth.signInCode("abc\ndef") == nil)
        #expect(ClaudeAuth.signInCode(String(repeating: "x", count: ClaudeAuth.maxCodeLength)) != nil)
        #expect(ClaudeAuth.signInCode(String(repeating: "x", count: ClaudeAuth.maxCodeLength + 1)) == nil)
    }

    // MARK: auth status

    @Test("Signed in means exit 0 and loggedIn: true")
    func authStatus() {
        #expect(ClaudeAuth.authStatusSignedIn(exitCode: 0, stdout: #"{"loggedIn":true,"authMethod":"claude.ai"}"#))
        #expect(!ClaudeAuth.authStatusSignedIn(exitCode: 0, stdout: #"{"loggedIn":false}"#))
        #expect(!ClaudeAuth.authStatusSignedIn(exitCode: 1, stdout: #"{"loggedIn":true}"#))
        #expect(!ClaudeAuth.authStatusSignedIn(exitCode: 0, stdout: #"{"loggedIn":"true"}"#))
        #expect(!ClaudeAuth.authStatusSignedIn(exitCode: 0, stdout: "not json"))
        #expect(!ClaudeAuth.authStatusSignedIn(exitCode: 0, stdout: ""))
    }

    // MARK: Methods

    @Test("The three methods, their flags and the card's copy; subscription is the default")
    func methods() {
        #expect(ClaudeAuth.Method.allCases.map(\.rawValue) == ["claudeai", "console", "sso"])
        #expect(ClaudeAuth.Method.default == .claudeai)
        #expect(ClaudeAuth.Method.claudeai.flag == "--claudeai")
        #expect(ClaudeAuth.Method.claudeai.title == "Claude subscription")
        #expect(ClaudeAuth.Method.claudeai.detail == "Use a Claude Pro, Max, Team, or Enterprise plan.")
        #expect(ClaudeAuth.Method.console.title == "Anthropic Console")
        #expect(ClaudeAuth.Method.console.detail == "Use API usage billing from an Anthropic Console account.")
        #expect(ClaudeAuth.Method.sso.title == "Single sign-on")
        #expect(ClaudeAuth.Method.sso.detail == "Use your organization's SSO.")
    }

    // MARK: Plans

    @Test("Plan values map to Max, Ultra and the named plans")
    func plans() {
        for value in ["claude_max_subscription", "Claude Max 5x Subscription", "max", "Max Plan", "max-5", "MAX"] {
            #expect(ClaudeAuth.subscriptionPlan(value) == "Max", "\(value)")
        }
        for value in ["claude_max_20x_subscription", "max20", "Max 20"] {
            #expect(ClaudeAuth.subscriptionPlan(value) == "Ultra", "\(value)")
        }
        #expect(ClaudeAuth.subscriptionPlan("enterprise") == "Enterprise")
        #expect(ClaudeAuth.subscriptionPlan("claude_team_subscription") == "Team")
        #expect(ClaudeAuth.subscriptionPlan("Pro") == "Pro")
        #expect(ClaudeAuth.subscriptionPlan("claude-free-subscription") == "Free")
        #expect(ClaudeAuth.subscriptionPlan("business_plus") == "Business Plus")
    }

    @Test("Labels read Claude <plan> Subscription, without doubling")
    func labels() {
        #expect(ClaudeAuth.subscriptionLabel("claude_max_subscription") == "Claude Max Subscription")
        #expect(ClaudeAuth.subscriptionLabel("max20") == "Claude Ultra Subscription")
        #expect(ClaudeAuth.subscriptionLabel("pro") == "Claude Pro Subscription")
        #expect(ClaudeAuth.subscriptionLabel("claude_ultra_subscription") == "Claude Ultra Subscription")
        #expect(ClaudeAuth.subscriptionLabel("claude_business") == "Claude Business Subscription")
        #expect(ClaudeAuth.subscriptionLabel("business subscription") == "Claude Business Subscription")
        #expect(ClaudeAuth.subscriptionLabel("business") == "Claude Business Subscription")
    }

    // MARK: Signed-in rule

    @Test("A non-firstParty provider always counts as signed in")
    func thirdPartySignedIn() {
        for provider in ["bedrock", "vertex", "foundry", "gateway"] {
            #expect(ClaudeAuth.AccountInfo(tokenSource: "none", apiProvider: provider).signedIn, "\(provider)")
        }
        #expect(!ClaudeAuth.AccountInfo(tokenSource: "none", apiProvider: "firstParty").signedIn)
    }

    @Test("Only no token, no key, no email and no plan reads as signed out")
    func firstPartySignedIn() {
        #expect(ClaudeAuth.AccountInfo(tokenSource: "claude.ai").signedIn)
        #expect(ClaudeAuth.AccountInfo(tokenSource: "none", apiKeySource: "ANTHROPIC_API_KEY").signedIn)
        #expect(ClaudeAuth.AccountInfo(email: "a@b.test", tokenSource: "none").signedIn)
        #expect(ClaudeAuth.AccountInfo(subscriptionType: "max", tokenSource: "none").signedIn)
        #expect(!ClaudeAuth.AccountInfo(tokenSource: "none").signedIn)
        #expect(!ClaudeAuth.AccountInfo(tokenSource: "none", apiKeySource: "none").signedIn)
        // A probe that reported no account at all is no evidence of a login.
        #expect(!ClaudeAuth.AccountInfo().signedIn)
    }

    @Test("An API key is a key token source, or a key source other than none")
    func apiKeys() {
        for source in ["apiKey", "anthropicApiKey", "ANTHROPIC_AUTH_TOKEN", "anthropicAuthToken"] {
            #expect(ClaudeAuth.AccountInfo(tokenSource: source).hasAPIKey, "\(source)")
        }
        #expect(ClaudeAuth.AccountInfo(apiKeySource: "apiKeyHelper").hasAPIKey)
        #expect(!ClaudeAuth.AccountInfo(apiKeySource: "none").hasAPIKey)
        #expect(!ClaudeAuth.AccountInfo(tokenSource: "claude.ai").hasAPIKey)
    }

    // MARK: Method and label

    @Test("Bedrock, then a custom endpoint, then an API key, then a plan")
    func precedence() {
        let bedrock = ClaudeAuth.AccountInfo(apiKeySource: "x", apiProvider: "bedrock")
        #expect(ClaudeAuth.describe(bedrock, endpoint: .custom) == (.bedrock, "Amazon Bedrock"))

        let proxied = ClaudeAuth.AccountInfo(tokenSource: "anthropicAuthToken", apiProvider: "firstParty")
        #expect(ClaudeAuth.describe(proxied, endpoint: .gateway(host: "gw.example.test"))
            == (.customEndpoint, "Gateway (gw.example.test)"))
        #expect(ClaudeAuth.describe(proxied, endpoint: .custom) == (.customEndpoint, "Custom API endpoint"))
        #expect(ClaudeAuth.describe(proxied, endpoint: nil) == (.apiKey, "Claude API Key"))

        let both = ClaudeAuth.AccountInfo(subscriptionType: "max", apiKeySource: "ANTHROPIC_API_KEY")
        #expect(ClaudeAuth.describe(both, endpoint: nil) == (.apiKey, "Claude API Key"))

        let plan = ClaudeAuth.AccountInfo(email: "a@b.test", subscriptionType: "claude_max_subscription",
                                          tokenSource: "claude.ai", apiKeySource: "none", apiProvider: "firstParty")
        #expect(ClaudeAuth.describe(plan, endpoint: nil) == (.subscription, "Claude Max Subscription"))

        let nothing = ClaudeAuth.describe(ClaudeAuth.AccountInfo(tokenSource: "none"), endpoint: nil)
        #expect(nothing.method == nil && nothing.label == nil)
        #expect(ClaudeAuth.describe(plan, endpoint: .gateway(host: nil)).label == "Gateway")
    }

    @Test("Account info reads the probe's snake_case JSON; blanks and non-strings are missing")
    func accountInfoJSON() {
        let info = ClaudeAuth.AccountInfo(json: [
            "email": "op@example.test", "organization": " ", "subscription_type": "max",
            "token_source": "claude.ai", "api_key_source": 3, "api_provider": "firstParty",
        ])
        #expect(info == ClaudeAuth.AccountInfo(
            email: "op@example.test", subscriptionType: "max", tokenSource: "claude.ai", apiProvider: "firstParty"))
    }

    @Test("A gateway host is the base URL's host only")
    func gatewayHost() {
        #expect(ClaudeAuth.host(ofBaseURL: "https://GW.example.test:8443/v1?x=1") == "gw.example.test")
        #expect(ClaudeAuth.host(ofBaseURL: "not a url") == nil)
        #expect(ClaudeAuth.host(ofBaseURL: "") == nil)
    }
}
