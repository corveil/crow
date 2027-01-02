import Foundation
import Testing
@testable import CrowCore

/// ADR 0055: reading `tailscale status --json`, `tailscale serve status --json`
/// and another Crow's descriptor. The JSON has the shape the 1.106 CLI prints,
/// with made-up machines.
@Suite("Tailscale status and the Crow descriptor")
struct TailscaleStatusTests {
    static let status = """
    {
      "Version": "1.106.7", "BackendState": "Running", "MagicDNSSuffix": "example.ts.net",
      "Self": {"ID": "nSELF", "HostName": "Laptop", "DNSName": "laptop.example.ts.net.", "OS": "macOS",
               "UserID": 2123389015752787, "Online": true, "LastSeen": "0001-01-01T00:00:00Z"},
      "Peer": {
        "nodekey:a": {"ID": "nMINI", "HostName": "The Mini", "DNSName": "Mac-Mini.example.ts.net.", "OS": "macOS",
          "UserID": 2123389015752787, "Online": true, "CurAddr": "192.0.2.7:41641", "Relay": "dfw", "Active": true,
          "LastSeen": "0001-01-01T00:00:00Z"},
        "nodekey:b": {"ID": "nBOX", "HostName": "box", "DNSName": "box.example.ts.net.", "OS": "linux",
          "UserID": 2123389015752787, "Online": false, "CurAddr": "", "Relay": "iad", "Active": false,
          "LastSeen": "2027-01-01T17:31:39.823180056Z"},
        "nodekey:c": {"ID": "nPHONE", "HostName": "localhost", "DNSName": "phone.example.ts.net.", "OS": "iOS",
          "UserID": 2123389015752787, "Online": true, "CurAddr": "", "Relay": "dfw", "Active": true},
        "nodekey:d": {"ID": "nTAG", "HostName": "ci", "DNSName": "ci.example.ts.net.", "OS": "linux",
          "UserID": 99, "Tags": ["tag:ci"], "Online": true, "CurAddr": "", "PeerRelay": "192.0.2.9:1", "Relay": "dfw"},
        "nodekey:e": {"ID": "nOTHER", "HostName": "theirs", "DNSName": "theirs.example.ts.net.", "OS": "macOS",
          "UserID": 42, "Online": true},
        "nodekey:f": {"ID": "nSHARED", "HostName": "shared", "DNSName": "shared.other.ts.net.", "OS": "linux",
          "UserID": 2123389015752787, "Online": true},
        "nodekey:g": {"ID": "nBAD", "HostName": "bad", "DNSName": "bad.example.ts.net/x@evil", "OS": "linux",
          "UserID": 2123389015752787, "Online": true},
        "nodekey:h": {"HostName": "no id"}
      },
      "User": {"2123389015752787": {"ID": 2123389015752787, "LoginName": "me@example.com"},
               "42": {"LoginName": "them@example.com"}, "99": {"LoginName": "tagged-devices"}}
    }
    """

    @Test func readsEachMachine() throws {
        let found = try #require(TailscaleStatus.parse(Data(Self.status.utf8)))
        #expect(found.isRunning)
        #expect(found.this?.webURL == "https://laptop.example.ts.net")
        // A machine with no id, or a name that can't go into a URL, is left out.
        #expect(found.peers.map(\.id) == ["nBOX", "nTAG", "nMINI", "nPHONE", "nSHARED", "nOTHER"])
        let byID = Dictionary(uniqueKeysWithValues: found.peers.map { ($0.id, $0) })

        let mini = try #require(byID["nMINI"])
        #expect(mini.name == "mac-mini")
        #expect(mini.dnsName == "mac-mini.example.ts.net")
        #expect(mini.online && mini.lastSeen == nil)
        #expect(mini.owner == "me@example.com")
        #expect(mini.path == .direct)
        #expect(mini.isOperators && mini.canRunCrow)

        let box = try #require(byID["nBOX"])
        #expect(!box.online)
        #expect(box.lastSeen.map { Int($0.timeIntervalSince1970) } == 1_798_824_699)
        // Its nearest relay, and no traffic: no path yet.
        #expect(box.path == nil)

        #expect(byID["nPHONE"]?.path == .relayed)
        #expect(byID["nPHONE"]?.canRunCrow == false)
        #expect(byID["nTAG"]?.path == .relayed)
        #expect(byID["nTAG"]?.owner == nil)
        #expect(byID["nTAG"]?.isOperators == true)
        #expect(byID["nOTHER"]?.isOperators == false)
        #expect(byID["nSHARED"]?.isOperators == false)
    }

    /// A machine shared from another tailnet carries nothing that says so but
    /// its name.
    @Test func aTaggedMachineTakesItsTailnetsMachinesAsTheOperators() throws {
        let text = Self.status.replacingOccurrences(of: #""ID": "nSELF","#, with: #""ID": "nSELF", "Tags": ["tag:mac"],"#)
        let found = try #require(TailscaleStatus.parse(Data(text.utf8)))
        #expect(found.peers.first { $0.id == "nOTHER" }?.isOperators == true)
        #expect(found.peers.first { $0.id == "nSHARED" }?.isOperators == false)
    }

    @Test func aStoppedOrForeignAnswerIsReadForWhatItIs() {
        #expect(TailscaleStatus.parse(Data(#"{"BackendState":"Stopped","Self":null,"Peer":null}"#.utf8))
            == TailscaleStatus(state: "Stopped", this: nil, peers: []))
        #expect(TailscaleStatus.parse(Data("Tailscale is stopped.".utf8)) == nil)
        #expect(TailscaleStatus.parse(Data("[]".utf8)) == nil)
        #expect(TailscaleStatus.parse(Data("{}".utf8)) == nil)
    }

    // MARK: This machine's address

    private func serve(_ sites: [(site: String, mount: String, proxy: String)], https: Bool = true) -> String {
        var web: [String: Any] = [:]
        var tcp: [String: Any] = [:]
        for s in sites {
            web[s.site] = ["Handlers": [s.mount: ["Proxy": s.proxy]]]
            tcp[String(s.site.split(separator: ":").last!)] = https ? ["HTTPS": true] : ["HTTP": true]
        }
        return String(decoding: try! JSONSerialization.data(withJSONObject: ["TCP": tcp, "Web": web]), as: UTF8.self)
    }

    private func url(_ json: String) -> String? {
        TailscaleStatus.serveURL(Data(json.utf8), dnsName: "laptop.example.ts.net", port: 8787)
    }

    @Test func theAddressIsWhereServeSendsHTTPSToCrowd() {
        #expect(url(serve([("laptop.example.ts.net:443", "/", "http://127.0.0.1:8787")])) == "https://laptop.example.ts.net")
        #expect(url(serve([("laptop.example.ts.net:443", "/", "http://localhost:8787/")])) == "https://laptop.example.ts.net")
        #expect(url(serve([("laptop.example.ts.net:8443", "/", "http://127.0.0.1:8787")]))
            == "https://laptop.example.ts.net:8443")
        // Port 443 wins, where other Crows look.
        #expect(url(serve([("laptop.example.ts.net:443", "/", "http://127.0.0.1:8787"),
                           ("laptop.example.ts.net:10000", "/", "http://127.0.0.1:8787")])) == "https://laptop.example.ts.net")
        #expect(TailscaleServe.parse(
            Data(serve([("laptop.example.ts.net:10000", "/", "http://127.0.0.1:8787"), ("laptop.example.ts.net:443", "/", "http://127.0.0.1:8787"),
                        ("laptop.example.ts.net:8443", "/", "http://127.0.0.1:3000")]).utf8))?
            .crowdPorts(dnsName: "laptop.example.ts.net", crowdPort: 8787) == [443, 10000])
        // `tailscale serve` without --bg.
        let inner = serve([("laptop.example.ts.net:443", "/", "http://127.0.0.1:8787")])
        #expect(url(#"{"Foreground":{"session":\#(inner)}}"#) == "https://laptop.example.ts.net")
    }

    @Test func noAddressWhenServeDoesNotReachCrowd() {
        #expect(url("{}") == nil)
        #expect(url("No serve config") == nil)
        for (site, mount, proxy) in [
            ("laptop.example.ts.net:443", "/", "http://127.0.0.1:3000"),
            ("laptop.example.ts.net:443", "/crow", "http://127.0.0.1:8787"),
            ("laptop.example.ts.net:443", "/", "http://192.0.2.4:8787"),
            ("laptop.example.ts.net:443", "/", "https+insecure://127.0.0.1:8787"),
            ("other.example.ts.net:443", "/", "http://127.0.0.1:8787"),
        ] {
            #expect(url(serve([(site, mount, proxy)])) == nil, "\(site) \(mount) \(proxy)")
        }
        #expect(url(serve([("laptop.example.ts.net:80", "/", "http://127.0.0.1:8787")], https: false)) == nil)
    }

    // MARK: The descriptor

    static let id = "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F"

    @Test func theDescriptorIsSmallAndReadsBack() throws {
        let mine = CrowPeerDescriptor(machineID: Self.id, label: "Mac mini", build: "1.2.3+abc1234")
        let data = try JSONEncoder().encode(mine)
        // Public: a new key here is a decision about what strangers may read.
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["version", "machine_id", "label", "build", "protocol"])
        #expect(CrowPeerDescriptor.parse(data) == mine)
    }

    @Test func aLaterCrowsExtraFieldsAreIgnored() {
        let json = #"{"version":2,"machine_id":"\#(Self.id.lowercased())","label":" Mini ","build":"9.0+x","protocol":4,"new":[1]}"#
        #expect(CrowPeerDescriptor.parse(Data(json.utf8))
            == CrowPeerDescriptor(version: 2, machineID: Self.id, label: "Mini", build: "9.0+x", protocolVersion: 4))
    }

    @Test(arguments: [
        "", "<html></html>", "{}", "[]",
        #"{"version":1,"machine_id":"not-a-uuid","label":"a","build":"1","protocol":1}"#,
        #"{"version":1,"machine_id":"6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F","label":"  ","build":"1","protocol":1}"#,
        #"{"version":1,"machine_id":"6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F","label":"a\nb","build":"1","protocol":1}"#,
        #"{"version":1,"machine_id":"6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F","label":"a","build":"1 2","protocol":1}"#,
        #"{"version":1,"machine_id":"6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F","label":"a","build":"","protocol":1}"#,
        #"{"version":0,"machine_id":"6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F","label":"a","build":"1","protocol":1}"#,
        #"{"version":1,"machine_id":"6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F","label":"a","build":"1","protocol":"1"}"#,
    ])
    func anythingElseIsNotADescriptor(json: String) {
        #expect(CrowPeerDescriptor.parse(Data(json.utf8)) == nil)
    }

    @Test func aLongAnswerIsNotADescriptor() {
        let padding = String(repeating: "x", count: CrowPeerDescriptor.maxBytes)
        let json = #"{"version":1,"machine_id":"\#(Self.id)","label":"a","build":"1","protocol":1,"pad":"\#(padding)"}"#
        #expect(CrowPeerDescriptor.parse(Data(json.utf8)) == nil)
    }

    @Test func theHeartbeatNamesTheAddressOnlyWhenThereIsOne() throws {
        func body(_ url: String?) throws -> [String: Any] {
            let request = try #require(MachineHeartbeat.makeRequest(
                baseURL: "https://corveil.example", apiKey: "sk-citadel-TESTTESTTEST", machineID: Self.id,
                body: MachineHeartbeatBody(
                    label: "a", os: "macOS", arch: "arm64", crowVersion: "1", alwaysOn: true,
                    capabilities: .init(workspaces: [], agentKinds: []), webURL: url)))
            let data = try #require(request.httpBody)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        #expect(try body("https://laptop.example.ts.net")["web_url"] as? String == "https://laptop.example.ts.net")
        #expect(try body(nil)["web_url"] == nil)
    }
}
