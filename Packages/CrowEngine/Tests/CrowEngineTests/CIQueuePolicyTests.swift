import Foundation
import Testing
import CrowCore
@testable import CrowEngine

/// The CI queue policy (crow#1787), with fixtures ported from the
/// retired `crow-ci-queue` skill's `queue_test.sh`: PR facts from GraphQL, the run
/// classification (including the false failure from the unlabeled run),
/// readiness, holder choice and ordering, and the holder's events.
@Suite("CI queue policy (crow#1787)")
struct CIQueuePolicyTests {
    // MARK: Fixture builder — `queue_test.sh`'s `mkpr`

    struct Suite_ {
        var created: String
        var runs: [(String, String?)]
        var status = "COMPLETED"
        var conclusion: String?
        var updated: String?
        var wf = "Test"
    }

    static let failClosed: [(String, String?)] = [("CI Gate", "FAILURE"), ("Lint", "SKIPPED"), ("Test (PostgreSQL)", "SKIPPED")]
    static let green: [(String, String?)] = [("Lint", "SUCCESS"), ("Test (PostgreSQL)", "SUCCESS"), ("CI Gate", "SUCCESS")]
    static let red: [(String, String?)] = [("Lint", "FAILURE"), ("Test (PostgreSQL)", "SUCCESS"), ("CI Gate", "FAILURE")]
    static let running: [(String, String?)] = [("Lint", "SUCCESS"), ("Test (PostgreSQL)", nil)]

    enum Ev { case on(String, by: String = "dgershman", name: String = "ci:full"), off(String, by: String = "dgershman") }

    /// A PR in GraphQL shape. Defaults as `mkpr`: OPEN, approved, mergeable,
    /// labels ["crow:merge"], a CI Gate check, head "h<n>" on branch "b<n>".
    static func graphQL(
        _ n: Int, state: String = "OPEN", draft: Bool = false, created: String = "2026-10-23T08:00:00Z",
        merged: String? = nil, review: String? = "APPROVED", mergeable: String = "MERGEABLE",
        mss: String = "BLOCKED", labels: [String] = ["crow:merge"], timeline: [Ev] = [],
        rollup: [String] = ["CI Gate"], suites: [Suite_] = [], head: String? = nil, branch: String? = nil,
        autoMerge: Bool = false, latestReviews: [[String: Any]]? = nil, rollupState: String? = nil,
        contexts: [[String: Any]]? = nil
    ) -> String {
        func runsJSON(_ runs: [(String, String?)]) -> [[String: Any]] {
            runs.map { ["name": $0.0, "status": $0.1 == nil ? "IN_PROGRESS" : "COMPLETED", "conclusion": $0.1 ?? NSNull()] }
        }
        let tl: [[String: Any]] = timeline.map {
            switch $0 {
            case .on(let at, let by, let name):
                return ["__typename": "LabeledEvent", "createdAt": at, "actor": ["login": by], "lbl": ["name": name]]
            case .off(let at, let by):
                return ["__typename": "UnlabeledEvent", "createdAt": at, "actor": ["login": by], "lbl": ["name": "ci:full"]]
            }
        }
        var pr: [String: Any] = [
            "number": n, "url": "https://github.com/o/r/pull/\(n)", "title": "PR \(n)",
            "state": state, "isDraft": draft, "createdAt": created, "mergedAt": merged ?? NSNull(),
            "author": ["login": "coder"], "baseRefName": "main", "headRefOid": head ?? "h\(n)",
            "headRefName": branch ?? "b\(n)", "reviewDecision": review ?? NSNull(),
            "mergeable": mergeable, "mergeStateStatus": mss,
            "autoMergeRequest": autoMerge ? ["enabledAt": "2026-10-23T10:00:00Z"] : NSNull(),
            "labels": ["nodes": labels.map { ["name": $0] }],
            "timelineItems": ["nodes": tl],
            "commits": ["nodes": [["commit": [
                "statusCheckRollup": [
                    "state": rollupState ?? NSNull(), "contexts": ["nodes": contexts ?? rollup.map { ["name": $0] }],
                ] as [String: Any],
                "checkSuites": ["nodes": suites.map { s -> [String: Any] in
                    [
                        "status": s.status, "conclusion": s.conclusion ?? NSNull(), "createdAt": s.created,
                        "updatedAt": s.updated ?? s.created,
                        "workflowRun": ["url": "https://github.com/o/r/actions/runs/\(n)", "workflow": ["name": s.wf]],
                        "checkRuns": ["nodes": runsJSON(s.runs)],
                    ]
                }],
            ]]]],
        ]
        if let latestReviews {
            pr["latestReviews"] = ["nodes": latestReviews]
            pr["reviewRequests"] = ["totalCount": 0, "nodes": [[String: Any]]()]
        }
        let root: [String: Any] = ["data": ["repository": ["pullRequest": pr]]]
        let data = try! JSONSerialization.data(withJSONObject: root)
        return String(data: data, encoding: .utf8)!
    }

    static func pr(_ n: Int, _ build: (Int) -> String = { graphQL($0) }) throws -> CIQueuePR {
        try CIQueueGitHubParse.parsePR(build(n))
    }

    static func date(_ s: String) -> Date { CIQueueGitHubParse.date(s)! }

    static func entry(_ pr: CIQueuePR, branch: String? = nil) -> CIQueueEntry {
        let session = CIQueueSessionRef(
            id: UUID(), name: "r-\(pr.number)", status: "active", branch: branch ?? "b\(pr.number)")
        return CIQueueEntry(
            tracked: CIQueueTracked(repo: "o/r", number: pr.number, url: pr.url, session: session), facts: pr)
    }

    /// GitHub's rollup stays red from the gate's run before `ci:full`, so the
    /// merge gate would refuse a PR whose suite passed (crow#1978).
    @Test func aRedGateFromBeforeTheLabelDoesNotCountOnceTheSuitePassed() throws {
        func gate(_ conclusion: String, _ at: String) -> [String: Any] {
            ["name": "CI Gate", "status": "COMPLETED", "conclusion": conclusion, "startedAt": at, "completedAt": at,
             "checkSuite": ["workflowRun": ["workflow": ["name": "Test"]]]]
        }
        let old = gate("FAILURE", "2026-10-23T10:04:58Z")
        let passed = try Self.pr(1) {
            Self.graphQL($0, rollupState: "FAILURE", contexts: [old, gate("SUCCESS", "2026-10-23T10:20:00Z")])
        }
        #expect(passed.checksState == "SUCCESS")
        let red = try Self.pr(1) { Self.graphQL($0, rollupState: "FAILURE", contexts: [old]) }
        #expect(red.checksState == "FAILURE")
    }

    /// The `queue_test.sh` holder: labeled 10:05, its suite running; the
    /// fail-closed run on the same head was created 10:04:58.
    static func holder11() throws -> CIQueuePR {
        try pr(11) {
            graphQL($0, created: "2026-10-23T09:30:00Z", labels: ["crow:merge", "ci:full"],
                    timeline: [.on("2026-10-23T10:05:00Z")],
                    suites: [Suite_(created: "2026-10-23T10:04:58Z", runs: failClosed, conclusion: "FAILURE"),
                             Suite_(created: "2026-10-23T10:05:02Z", runs: running, status: "IN_PROGRESS")])
        }
    }

    static func standardQueue() throws -> [CIQueueEntry] {
        [
            entry(try holder11()),
            entry(try pr(12) { graphQL($0, created: "2026-10-23T08:00:00Z") }),
            entry(try pr(14) { graphQL($0, labels: []) }),
            entry(try pr(15) { graphQL($0, draft: true, review: "REVIEW_REQUIRED") }),
            entry(try pr(16) { graphQL($0, created: "2026-10-23T09:00:00Z") }),
            entry(try pr(17) {
                graphQL($0, created: "2026-10-23T10:00:00Z", mergeable: "CONFLICTING", labels: ["crow:merge", "CI:Full"],
                        timeline: [.on("2026-10-23T10:30:00Z")],
                        suites: [Suite_(created: "2026-10-23T10:30:03Z", runs: running, status: "IN_PROGRESS")])
            }),
        ]
    }

    // MARK: Facts and readiness

    @Test func readinessReasons() throws {
        #expect(try Self.pr(12).ready)
        #expect(try Self.pr(14) { Self.graphQL($0, labels: []) }.reasons == ["no crow:merge"])
        #expect(try Self.pr(15) { Self.graphQL($0, draft: true, review: "REVIEW_REQUIRED") }.reasons
            == ["draft", "not approved yet"])
        #expect(try Self.pr(17) { Self.graphQL($0, mergeable: "CONFLICTING") }.reasons == ["merge conflict"])
        #expect(try Self.pr(18) { Self.graphQL($0, review: "CHANGES_REQUESTED") }.reasons == ["changes requested"])
    }

    @Test func labelMatchedCaseInsensitively() throws {
        let p = try Self.pr(17) { Self.graphQL($0, labels: ["crow:merge", "CI:Full"], timeline: [.on("2026-10-23T10:30:00Z")]) }
        #expect(p.fullLabelName == "CI:Full")
        #expect(p.labelConfirmed)
    }

    @Test func runningSuiteAfterTheLabel() throws {
        let p = try Self.holder11()
        #expect(p.run?.state == .running)
        #expect(p.run?.createdAt == Self.date("2026-10-23T10:05:02Z"))
        #expect(try Self.pr(12).run == nil)
    }

    @Test func failClosedRunBeforeTheLabelIsNotAFailure() throws {
        let p = try Self.pr(11) {
            Self.graphQL($0, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:05:00Z")],
                         suites: [Suite_(created: "2026-10-23T10:04:58Z", runs: Self.failClosed, conclusion: "FAILURE")])
        }
        #expect(p.run?.state == .pending)
    }

    @Test func redJobInTheLabeledSuiteIsAFailure() throws {
        let p = try Self.pr(11) {
            Self.graphQL($0, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:05:00Z")],
                         suites: [Suite_(created: "2026-10-23T10:04:58Z", runs: Self.failClosed, conclusion: "FAILURE"),
                                  Suite_(created: "2026-10-23T10:05:02Z", runs: Self.red, conclusion: "FAILURE",
                                         updated: "2026-10-23T10:20:00Z")])
        }
        #expect(p.run?.state == .failure)
        #expect(p.run?.failedChecks == ["Lint"])
        #expect(p.run?.completedAt == Self.date("2026-10-23T10:20:00Z"))
    }

    @Test func loneCIGateRedAfterTheLabelIsSkipped() throws {
        let p = try Self.pr(11) {
            Self.graphQL($0, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:05:00Z")],
                         suites: [Suite_(created: "2026-10-23T10:05:01Z", runs: Self.failClosed, conclusion: "CANCELLED")])
        }
        #expect(p.run?.state == .skipped)
    }

    @Test func anotherWorkflowsRedIsNotTheSuites() throws {
        let p = try Self.pr(11) {
            Self.graphQL($0, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:05:00Z")],
                         suites: [Suite_(created: "2026-10-23T10:04:58Z", runs: Self.failClosed, conclusion: "FAILURE"),
                                  Suite_(created: "2026-10-23T10:06:00Z", runs: [("CodeQL", "FAILURE")],
                                         conclusion: "FAILURE", wf: "CodeQL")])
        }
        #expect(p.run?.state == .pending)
        #expect(p.gatedWorkflows == ["Test"])
    }

    @Test func relabeledCountsFromTheLatestLabel() throws {
        let p = try Self.pr(11) {
            Self.graphQL($0, labels: ["crow:merge", "ci:full"],
                         timeline: [.on("2026-10-23T09:00:00Z"), .off("2026-10-23T09:30:00Z"), .on("2026-10-23T10:05:00Z")],
                         suites: [Suite_(created: "2026-10-23T09:00:02Z", runs: Self.red, conclusion: "FAILURE"),
                                  Suite_(created: "2026-10-23T10:04:58Z", runs: Self.failClosed, conclusion: "FAILURE")])
        }
        #expect(p.run?.state == .pending)
        #expect(p.labelConfirmed)
    }

    @Test func conventionFromGateCheckLabelOrTimeline() throws {
        #expect(try Self.pr(12).showsConvention)
        #expect(!(try Self.pr(21) { Self.graphQL($0, rollup: ["build"]) }.showsConvention))
        // A head pushed seconds ago has no checks, but its timeline shows the label (CROW-1374).
        #expect(try Self.pr(22) {
            Self.graphQL($0, timeline: [.on("2026-10-23T10:00:00Z"), .off("2026-10-23T10:01:00Z")], rollup: [])
        }.showsConvention)
    }

    /// crow#1817 review round 4: the commit each approval was given on, so
    /// a Ship PR's unattended rule reads the same answer here as in the
    /// watcher.
    @Test func readsTheCommitEachApprovalWasGivenOn() throws {
        let reviews: [[String: Any]] = [
            ["author": ["login": "ada"], "state": "APPROVED", "commit": ["oid": "abc1234"]],
            ["author": ["login": "bob"], "state": "COMMENTED", "commit": ["oid": "def5678"]],
        ]
        let stale = try Self.pr(7) { Self.graphQL($0, head: "def5678", latestReviews: reviews) }
        #expect(stale.approvedCommitOids == ["abc1234"])
        #expect(CIQueueGitHubParse.prQuery.contains("state commit { oid } }"))
        let unattended = MergeGateRules(approval: .unattended)
        #expect(MergeGate.reviewReasons(stale.gateFacts, rules: unattended) == [.approvalStale])
        let onHead = try Self.pr(7) { Self.graphQL($0, head: "abc1234", latestReviews: reviews) }
        #expect(MergeGate.reviewPasses(onHead.gateFacts, rules: unattended))
    }

    @Test func malformedResponseThrows() {
        #expect(throws: CIQueueGitHubParse.ParseError.self) { try CIQueueGitHubParse.parsePR("nope") }
        #expect(throws: CIQueueGitHubParse.ParseError.self) {
            try CIQueueGitHubParse.parsePR(#"{"errors":[{"message":"rate limited"}]}"#)
        }
    }

    @Test func parsesTrackedURLs() {
        #expect(CIQueueTracked.parse(url: "https://github.com/O/R/pull/12")! == ("o/r", 12))
        #expect(CIQueueTracked.parse(url: "https://github.com/o/r/pull/12/files")! == ("o/r", 12))
        #expect(CIQueueTracked.parse(url: "https://gitlab.example.com/g/p/-/merge_requests/1") == nil)
        #expect(CIQueueTracked.parse(url: "https://github.com/o/r/issues/1") == nil)
    }

    // MARK: Building the queue

    /// Ship chosen once the PR had `ci:full`: crowd leaves `crow:merge` off,
    /// and the PR is queued all the same.
    @Test func aShipPRWithoutTheLabelIsQueued() throws {
        var pr = try Self.pr(14) { Self.graphQL($0, labels: ["ci:full"], timeline: [.on("2026-10-23T10:05:00Z")]) }
        #expect(CIQueuePolicy.build(repo: "o/r", entries: [Self.entry(pr)], controls: nil).manualMerge.count == 1)
        pr.gate.shipsUnlabeled = true
        let s = CIQueuePolicy.build(repo: "o/r", entries: [Self.entry(pr)], controls: nil)
        #expect(s.holder?.number == 14)
        #expect(s.manualMerge.isEmpty)
    }

    @Test func standardQueueShape() throws {
        let s = CIQueuePolicy.build(repo: "o/r", entries: try Self.standardQueue(), controls: nil)
        #expect(s.holder?.number == 11)
        #expect(s.queue.map(\.number) == [12, 15, 16, 17])
        #expect(s.next?.number == 12)
        #expect(s.toStrip == [17])
        #expect(s.manualMerge.map(\.number) == [14])
    }

    @Test func aLinkedPRFromAnotherBranchIsNotQueued() throws {
        var entries = try Self.standardQueue()
        entries[4] = Self.entry(try Self.pr(16) { Self.graphQL($0, labels: ["crow:merge", "ci:full"]) }, branch: "other")
        let s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil)
        #expect(s.queue.map(\.number) == [12, 15, 17])
        #expect(!s.toStrip.contains(16))
        #expect(!entries[4].own)
    }

    @Test func orderAndHold() throws {
        let controls = CIQueueControls(repo: "o/r", order: [16], hold: [12])
        let s = CIQueuePolicy.build(repo: "o/r", entries: try Self.standardQueue(), controls: controls)
        #expect(s.queue.map(\.number) == [16, 12, 15, 17])
        #expect(s.queue.first { $0.number == 12 }?.reasons == ["held by the operator"])
        #expect(s.next?.number == 16)
    }

    @Test func letRunPRsAreOutsideTheQueue() throws {
        let controls = CIQueueControls(repo: "o/r", run: [17])
        let s = CIQueuePolicy.build(repo: "o/r", entries: try Self.standardQueue(), controls: controls)
        #expect(s.letRun.map(\.number) == [17])
        #expect(s.toStrip.isEmpty)
        #expect(!s.queue.contains { $0.number == 17 })
    }

    @Test func aManualMergePRWithARunningSuiteIsNeverStrippedOrHolder() throws {
        var entries = try Self.standardQueue()
        entries[2] = Self.entry(try Self.pr(14) {
            Self.graphQL($0, labels: ["ci:full"], timeline: [.on("2026-10-23T09:00:00Z")],
                         suites: [Suite_(created: "2026-10-23T08:59:58Z", runs: Self.failClosed, conclusion: "FAILURE"),
                                  Suite_(created: "2026-10-23T09:00:02Z", runs: Self.running, status: "IN_PROGRESS")])
        })
        let s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil)
        #expect(s.holder?.number == 11)
        #expect(s.manualMerge.first?.pr.run?.state == .running)
        #expect(!s.toStrip.contains(14))
    }

    // MARK: Holder choice

    static func green11(mss: String = "CLEAN") throws -> CIQueueEntry {
        entry(try pr(11) {
            graphQL($0, mss: mss, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:05:00Z")],
                    suites: [Suite_(created: "2026-10-23T10:04:58Z", runs: failClosed, conclusion: "FAILURE"),
                             Suite_(created: "2026-10-23T10:05:02Z", runs: green, conclusion: "SUCCESS",
                                    updated: "2026-10-23T10:20:00Z")])
        })
    }

    static func running16(labeled: String = "2026-10-23T10:01:00Z", suite: String = "2026-10-23T10:01:02Z") throws -> CIQueueEntry {
        entry(try pr(16) {
            graphQL($0, created: "2026-10-23T09:00:00Z", labels: ["crow:merge", "ci:full"], timeline: [.on(labeled)],
                    suites: [Suite_(created: "2026-10-23T09:59:00Z", runs: failClosed, conclusion: "FAILURE"),
                             Suite_(created: suite, runs: running, status: "IN_PROGRESS")])
        })
    }

    @Test func holderChoice() throws {
        var entries = try Self.standardQueue()
        entries[0] = try Self.green11()
        entries[4] = try Self.running16()
        var s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil)
        #expect(s.holder?.number == 11, "a green PR that is merging beats a running one")
        #expect(s.toStrip == [16, 17])

        entries[0] = try Self.green11(mss: "BEHIND")
        s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil)
        #expect(s.holder?.number == 16, "a green PR that is behind does not")

        entries[0] = Self.entry(try Self.pr(11) {
            Self.graphQL($0, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:00:00Z")],
                         suites: [Suite_(created: "2026-10-23T10:00:02Z", runs: Self.red, conclusion: "FAILURE",
                                         updated: "2026-10-23T10:20:00Z")])
        })
        s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil)
        #expect(s.holder?.number == 16, "running beats failed")
        #expect(s.queue.first { $0.number == 11 }?.pr.run?.state == .failure)

        entries[0] = Self.entry(try Self.pr(11) {
            Self.graphQL($0, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:00:00Z")],
                         suites: [Suite_(created: "2026-10-23T10:00:02Z", runs: Self.running, status: "IN_PROGRESS")])
        })
        s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil)
        #expect(s.holder?.number == 11, "two running: the first labeled holds")
        entries[4] = try Self.running16(labeled: "2026-10-23T09:59:30Z", suite: "2026-10-23T09:59:32Z")
        s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil)
        #expect(s.holder?.number == 16, "…whichever that is")
    }

    @Test func nothingLabeledNoHolder() throws {
        var entries = try Self.standardQueue()
        entries[0] = Self.entry(try Self.pr(11) { Self.graphQL($0, created: "2026-10-23T09:30:00Z") })
        entries[5] = Self.entry(try Self.pr(17) { Self.graphQL($0, created: "2026-10-23T10:00:00Z", mergeable: "CONFLICTING") })
        let s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil)
        #expect(s.holder == nil)
        #expect(s.next?.number == 12)
        #expect(s.toStrip.isEmpty)
    }

    @Test func keepTheCurrentHolderOnContention() throws {
        // #11 holds and failed; #16 got ci:full on approval and is running.
        // Without --keep the running one would win; the controller keeps 11.
        var entries = try Self.standardQueue()
        entries[0] = Self.entry(try Self.pr(11) {
            Self.graphQL($0, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:00:00Z")],
                         suites: [Suite_(created: "2026-10-23T10:00:02Z", runs: Self.red, conclusion: "FAILURE")])
        })
        entries[4] = try Self.running16()
        let s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil, keep: 11)
        #expect(s.holder?.number == 11)
        #expect(s.toStrip == [16, 17])
    }

    @Test func aHeldHolderIsNotKept() throws {
        let s = CIQueuePolicy.build(
            repo: "o/r", entries: try Self.standardQueue(), controls: CIQueueControls(repo: "o/r", hold: [11]), keep: 11)
        #expect(s.holder == nil)
        #expect(s.toStrip.contains(11))
    }

    // MARK: The stale-read regression (crow#1787)

    @Test func aLabelListThatLagsAStripIsNotContention() throws {
        // #16's label list still shows ci:full, but its label events say the
        // queue took it off after it went on: GitHub's read lagged the strip.
        var entries = try Self.standardQueue()
        entries[4] = Self.entry(try Self.pr(16) {
            Self.graphQL($0, created: "2026-10-23T09:00:00Z", labels: ["crow:merge", "ci:full"],
                         timeline: [.on("2026-10-23T10:01:00Z", by: "reviewer"), .off("2026-10-23T10:02:00Z", by: "crow")])
        })
        let s = CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil, keep: 11)
        #expect(!s.toStrip.contains(16))
        #expect(s.unconfirmed == [16])
        // Re-labeled after the strip: real contention again.
        entries[4] = Self.entry(try Self.pr(16) {
            Self.graphQL($0, created: "2026-10-23T09:00:00Z", labels: ["crow:merge", "ci:full"],
                         timeline: [.on("2026-10-23T10:01:00Z"), .off("2026-10-23T10:02:00Z"), .on("2026-10-23T10:03:00Z")])
        })
        #expect(CIQueuePolicy.build(repo: "o/r", entries: entries, controls: nil, keep: 11).toStrip.contains(16))
    }

    // MARK: Holder events

    static func holderWith(_ suite: Suite_, mss: String = "BLOCKED", autoMerge: Bool = false) throws -> CIQueuePR {
        try pr(11) {
            graphQL($0, mss: mss, labels: ["crow:merge", "ci:full"], timeline: [.on("2026-10-23T10:00:00Z")],
                    suites: [suite], autoMerge: autoMerge)
        }
    }

    @Test func failedHolderWaitsThenAsks() throws {
        let p = try Self.holderWith(Suite_(created: "2026-10-23T10:00:02Z", runs: Self.red, conclusion: "FAILURE",
                                           updated: "2026-10-23T10:20:00Z"))
        let done = Self.date("2026-10-23T10:20:00Z")
        #expect(CIQueuePolicy.holderEvent(p, now: done.addingTimeInterval(60)) == .ciFailed(sha: "h11", failed: ["Lint"]))
        #expect(CIQueuePolicy.holderEvent(p, now: done.addingTimeInterval(2700))
            == .noFix(sha: "h11", failedFor: 2700))
        // "Keep waiting" restarts the wait.
        #expect(CIQueuePolicy.holderEvent(
            p, now: done.addingTimeInterval(3000), keepWaitingSince: done.addingTimeInterval(2800))
            == .ciFailed(sha: "h11", failed: ["Lint"]))
    }

    @Test func greenHolderStuck() throws {
        let suite = Suite_(created: "2026-10-23T10:00:02Z", runs: Self.green, conclusion: "SUCCESS", updated: "2026-10-23T10:20:00Z")
        let done = Self.date("2026-10-23T10:20:00Z")
        let behind = try Self.holderWith(suite, mss: "BEHIND")
        #expect(CIQueuePolicy.holderEvent(behind, now: done.addingTimeInterval(60)) == nil)
        #expect(CIQueuePolicy.holderEvent(behind, now: done.addingTimeInterval(900)) == .greenBehind(sha: "h11"))
        let blocked = try Self.holderWith(suite, mss: "BLOCKED", autoMerge: true)
        #expect(CIQueuePolicy.holderEvent(blocked, now: done.addingTimeInterval(900))
            == .stuckAfterGreen(sha: "h11", mergeState: "BLOCKED", autoMergeArmed: true, greenFor: 900))
    }

    @Test func skippedSuiteRelabelsAfterGrace() throws {
        let p = try Self.holderWith(Suite_(created: "2026-10-23T10:00:01Z", runs: Self.failClosed, conclusion: "CANCELLED"))
        let done = Self.date("2026-10-23T10:00:01Z")
        #expect(CIQueuePolicy.holderEvent(p, now: done.addingTimeInterval(30)) == nil)
        #expect(CIQueuePolicy.holderEvent(p, now: done.addingTimeInterval(120)) == .suiteNotRun(sha: "h11"))
    }

    @Test func headRunStarted() {
        var p = CIQueuePR(number: 1, headRuns: 1, headWorkflows: ["CodeQL"])
        #expect(!CIQueuePolicy.headRunStarted(p, gated: ["Test"]))
        #expect(CIQueuePolicy.headRunStarted(p, gated: []))
        p.headWorkflows = ["CodeQL", "Test"]
        #expect(CIQueuePolicy.headRunStarted(p, gated: ["Test"]))
    }
}
