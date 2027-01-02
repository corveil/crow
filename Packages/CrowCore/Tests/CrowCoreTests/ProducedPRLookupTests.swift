import Foundation
import Testing
@testable import CrowCore

/// `producedPRLookup(for:)` reads the attributions once. It must answer as a
/// scan of all of them for each session does.
@Suite struct ProducedPRLookupTests {
    /// The rule, one session at a time.
    @MainActor private func scan(_ appState: AppState, _ session: Session) -> String? {
        guard session.kind != .review else { return nil }
        let attributed = appState.prAttributions.values.filter { $0.sessionIDs.contains(session.id) }
        if let best = AppState.bestProducedPR(attributed) { return best.prURL }
        guard let link = appState.links(for: session.id).first(where: { $0.linkType == .pr }),
              Session.parseReviewPR(url: link.url) != nil else { return nil }
        return link.url
    }

    /// Random states: PRs that share sessions, a session named twice by one PR,
    /// ids of deleted sessions, and times that tie.
    @Test @MainActor func theLookupMatchesTheScan() {
        var found = 0, tied = 0
        for seed in 0..<400 {
            var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1
            func random(_ below: Int) -> Int {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                return Int(state % UInt64(below))
            }
            let appState = AppState()
            let kinds: [SessionKind] = [.work, .work, .job, .manager, .review]
            appState.sessions = (0..<(1 + random(8))).map { Session(name: "s\($0)", kind: kinds[random(kinds.count)]) }
            let ids = appState.sessions.map(\.id) + [UUID(), UUID()]
            for number in 0..<random(14) {
                let url = "https://github.com/acme/api/pull/\(number)"
                appState.prAttributions[url] = PRSessionAttribution(
                    prURL: url, repoNameWithOwner: "acme/api", prNumber: number,
                    sessionIDs: (0..<random(4)).map { _ in ids[random(ids.count)] },
                    state: ["OPEN", "MERGED", "CLOSED"][random(3)], firstSeenAt: .distantPast,
                    updatedAt: Date(timeIntervalSince1970: Double(random(3))))
            }
            for session in appState.sessions where random(2) == 0 {
                appState.links[session.id] = (0..<2).map { _ in
                    SessionLink(
                        sessionID: session.id, label: "l",
                        url: ["https://github.com/acme/api/pull/77", "not a url"][random(2)],
                        linkType: [.pr, .ticket][random(2)])
                }
            }

            let asked = appState.sessions.filter { _ in random(4) != 0 }
            let lookup = appState.producedPRLookup(for: asked)
            for session in asked {
                let expected = scan(appState, session)
                #expect(lookup.producedPR(for: session)?.url == expected, "seed \(seed)")
                #expect(appState.producedPR(for: session)?.url == expected, "seed \(seed)")
                if expected != nil { found += 1 }
                let best = appState.prAttributions.values.filter { $0.sessionIDs.contains(session.id) }
                let top = AppState.bestProducedPR(best)
                if best.filter({ ($0.state == "MERGED") == (top?.state == "MERGED") && $0.updatedAt == top?.updatedAt }).count > 1 {
                    tied += 1
                }
            }
        }
        #expect(found > 500 && tied > 50, "too little to prove anything: \(found) found, \(tied) tied")
    }
}
