import Foundation
import Testing
@testable import CrowCore

/// CROW-1767: the head's `crow/review` self-review status, and the
/// `.selfReviewFailed` edge auto-respond sends as a change request.
@Suite("SelfReviewState and the self-review-failed edge (CROW-1767)")
struct SelfReviewStateTests {
    private let sessionID = UUID()
    private let prURL = "https://github.com/dgershman/pndr/pull/365"

    @Test func mapsGitHubStatusStates() {
        #expect(SelfReviewState.from(statusState: nil) == .missing)
        #expect(SelfReviewState.from(statusState: "") == .missing)
        #expect(SelfReviewState.from(statusState: "PENDING") == .pending)
        #expect(SelfReviewState.from(statusState: "EXPECTED") == .pending)
        #expect(SelfReviewState.from(statusState: "SUCCESS") == .passing)
        #expect(SelfReviewState.from(statusState: "success") == .passing)
        #expect(SelfReviewState.from(statusState: "FAILURE") == .failing)
        #expect(SelfReviewState.from(statusState: "ERROR") == .errored)
        // Unknown is not a pass and not a verdict.
        #expect(SelfReviewState.from(statusState: "SOMETHING_NEW") == .pending)
    }

    private func status(_ selfReview: SelfReviewState, sha: String = "aaa", isOpen: Bool = true) -> PRStatus {
        PRStatus(headSha: sha, isOpen: isOpen, selfReviewState: selfReview)
    }

    private func kinds(from old: PRStatus?, to new: PRStatus) -> [PRStatusTransition.Kind] {
        PRStatus.transitions(from: old, to: new, sessionID: sessionID, prURL: prURL, prNumber: 365).map(\.kind)
    }

    @Test func firesWhenTheSelfReviewTurnsFailing() {
        #expect(kinds(from: status(.pending), to: status(.failing)) == [.selfReviewFailed])
        #expect(kinds(from: nil, to: status(.failing)) == [.selfReviewFailed])
        let transition = PRStatus.transitions(
            from: status(.pending), to: status(.failing), sessionID: sessionID, prURL: prURL, prNumber: 365)
        #expect(transition.first?.headSha == "aaa")
        #expect(transition.first?.prNumber == 365)
    }

    @Test func firesOncePerFailingHead() {
        #expect(kinds(from: status(.failing), to: status(.failing)).isEmpty)
        // A later head's review failed too: that is a new request for changes.
        #expect(kinds(from: status(.failing, sha: "aaa"), to: status(.failing, sha: "bbb")) == [.selfReviewFailed])
    }

    @Test func doesNotFireOtherwise() {
        for state in [SelfReviewState.missing, .pending, .passing, .errored] {
            #expect(kinds(from: status(.failing), to: status(state)).isEmpty)
        }
        // A review that died asks for no changes (crow#1921).
        #expect(kinds(from: status(.pending), to: status(.errored)).isEmpty)
        #expect(kinds(from: status(.pending), to: status(.failing, isOpen: false)).isEmpty)
    }

    @Test func prStatusDecodesWithoutTheField() throws {
        let json = #"{"checksPass":"passing","reviewStatus":"approved","mergeable":"mergeable","failedCheckNames":[],"isOpen":true}"#
        let decoded = try JSONDecoder().decode(PRStatus.self, from: Data(json.utf8))
        #expect(decoded.selfReviewState == .missing)
        let roundTrip = try JSONDecoder().decode(
            PRStatus.self, from: JSONEncoder().encode(PRStatus(selfReviewState: .failing)))
        #expect(roundTrip.selfReviewState == .failing)
    }
}
