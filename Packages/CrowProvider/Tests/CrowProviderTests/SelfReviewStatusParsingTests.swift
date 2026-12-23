import XCTest
import CrowCore
@testable import CrowProvider

/// CROW-1767: `parsePRNode` reads the head's `crow/review` self-review status
/// (CROW-1766) off the status rollup the viewer-PR query already fetches, and
/// keeps it out of the CI classifiers. `checksState` still counts it.
final class SelfReviewStatusParsingTests: XCTestCase {

    private func status(_ context: String, _ state: String, createdAt: String) -> [String: Any] {
        ["__typename": "StatusContext", "context": context, "state": state, "createdAt": createdAt]
    }

    private func checkRun(_ name: String, _ conclusion: String) -> [String: Any] {
        [
            "__typename": "CheckRun", "name": name, "status": "COMPLETED", "conclusion": conclusion,
            "startedAt": "2026-12-17T10:00:00Z",
            "checkSuite": ["workflowRun": ["workflow": ["name": "Tests"]]],
        ]
    }

    private func prNode(rollupState: String, contexts: [[String: Any]]) -> [String: Any] {
        [
            "number": 365, "url": "https://github.com/dgershman/pndr/pull/365", "state": "OPEN",
            "headRefOid": "abc1234",
            "repository": ["nameWithOwner": "dgershman/pndr"],
            "statusCheckRollup": ["state": rollupState, "contexts": ["nodes": contexts]],
        ]
    }

    func testNoStatusIsMissing() throws {
        let rec = try XCTUnwrap(GitHubCodeBackend.parsePRNode(
            prNode(rollupState: "SUCCESS", contexts: [checkRun("Lint", "SUCCESS")])))
        XCTAssertEqual(rec.selfReviewState, .missing)
        XCTAssertEqual(rec.checksState, "SUCCESS")
    }

    func testEachStatusStateMaps() throws {
        let cases: [(String, SelfReviewState)] = [
            ("PENDING", .pending), ("EXPECTED", .pending), ("SUCCESS", .passing),
            ("FAILURE", .failing), ("ERROR", .errored),
        ]
        for (state, expected) in cases {
            let rec = try XCTUnwrap(GitHubCodeBackend.parsePRNode(prNode(
                rollupState: "SUCCESS",
                contexts: [status("crow/review", state, createdAt: "2026-12-17T10:00:00Z")])))
            XCTAssertEqual(rec.selfReviewState, expected, state)
        }
    }

    func testTheLatestStatusWins() throws {
        // `pending` from `crow review self-start`, then the verdict.
        let rec = try XCTUnwrap(GitHubCodeBackend.parsePRNode(prNode(rollupState: "FAILURE", contexts: [
            status("crow/review", "FAILURE", createdAt: "2026-12-17T10:05:00Z"),
            status("crow/review", "PENDING", createdAt: "2026-12-17T10:00:00Z"),
        ])))
        XCTAssertEqual(rec.selfReviewState, .failing)
        // CROW-1770: the time of the status that won, which closes a
        // self-review round only when it postdates the review session.
        XCTAssertEqual(rec.selfReviewAt, IssueDate.parse("2026-12-17T10:05:00Z"))
    }

    func testNoStatusHasNoTime() throws {
        let rec = try XCTUnwrap(GitHubCodeBackend.parsePRNode(
            prNode(rollupState: "SUCCESS", contexts: [checkRun("Lint", "SUCCESS")])))
        XCTAssertNil(rec.selfReviewAt)
    }

    func testAFailingSelfReviewIsNotAFailingCheck() throws {
        let rec = try XCTUnwrap(GitHubCodeBackend.parsePRNode(prNode(rollupState: "FAILURE", contexts: [
            checkRun("Lint", "SUCCESS"),
            status("crow/review", "FAILURE", createdAt: "2026-12-17T10:05:00Z"),
        ])))
        XCTAssertEqual(rec.selfReviewState, .failing)
        // The gates that need SUCCESS still see the red.
        XCTAssertEqual(rec.checksState, "FAILURE")
        // The CI classifiers don't.
        XCTAssertEqual(rec.failedCheckNames, [])
        XCTAssertFalse(rec.hasNonGateTerminalNonSuccess)
    }

    func testAPendingSelfReviewIsNotAPendingCIRun() throws {
        let rec = try XCTUnwrap(GitHubCodeBackend.parsePRNode(prNode(rollupState: "PENDING", contexts: [
            checkRun("Lint", "SUCCESS"),
            status("crow/review", "PENDING", createdAt: "2026-12-17T10:05:00Z"),
        ])))
        XCTAssertEqual(rec.selfReviewState, .pending)
        XCTAssertEqual(rec.checksState, "PENDING")
        XCTAssertFalse(rec.anyCheckPending)
    }

    func testARealFailureNextToASelfReviewIsStillReported() throws {
        let rec = try XCTUnwrap(GitHubCodeBackend.parsePRNode(prNode(rollupState: "FAILURE", contexts: [
            checkRun("Lint", "FAILURE"),
            status("crow/review", "FAILURE", createdAt: "2026-12-17T10:05:00Z"),
        ])))
        XCTAssertEqual(rec.failedCheckNames, ["Lint"])
        XCTAssertTrue(rec.hasNonGateTerminalNonSuccess)
    }

    func testAnotherStatusContextIsUntouched() throws {
        let rec = try XCTUnwrap(GitHubCodeBackend.parsePRNode(prNode(rollupState: "FAILURE", contexts: [
            status("ci/other", "FAILURE", createdAt: "2026-12-17T10:05:00Z"),
        ])))
        XCTAssertEqual(rec.selfReviewState, .missing)
        XCTAssertEqual(rec.failedCheckNames, ["ci/other"])
    }
}
