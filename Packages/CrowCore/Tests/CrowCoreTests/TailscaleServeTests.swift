import Foundation
import Testing
@testable import CrowCore

/// ADR 0056: whose a `tailscale serve` port is. The JSON has the shape the
/// 1.106 CLI prints, with made-up machines.
@Suite("Who has a tailscale serve port")
struct TailscaleServeTests {
    static let name = "laptop.example.ts.net"

    private func holder(_ json: String, port: Int = 443, former: Int? = nil) throws -> TailscaleServe.Holder {
        try #require(TailscaleServe.parse(Data(json.utf8)))
            .holder(of: port, dnsName: Self.name, crowdPort: 8787, formerPort: former)
    }

    /// One HTTPS port with `handlers`, as JSON.
    private func site(_ handlers: String, host: String = Self.name, port: Int = 443, more: String = "") -> String {
        #"{"TCP":{"\#(port)":{"HTTPS":true}},"Web":{"\#(host):\#(port)":{"Handlers":{\#(handlers)}}}\#(more)}"#
    }

    private static let crowdRoot = #""/":{"Proxy":"http://127.0.0.1:8787"}"#

    @Test func aPortNobodyServesIsFree() throws {
        for json in ["{}", "null", #"{"TCP":null,"Web":null}"#] { #expect(try holder(json) == .nobody, "\(json)") }
        #expect(try holder(site(Self.crowdRoot, port: 8443)) == .nobody)
    }

    @Test func crowdsRootIsCrowds() throws {
        #expect(try holder(site(Self.crowdRoot)) == .crowd)
        // Another path that was added by hand doesn't change whose the root is.
        #expect(try holder(site(Self.crowdRoot + #","/grafana":{"Proxy":"http://127.0.0.1:3000"}"#)) == .crowd)
        #expect(try holder(site(Self.crowdRoot, host: "Laptop.example.ts.net.")) == .crowd)
    }

    @Test func anotherAppsPortIsItsOwn() throws {
        for (what, json) in [
            ("its root", site(#""/":{"Proxy":"http://127.0.0.1:3000"}"#)),
            ("one path", site(#""/grafana":{"Proxy":"http://127.0.0.1:3000"}"#)),
            ("a path beside crowd's", site(#""/mcp":{"Proxy":"http://127.0.0.1:8787/mcp"},"/a":{"Path":"/srv"}"#)),
            ("a folder", site(#""/":{"Path":"/srv/www"}"#)),
            ("another machine", site(#""/":{"Proxy":"http://192.0.2.4:8787"}"#)),
            ("TLS to crowd's port", site(#""/":{"Proxy":"https+insecure://127.0.0.1:8787"}"#)),
            ("raw TCP", #"{"TCP":{"443":{"TCPForward":"127.0.0.1:8787"}}}"#),
            ("nothing that can be told", #"{"TCP":{"443":{"HTTPS":true}}}"#),
            ("a serve running in a terminal", #"{"Foreground":{"s":\#(site(Self.crowdRoot))}}"#),
            ("a name from before, another app", site(#""/":{"Proxy":"http://127.0.0.1:3000"}"#, host: "old.example.ts.net")),
        ] {
            #expect(try holder(json) == .other, "\(what)")
        }
    }

    @Test func crowdsOwnRouteThatNoLongerWorksIsStale() throws {
        #expect(try holder(site(Self.crowdRoot, host: "old.example.ts.net")) == .stale)
        #expect(try holder(site(#""/mcp":{"Proxy":"http://127.0.0.1:8787/mcp"}"#)) == .stale)
        // crowd listened on 9000 when it made the route. Without that record
        // the port is another app's.
        let moved = site(#""/":{"Proxy":"http://127.0.0.1:9000"}"#)
        #expect(try holder(moved, former: 9000) == .stale)
        #expect(try holder(moved) == .other)
    }

    @Test func funnelIsSeen() throws {
        let on = try #require(TailscaleServe.parse(Data(
            site(Self.crowdRoot, more: #","AllowFunnel":{"laptop.example.ts.net:443":true}"#).utf8)))
        #expect(on.publicPorts == [443])
        let off = try #require(TailscaleServe.parse(Data(
            site(Self.crowdRoot, more: #","AllowFunnel":{"laptop.example.ts.net:443":false}"#).utf8)))
        #expect(off.publicPorts.isEmpty)
    }

    /// A part that can't be read must not make a port look free.
    @Test(arguments: [
        "", "No serve config", "[]", #"{"TCP":[]}"#, #"{"Web":"x"}"#, #"{"TCP":{"https":{}}}"#, #"{"TCP":{"443":1}}"#,
        #"{"Web":{"laptop.example.ts.net":{}}}"#, #"{"Web":{"laptop.example.ts.net:443":[]}}"#,
        #"{"Foreground":{"s":1}}"#, #"{"AllowFunnel":{"laptop":true}}"#,
    ])
    func whatCannotBeReadIsNotAnAnswer(json: String) {
        #expect(TailscaleServe.parse(Data(json.utf8)) == nil)
    }

    @Test func theStatusSaysWhetherHTTPSIsOnAndTheAddresses() throws {
        func parse(_ own: String) throws -> TailscaleStatus {
            try #require(TailscaleStatus.parse(Data(#"{"BackendState":"Running","Self":{"ID":"n"\#(own)}}"#.utf8)))
        }
        let on = try parse(#","CapMap":{"https":null,"ssh":null},"TailscaleIPs":["100.64.0.7","fd7a::7"]"#)
        #expect(on.httpsEnabled == true)
        #expect(on.addresses == ["100.64.0.7"])
        #expect(try parse(#","CapMap":{"ssh":null}"#).httpsEnabled == false)
        // An older Tailscale doesn't say.
        #expect(try parse("").httpsEnabled == nil)
    }

    @Test func theSwitchIsKeptThroughAConfigSaveFromABrowser() throws {
        let current = AppConfig(tailscaleServe: TailscaleServeSettings(enabled: true, port: 8443, crowdPort: 8787))
        var incoming = current
        incoming.tailscaleServe = nil
        #expect(SettingsSecrets.preservingSecrets(incoming: incoming, current: current).tailscaleServe == current.tailscaleServe)
        incoming.tailscaleServe = TailscaleServeSettings(enabled: true)
        #expect(SettingsSecrets.preservingSecrets(incoming: incoming, current: AppConfig()).tailscaleServe == nil)
        #expect(SettingsSecrets.preservingSecrets(incoming: incoming, current: nil).tailscaleServe == nil)
        // A block of the wrong type is off, not a config that can't be read.
        let odd = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"tailscaleServe":true,"publicURL":"https://a.example"}"#.utf8))
        #expect(odd.tailscaleServe == nil && odd.publicURL == "https://a.example")
    }
}
