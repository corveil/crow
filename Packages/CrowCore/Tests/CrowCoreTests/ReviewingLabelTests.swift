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

    @Test func onlyAnInProgressStatusWithACreatorNamesAReviewer() {
        func reviewer(_ context: String?, _ description: String?, _ creator: String?) -> String? {
            ReviewingLabel.reviewer(context: context, description: description, creator: creator)
        }
        #expect(reviewer("crow/reviewing", "Review in progress", "ada") == "ada")
        #expect(reviewer("crow/reviewing", "Review finished", "ada") == nil)
        #expect(reviewer("crow/review", "Review in progress", "ada") == nil)
        #expect(reviewer("crow/reviewing", "Review in progress", nil) == nil)
        #expect(reviewer("crow/reviewing", "Review in progress", "") == nil)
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
        let bare = ReviewingLabel.PolledPR(url: url, headSHA: "h", statusBy: nil)
        let marked = ReviewingLabel.PolledPR(url: url + "/", headSHA: "h", statusBy: "bob")
        func start(_ polled: [ReviewingLabel.PolledPR]) -> [ReviewingLabel.PolledPR] {
            ReviewingLabel.statusCorrections(polled: polled, liveReviewPRURLs: [url], viewerLogin: "ada").start
        }
        #expect(start([bare, bare]) == [bare])
        #expect(start([bare, marked]).isEmpty)
        #expect(start([.init(url: url, headSHA: "", statusBy: nil)]).isEmpty, "head not fetched")
    }
}
