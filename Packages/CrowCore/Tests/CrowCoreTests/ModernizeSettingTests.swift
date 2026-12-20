import Foundation
import Testing
@testable import CrowCore

/// crow#1811: `autoRespond.modernizeAfterDays`, and the modernize hand-off
/// record auto-rebase keeps on a PR link.
@Suite("Modernize setting and hand-off record (crow#1811)")
struct ModernizeSettingTests {
    private func decodeSettings(_ json: String) throws -> AutoRespondSettings {
        try JSONDecoder().decode(AutoRespondSettings.self, from: Data(json.utf8))
    }

    // MARK: - modernizeAfterDays

    @Test func defaultsToSevenDays() {
        #expect(AutoRespondSettings().modernizeAfterDays == 7)
        #expect(AutoRespondSettings.defaultModernizeAfterDays == 7)
        #expect(AutoRespondSettings.modernizeAfterDaysRange == 0...365)
    }

    /// An `autoRespond` block written before the setting has no key, and gets
    /// the default.
    @Test func settingsWrittenBeforeItDecodeToTheDefault() throws {
        let old = try decodeSettings("""
            {"respondToChangesRequested":true,"respondToFailedChecks":false,
             "autoRebaseAndResolveConflicts":true,"autoReRequestReview":true,
             "prUpdateStrategy":"merge"}
            """)
        #expect(old.modernizeAfterDays == 7)
        #expect(old.autoRebaseAndResolveConflicts == true)
        #expect(old.prUpdateStrategy == .merge)

        let config = try JSONDecoder().decode(AppConfig.self, from: Data("""
            {"autoRespond":{"autoRebaseAndResolveConflicts":true},"workspaces":[]}
            """.utf8))
        #expect(config.autoRespond.modernizeAfterDays == 7)
    }

    @Test func zeroMeansOffAndSurvivesARoundTrip() throws {
        let settings = AutoRespondSettings(modernizeAfterDays: 0)
        let data = try JSONEncoder().encode(settings)
        #expect(String(decoding: data, as: UTF8.self).contains(#""modernizeAfterDays":0"#))
        #expect(try JSONDecoder().decode(AutoRespondSettings.self, from: data).modernizeAfterDays == 0)
    }

    /// A hand edit can't make `config.json` undecodable, and can't set a value
    /// the write paths would refuse.
    @Test func decodingIsLenient() throws {
        #expect(try decodeSettings(#"{"modernizeAfterDays":"two weeks"}"#).modernizeAfterDays == 7)
        #expect(try decodeSettings(#"{"modernizeAfterDays":null}"#).modernizeAfterDays == 7)
        #expect(try decodeSettings(#"{"modernizeAfterDays":-3}"#).modernizeAfterDays == 0)
        #expect(try decodeSettings(#"{"modernizeAfterDays":1000}"#).modernizeAfterDays == 365)
        #expect(try decodeSettings(#"{"modernizeAfterDays":14}"#).modernizeAfterDays == 14)
        #expect(AutoRespondSettings(modernizeAfterDays: -1).modernizeAfterDays == 0)
    }

    // MARK: - The hand-off record on a PR link

    @Test func olderStoreFilesWithoutTheRecordStillDecode() throws {
        let json = """
        {"id":"\(UUID().uuidString)","sessionID":"\(UUID().uuidString)",\
        "label":"PR #1","url":"https://github.com/corveil/crow/pull/1","linkType":"pr",\
        "autoRebaseConflictHandoff":{"headRefOid":"abc","prompts":1}}
        """
        let link = try JSONDecoder().decode(SessionLink.self, from: Data(json.utf8))
        #expect(link.autoRebaseModernizeHandoff == nil)
        #expect(link.autoRebaseConflictHandoff == AutoRebaseConflictHandoff(headRefOid: "abc", prompts: 1))
    }

    @Test func theRecordRoundTripsWithTheStoresDateEncoding() throws {
        let handoff = AutoRebaseModernizeHandoff(
            headRefOid: "c0ffee",
            baseBehindSince: Date(timeIntervalSince1970: 1_765_000_000),
            handedOffAt: Date(timeIntervalSince1970: 1_766_000_000))
        let link = SessionLink(
            sessionID: UUID(), label: "PR #1811", url: "https://github.com/corveil/crow/pull/1811",
            linkType: .pr, autoRebaseModernizeHandoff: handoff)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SessionLink.self, from: try encoder.encode(link))
        #expect(decoded.autoRebaseModernizeHandoff == handoff)
    }
}
