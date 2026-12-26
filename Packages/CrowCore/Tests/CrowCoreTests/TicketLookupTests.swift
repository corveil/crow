import Foundation
import Testing
@testable import CrowCore

/// The per-call lookups must answer as `assignedIssue(for:)` and
/// `linkedSession(for:)` do. Those scans are the rule.
@Suite struct TicketLookupTests {
    private func issue(_ id: String, _ url: String, _ provider: Provider = .jira) -> AssignedIssue {
        AssignedIssue(id: id, number: 1, title: id, state: "open", url: url, repo: "r", provider: provider)
    }

    private static let exact = "https://acme.atlassian.net/browse/PROJ-1"
    private static let sameKey = "https://acme.atlassian.net/browse/PROJ-1?focusedId=9"

    /// Whichever comes first wins, whether it matches by URL or by key.
    @Test(arguments: [[exact, sameKey], [sameKey, exact], [exact, exact], [sameKey, sameKey]])
    @MainActor func theFirstMatchWins(urls: [String]) {
        let appState = AppState()
        appState.assignedIssues = [issue("a", urls[0]), issue("b", urls[1])]
        let session = Session(name: "s", ticketURL: Self.exact)
        #expect(appState.assignedIssueLookup().issue(for: session)?.id == "a")
        #expect(appState.assignedIssue(for: session)?.id == "a")

        let first = Session(name: "first", ticketURL: urls[0]), second = Session(name: "second", ticketURL: urls[1])
        appState.sessions = [first, second]
        #expect(appState.linkedSessionLookup().session(for: issue("x", Self.exact))?.id == first.id)
        #expect(appState.linkedSession(for: issue("x", Self.exact))?.id == first.id)
    }

    @Test @MainActor func onlyJiraIssuesMatchByKey() {
        let appState = AppState()
        appState.assignedIssues = [issue("gh", Self.sameKey, .github), issue("jira", "PROJ-1")]
        let session = Session(name: "s", ticketURL: Self.exact)
        appState.sessions = [session]
        #expect(appState.assignedIssueLookup().issue(for: session)?.id == "jira")
        #expect(appState.linkedSessionLookup().session(for: appState.assignedIssues[0]) == nil)
        #expect(appState.linkedSessionLookup().session(for: appState.assignedIssues[1])?.id == session.id)
    }

    /// Random boards over a few colliding URLs, against the scans.
    @Test @MainActor func lookupsMatchTheScans() {
        var matches = (issues: 0, sessions: 0)
        for seed in 0..<300 {
            let found = compareLookups(seed: seed)
            matches.issues += found.issues
            matches.sessions += found.sessions
        }
        #expect(matches.issues > 300 && matches.sessions > 300, "too few links to prove anything: \(matches)")
    }

    @MainActor private func compareLookups(seed: Int) -> (issues: Int, sessions: Int) {
        var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        func random(_ below: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(below))
        }
        let urls = [
            "https://github.com/acme/api/issues/1", "https://github.com/acme/api/issues/2",
            "https://github.com/acme/API/issues/2", Self.exact, Self.sameKey, "PROJ-1", "PROJ-01", "PROJ-2",
            "https://acme.atlassian.net/browse/proj-1", "https://acme.atlassian.net/browse/PROJ-2/", "", "  PROJ-2 ",
        ]
        let appState = AppState()
        appState.assignedIssues = (0..<random(12)).map {
            issue("i\($0)", urls[random(urls.count)], [.github, .gitlab, .jira, .jira][random(4)])
        }
        for index in 0..<random(12) {
            let session = Session(
                name: "s\(index)", status: SessionStatus.allCases[random(SessionStatus.allCases.count)],
                kind: random(4) == 0 ? .review : .work,
                ticketURL: random(3) == 0 ? nil : urls[random(urls.count)])
            appState.sessions.append(session)
            guard random(2) == 0 else { continue }
            appState.links[session.id] = [SessionLink(
                sessionID: session.id, label: "Issue", url: urls[random(urls.count)], linkType: .ticket,
                role: random(4) == 0 ? .secondary : nil)]
        }
        let issues = appState.assignedIssueLookup(), linked = appState.linkedSessionLookup()
        var found = (issues: 0, sessions: 0)
        for session in appState.sessions {
            let expected = appState.assignedIssue(for: session)?.id
            #expect(issues.issue(for: session)?.id == expected, "seed \(seed)")
            if expected != nil { found.issues += 1 }
        }
        for issue in appState.assignedIssues {
            let expected = appState.linkedSession(for: issue)?.id
            #expect(linked.session(for: issue)?.id == expected, "seed \(seed)")
            if expected != nil { found.sessions += 1 }
        }
        return found
    }
}
