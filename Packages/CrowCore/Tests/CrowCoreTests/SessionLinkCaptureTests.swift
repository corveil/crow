import Foundation
import Testing
@testable import CrowCore

/// crow#1757: secondary links are what a session produced or pointed at.
/// They are captured from its replies, kept apart from its ticket and PR, and
/// never read by a controller.
@Suite("Secondary session links")
struct SessionLinkCaptureTests {
    private func urls(_ text: String) -> [String] {
        SessionLinkCapture.candidates(inAssistantText: text).map(\.url)
    }

    // MARK: - Extraction

    @Test func urlOnItsOwnLineIsCaptured() {
        let text = """
        The dashboard is up:
        https://corveil.example.com/dash/results?run=7
        Let me know what you think.
        """
        let found = SessionLinkCapture.candidates(inAssistantText: text)
        #expect(found == [.init(label: "corveil.example.com/dash/results",
                                url: "https://corveil.example.com/dash/results?run=7")])
    }

    @Test func markdownLinkIsCapturedWithItsText() {
        let found = SessionLinkCapture.candidates(
            inAssistantText: "I published the [**plan page**](https://claude.ai/artifact/abc) for review.")
        #expect(found == [.init(label: "plan page", url: "https://claude.ai/artifact/abc")])
    }

    @Test func standaloneLineVariantsAreCaptured() {
        let text = """
        - https://a.example.com/one
        * <https://b.example.com/two>
        1. **https://c.example.com/three**
        > https://d.example.com/four.
        https://e.example.com/wiki/Foo_(bar)
        """
        #expect(urls(text) == [
            "https://a.example.com/one",
            "https://b.example.com/two",
            "https://c.example.com/three",
            "https://d.example.com/four",
            "https://e.example.com/wiki/Foo_(bar)",
        ])
    }

    @Test func urlInTheMiddleOfASentenceIsNot() {
        #expect(urls("I looked at https://example.com/x and it was fine.").isEmpty)
        #expect(urls("Dashboard: https://example.com/x").isEmpty)
    }

    @Test func codeBlocksAndInlineCodeAreSkipped() {
        let text = """
        Run this:
        ```bash
        curl https://api.example.com/v1/things
        https://in-fence.example.com/page
        ```
        ~~~
        https://tilde-fence.example.com/
        ~~~
            https://indented.example.com/
        `https://inline.example.com/`
        Use `[x](https://inline-md.example.com/)` like that.
        """
        #expect(urls(text).isEmpty)
    }

    @Test func imagesAndNonHTTPLinksAreSkipped() {
        let text = """
        ![badge](https://img.shields.io/badge.svg)
        [local](file:///Users/me/notes.md)
        [js](javascript:alert(1))
        ftp://files.example.com/x
        https://
        """
        #expect(urls(text).isEmpty)
    }

    @Test func sameURLTwiceIsOneCandidate() {
        let text = """
        https://example.com/page
        See [the page](https://example.com/page/) again.
        https://EXAMPLE.com/page#section
        """
        #expect(urls(text) == ["https://example.com/page"])
    }

    @Test func longLabelsAreCut() {
        let label = String(repeating: "x", count: 200)
        let found = SessionLinkCapture.candidates(inAssistantText: "[\(label)](https://example.com/)")
        #expect(found.first?.label.count == SessionLinkCapture.maxLabelLength)
        #expect(found.first?.label.hasSuffix("…") == true)
    }

    // MARK: - Merge

    @Test func mergeSkipsURLsTheSessionAlreadyHas() {
        let sid = UUID()
        let pr = SessionLink(sessionID: sid, label: "PR #9", url: "https://github.com/o/r/pull/9", linkType: .pr)
        let result = SessionLinkCapture.merge(
            [.init(label: "PR", url: "https://github.com/o/r/pull/9/"),
             .init(label: "Issue", url: "https://github.com/o/r/issues/1"),
             .init(label: "Dash", url: "https://dash.example.com/")],
            into: [pr], sessionID: sid, ticketURL: "https://github.com/o/r/issues/1")
        #expect(result.added.map(\.url) == ["https://dash.example.com/"])
        #expect(result.added.allSatisfy { $0.isSecondary && $0.linkType == .custom })
        #expect(result.links.count == 2)
    }

    @Test func mergeDropsTheOldestUnpinnedPastTheCap() {
        let sid = UUID()
        var existing: [SessionLink] = (0..<3).map {
            SessionLink(sessionID: sid, label: "\($0)", url: "https://e.com/\($0)", linkType: .custom, role: .secondary)
        }
        existing[0].pinned = true
        let primary = SessionLink(sessionID: sid, label: "PR", url: "https://g.com/pull/1", linkType: .pr)
        let result = SessionLinkCapture.merge(
            [.init(label: "new", url: "https://e.com/new")],
            into: [primary] + existing, sessionID: sid, cap: 3)
        // The pinned oldest stays; the oldest unpinned goes; the primary is untouched.
        #expect(result.dropped == [existing[1].id])
        #expect(result.links.map(\.url) == ["https://g.com/pull/1", "https://e.com/0", "https://e.com/2", "https://e.com/new"])
    }

    // MARK: - Model and AppState

    @Test func storeJSONWithoutARoleDecodesAsPrimary() throws {
        let json = """
        {"id":"\(UUID().uuidString)","sessionID":"\(UUID().uuidString)","label":"PR #1","url":"https://g.com/pull/1","linkType":"pr"}
        """
        let link = try JSONDecoder().decode(SessionLink.self, from: Data(json.utf8))
        #expect(link.role == nil)
        #expect(link.effectiveRole == .primary)
        #expect(!link.isSecondary)
        // A primary link encodes without the new keys, as before.
        let encoded = String(decoding: try JSONEncoder().encode(link), as: UTF8.self)
        #expect(!encoded.contains("role"))
        #expect(!encoded.contains("pinned"))
    }

    @Test func secondaryRoleRoundTrips() throws {
        let link = SessionLink(sessionID: UUID(), label: "Dash", url: "https://d.com/", linkType: .custom,
                               role: .secondary, pinned: true)
        let back = try JSONDecoder().decode(SessionLink.self, from: JSONEncoder().encode(link))
        #expect(back.isSecondary)
        #expect(back.isPinned)
        #expect(!back.isHidden)
    }

    @MainActor @Test func controllersNeverSeeASecondaryIssueOrPRLink() {
        let appState = AppState()
        let session = Session(name: "s")
        appState.sessions = [session]
        // Even mislabeled as ticket/pr (a store edited by hand), a secondary
        // link never reaches the primary view.
        appState.links[session.id] = [
            SessionLink(sessionID: session.id, label: "Epic", url: "https://github.com/o/r/issues/5",
                        linkType: .ticket, role: .secondary),
            SessionLink(sessionID: session.id, label: "Other PR", url: "https://github.com/o/r/pull/6",
                        linkType: .pr, role: .secondary),
        ]
        #expect(appState.links(for: session.id).isEmpty)
        #expect(appState.allLinks(for: session.id).count == 2)
        #expect(session.effectiveTicketURL(from: appState.allLinks(for: session.id)) == nil)
        #expect(appState.producedPR(for: session) == nil)
        var copy = session
        let adopted = copy.adoptTicketMetadataFromLinks(appState.allLinks(for: session.id))
        #expect(!adopted)
        #expect(copy.ticketURL == nil)
    }

    @MainActor @Test func visibleSecondaryLinksArePinnedFirstThenNewest() {
        let appState = AppState()
        let session = Session(name: "s", ticketURL: "https://github.com/o/r/issues/1")
        appState.sessions = [session]
        let sid = session.id
        func sec(_ n: String, pinned: Bool? = nil, hidden: Bool? = nil) -> SessionLink {
            SessionLink(sessionID: sid, label: n, url: "https://e.com/\(n)", linkType: .custom,
                        role: .secondary, pinned: pinned, hidden: hidden)
        }
        appState.links[sid] = [
            SessionLink(sessionID: sid, label: "PR", url: "https://e.com/pr", linkType: .pr),
            sec("a", pinned: true), sec("b"), sec("hidden", hidden: true), sec("c"),
            // Repeats the PR and the ticket: the header already shows those.
            sec("pr"),
            SessionLink(sessionID: sid, label: "t", url: "https://github.com/o/r/issues/1", linkType: .custom,
                        role: .secondary),
        ]
        #expect(appState.visibleSecondaryLinks(for: sid).map(\.label) == ["a", "c", "b"])
    }
}
