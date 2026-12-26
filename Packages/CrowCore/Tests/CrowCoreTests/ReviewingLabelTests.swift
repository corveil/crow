import Foundation
import Testing
@testable import CrowCore

@Suite("ReviewingLabel")
struct ReviewingLabelTests {
    private let earlier = Date(timeIntervalSince1970: 1_700_000_000)
    private let later = Date(timeIntervalSince1970: 1_700_000_100)

    @Test func latestActorIgnoresOtherLabelsAndKeepsTheNewestAdd() {
        let events = [
            ReviewingLabel.Event(label: "crow:reviewing", actor: "ada", createdAt: earlier),
            ReviewingLabel.Event(label: "bug", actor: "ada", createdAt: later),
            ReviewingLabel.Event(label: "crow:reviewing", actor: "bob", createdAt: later),
        ]
        #expect(ReviewingLabel.latestActor(in: events) == "bob")
    }

    @Test func latestActorIsCaseInsensitiveOnTheLabelName() {
        let events = [
            ReviewingLabel.Event(label: "Crow:Reviewing", actor: "Ada", createdAt: earlier),
        ]
        #expect(ReviewingLabel.latestActor(in: events) == "Ada")
    }

    @Test func equalTimestampsKeepTheLaterTimelineEvent() {
        let events = [
            ReviewingLabel.Event(label: "crow:reviewing", actor: "ada", createdAt: earlier),
            ReviewingLabel.Event(label: "crow:reviewing", actor: "bob", createdAt: earlier),
        ]
        #expect(ReviewingLabel.latestActor(in: events) == "bob")
    }

    @Test func missingActorIsNotALogin() {
        let events = [
            ReviewingLabel.Event(label: "crow:reviewing", actor: "  ", createdAt: earlier),
        ]
        #expect(ReviewingLabel.latestActor(in: events) == nil)
    }

    @Test func shouldRemoveOnlyWhenTheViewerIsTheLatestActor() {
        #expect(ReviewingLabel.shouldRemove(latestActor: "ada", viewerLogin: "ada"))
        #expect(ReviewingLabel.shouldRemove(latestActor: "Ada", viewerLogin: "ada"))
        #expect(!ReviewingLabel.shouldRemove(latestActor: "bob", viewerLogin: "ada"))
        #expect(!ReviewingLabel.shouldRemove(latestActor: nil, viewerLogin: "ada"))
        #expect(!ReviewingLabel.shouldRemove(latestActor: "ada", viewerLogin: ""))
        #expect(!ReviewingLabel.shouldRemove(latestActor: "ada", viewerLogin: "  "))
    }

    @Test func reReviewHandoffKeepsTheLabel() {
        #expect(!ReviewingLabel.shouldClear(on: .reReviewHandoff, enabled: true))
        #expect(ReviewingLabel.shouldClear(on: .completed, enabled: true))
        #expect(ReviewingLabel.shouldClear(on: .deleted, enabled: true))
        #expect(ReviewingLabel.shouldClear(on: .reaped, enabled: true))
        #expect(!ReviewingLabel.shouldClear(on: .completed, enabled: false))
        #expect(!ReviewingLabel.shouldClear(on: .deleted, enabled: false))
        #expect(!ReviewingLabel.shouldClear(on: .reaped, enabled: false))
    }

    @Test func staleSweepRemovesOnlyTheViewersLabelsWithNoLiveSession() {
        let live = "https://github.com/acme/app/pull/1"
        let mine = "https://github.com/acme/app/pull/2"
        let theirs = "https://github.com/acme/app/pull/3"
        let held = "https://github.com/acme/app/pull/4/"
        let removed = ReviewingLabel.staleRemovals(
            candidates: [
                ReviewingLabel.Candidate(url: live, latestActor: "ada"),
                ReviewingLabel.Candidate(url: mine, latestActor: "ada"),
                ReviewingLabel.Candidate(url: theirs, latestActor: "bob"),
                ReviewingLabel.Candidate(url: held, latestActor: "ADA"),
                ReviewingLabel.Candidate(url: mine, latestActor: "ada"),
            ],
            liveReviewPRURLs: [live, "https://github.com/acme/app/pull/4"],
            viewerLogin: "ada"
        )
        #expect(removed == [mine])
    }

    @Test func staleSweepRemovesNothingWhenTheViewerIsUnknown() {
        let removed = ReviewingLabel.staleRemovals(
            candidates: [ReviewingLabel.Candidate(url: "https://github.com/a/b/pull/1", latestActor: "ada")],
            liveReviewPRURLs: [],
            viewerLogin: ""
        )
        #expect(removed.isEmpty)
    }

    /// With `ci:full` on, any label change restarts the suite (crow#1975).
    @Test func aLabelOnAPRWithTheFullSuiteLabelStays() {
        let url = "https://github.com/acme/app/pull/1"
        func removed(fullSuite: Bool) -> [String] {
            ReviewingLabel.staleRemovals(
                candidates: [ReviewingLabel.Candidate(url: url, latestActor: "ada", hasFullSuiteLabel: fullSuite)],
                liveReviewPRURLs: [], viewerLogin: "ada")
        }
        #expect(removed(fullSuite: true).isEmpty)
        #expect(removed(fullSuite: false) == [url])
    }

    // MARK: The commit status (crow#1975)

    @Test func onlyAnInProgressStatusCrowWroteIsARunningReview() {
        let pr = "https://github.com/acme/app/pull/1"
        let link = ReviewingLabel.statusLink(prURL: pr, machine: "m1")
        func running(
            _ context: String? = "crow/reviewing", _ description: String? = "Review in progress",
            _ creator: String? = "ada", link: String?
        ) -> ReviewingLabel.Running? {
            .init(context: context, description: description, creator: creator, link: link)
        }
        #expect(running(link: link) == .init(reviewer: "ada", prURL: pr, machine: "m1"))
        #expect(running("crow/review", link: link) == nil)
        #expect(running("crow/reviewing", "Review finished", link: link) == nil)
        for creator in [nil, ""] { #expect(running("crow/reviewing", "Review in progress", creator, link: link) == nil) }
        for other in [nil, "", pr, "#crow-reviewing-m1", pr + "#crow-reviewing-"] { #expect(running(link: other) == nil) }
    }

    @Test func aStatusNamesAReviewerOnlyOnItsOwnPR() {
        let running = ReviewingLabel.Running(reviewer: "ada", prURL: "https://github.com/acme/app/pull/1", machine: "m1")
        #expect(running.reviewer(of: "https://github.com/Acme/app/pull/1/") == "ada")
        #expect(running.reviewer(of: "https://github.com/acme/app/pull/11") == nil)
    }

    @Test func aMachinesTagIsStableAndDoesNotShowItsID() {
        let id = "0E2B4C1A-9C1D-4F57-8E57-3B1B8E0C9A11"
        let tag = ReviewingLabel.machineTag(machineID: id)
        #expect(tag == ReviewingLabel.machineTag(machineID: id.lowercased()))
        #expect(tag.count == 12 && !id.lowercased().contains(tag.prefix(8)))
        #expect(tag != ReviewingLabel.machineTag(machineID: UUID().uuidString))
    }

    /// A status is ended by the machine that set it, once the review it names
    /// is over there, and by nobody else.
    @Test func onlyTheMachineThatSetAStatusEndsIt() {
        let one = "https://github.com/acme/app/pull/1", two = "https://github.com/acme/app/pull/2"
        let running = ReviewingLabel.Running(reviewer: "ada", prURL: one, machine: "m1")
        func ends(on polled: String, live: Set<String>, machine: String) -> Bool {
            let wrong = ReviewingLabel.statusCorrections(
                polled: [.init(url: polled, headSHA: "h", status: running)], liveReviewPRURLs: live, machine: machine)
            #expect(wrong.start.isEmpty, "a review is running on that head")
            return !wrong.end.isEmpty
        }
        #expect(ends(on: one, live: [], machine: "m1"))
        #expect(!ends(on: one, live: [], machine: "m2"), "another machine's")
        #expect(!ends(on: two, live: [one], machine: "m1"), "another PR's, still running")
        #expect(ends(on: two, live: [two], machine: "m1"), "another PR's, over")
    }

    @Test func onlyAnAnswerThatWontChangeIsARefusal() {
        for refused in [
            "gh: Not Found (HTTP 404)", "gh: Resource not accessible by personal access token (HTTP 403)",
            "gh: Validation Failed (HTTP 422)",
        ] { #expect(ReviewingLabel.isRefusal(refused)) }
        for passing in [
            "gh: API rate limit exceeded for user ID 1 (HTTP 403)",
            "gh: You have exceeded a secondary rate limit (HTTP 403)", "gh: Server Error (HTTP 502)",
            "error connecting to api.github.com",
        ] { #expect(!ReviewingLabel.isRefusal(passing)) }
    }

    @Test func aPRInTwoListsIsCorrectedOnceAndAnyStatusOnItCounts() {
        let url = "https://github.com/acme/app/pull/1"
        let bare = ReviewingLabel.PolledPR(url: url, headSHA: "h", status: nil)
        let marked = ReviewingLabel.PolledPR(url: url + "/", headSHA: "h", status: .init(reviewer: "bob", prURL: url, machine: "m2"))
        func start(_ polled: [ReviewingLabel.PolledPR]) -> [ReviewingLabel.PolledPR] {
            ReviewingLabel.statusCorrections(polled: polled, liveReviewPRURLs: [url], machine: "m1").start
        }
        #expect(start([bare, bare]) == [bare])
        #expect(start([bare, marked]).isEmpty)
        #expect(start([.init(url: url, headSHA: "", status: nil)]).isEmpty, "head not fetched")
    }
}
