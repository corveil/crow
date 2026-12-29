import Foundation
import Testing
import CrowCore
@testable import CrowOpenCode

@Suite struct OpenCodeAgentLogSourcesTests {
    @Test func aCwdFilteredSourceForTheUsersDatabaseAndForCrows() {
        let sources = OpenCodeAgent().logSources(
            worktreePath: "/Users/j/Dev/acme-1", harnessSessionID: nil)
        // One SQLite database holds every session across every worktree, so each is
        // a `.file` source, attributed by row (cwd) inside `OpenCodeStore` — not a
        // per-file path filter.
        for s in sources {
            #expect(s.selector == .file)
            #expect(s.format == .openCodeStore)
            #expect(s.cwdFilter == "/Users/j/Dev/acme-1")
        }
        // The user's own (honors $XDG_DATA_HOME), then the SDK runtime's (crow#2038).
        #expect(sources.map(\.path) == [OpenCodeHome.databasePath(), OpenCodeHome.crowDatabasePath()])
    }

    @Test func harnessSessionIDIsIgnoredForAttribution() {
        // cwd-matching is the selector — a known id doesn't name a single file in
        // the shared database, so the source is identical either way.
        let withID = OpenCodeAgent().logSources(worktreePath: "/a/b", harnessSessionID: "ses_x")
        let withoutID = OpenCodeAgent().logSources(worktreePath: "/a/b", harnessSessionID: nil)
        #expect(withID == withoutID)
        #expect(withID[0].cwdFilter == "/a/b")
    }
}
