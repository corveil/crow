import Foundation
import Testing

@testable import CrowCore

/// `AppConfig.publicURL` validation (CROW-1705).
@Suite("Public URL")
struct PublicURLTests {

    @Test("An https origin is stored in canonical form")
    func canonical() throws {
        #expect(try PublicURL.normalize("https://crow.example.ts.net") == "https://crow.example.ts.net")
        #expect(try PublicURL.normalize("  HTTPS://Crow.Example.TS.net/ ") == "https://crow.example.ts.net")
        #expect(try PublicURL.normalize("https://crow.example:443") == "https://crow.example")
        #expect(try PublicURL.normalize("https://crow.example:8443") == "https://crow.example:8443")
        #expect(try PublicURL.normalize("https://[::1]:8443") == "https://[::1]:8443")
    }

    @Test("Anything that is not an https origin is refused", arguments: [
        "",
        "   ",
        "crow.example.ts.net",
        "http://crow.example",
        "ftp://crow.example",
        "https://",
        "https://crow.example/mcp",
        "https://crow.example/crow/",
        "https://crow.example?x=1",
        "https://crow.example#frag",
        "https://user:pass@crow.example",
        "https://crow example",
    ])
    func refused(_ raw: String) {
        #expect(throws: PublicURL.Invalid.self) { try PublicURL.normalize(raw) }
    }

    @Test("The optional form keeps nil and blank as unset")
    func optional() throws {
        #expect(try PublicURL.normalizeOptional(nil) == nil)
        #expect(try PublicURL.normalizeOptional("  ") == nil)
        #expect(try PublicURL.normalizeOptional("https://a.example/") == "https://a.example")
        #expect(throws: PublicURL.Invalid.self) { try PublicURL.normalizeOptional("http://a.example") }
    }

    @Test("publicURL round-trips through config.json and is absent by default")
    func roundTrip() throws {
        var config = AppConfig()
        #expect(config.publicURL == nil)
        config.publicURL = "https://crow.example.ts.net"
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.publicURL == "https://crow.example.ts.net")

        let legacy = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(legacy.publicURL == nil)
    }

    @Test("publicURL is not a secret: it survives the browser round trip")
    func survivesTransport() {
        var config = AppConfig()
        config.publicURL = "https://crow.example.ts.net"
        let stripped = SettingsSecrets.strippedForTransport(config)
        #expect(stripped.publicURL == "https://crow.example.ts.net")
        let restored = SettingsSecrets.preservingSecrets(incoming: stripped, current: config)
        #expect(restored.publicURL == "https://crow.example.ts.net")
    }
}
