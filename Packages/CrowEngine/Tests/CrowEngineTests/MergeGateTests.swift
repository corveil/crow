import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// crow#1817: one merge gate. The watcher's direct-merge bar, the Merge PR
/// action and the CI queue all ask its review half, each with its own rules,
/// and `crow merge-gate` prints the whole answer.
@Suite("The merge gate (crow#1817)")
struct MergeGateTests {

    /// A PR every gate passes on the state half: open, labeled, MERGEABLE,
    /// CLEAN, checks SUCCESS, reviews read, nobody objecting.
    static func green(
        state: String = "OPEN", isDraft: Bool = false, mergeable: String = "MERGEABLE",
        mergeStateStatus: String = "CLEAN", checksState: String = "SUCCESS", reviewDecision: String = "",
        latestReviewStates: [String] = [], reviewsFetched: Bool = true,
        changesRequestedReviewerLogins: [String] = [], pendingReviewerLogins: [String] = [],
        hasPendingReviewRequest: Bool = false, selfReviewState: SelfReviewState = .missing,
        labels: [String] = ["crow:merge"], headRefOid: String = "abc1234", approvedCommitOids: [String] = []
    ) -> MergeGateFacts {
        MergeGateFacts(
            number: 7, state: state, isDraft: isDraft, mergeable: mergeable,
            mergeStateStatus: mergeStateStatus, checksState: checksState, reviewDecision: reviewDecision,
            latestReviewStates: latestReviewStates, headRefOid: headRefOid, approvedCommitOids: approvedCommitOids,
            reviewsFetched: reviewsFetched,
            changesRequestedReviewerLogins: changesRequestedReviewerLogins,
            pendingReviewerLogins: pendingReviewerLogins, hasPendingReviewRequest: hasPendingReviewRequest,
            selfReviewState: selfReviewState, labels: labels)
    }

    static let mwr = MergeGateRules(approval: .decision, mergeWithoutReview: true)
    static let mwrSelfReview = MergeGateRules(approval: .decision, mergeWithoutReview: true, selfReview: true)

    struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        let facts: MergeGateFacts
        let rules: MergeGateRules
        let reasons: [MergeGateReason]
        var testDescription: String { name }
    }

    /// The ticket's table, plus the edges around each row.
    static let cases: [Case] = [
        Case(name: "approved", facts: green(reviewDecision: "APPROVED"), rules: .approvedOnly, reasons: []),
        Case(name: "approved, in a merge-without-review repo", facts: green(reviewDecision: "APPROVED"),
             rules: mwr, reasons: []),
        Case(name: "green with merge-without-review", facts: green(), rules: mwr, reasons: []),
        Case(name: "green, no review, repo not listed", facts: green(), rules: .approvedOnly,
             reasons: [.notApproved]),
        Case(name: "a self-review repo with no crow/review", facts: green(selfReviewState: .missing),
             rules: mwrSelfReview, reasons: [.selfReviewMissing]),
        Case(name: "a self-review repo, crow/review running", facts: green(selfReviewState: .pending),
             rules: mwrSelfReview, reasons: [.selfReviewPending]),
        Case(name: "a self-review repo, crow/review failing", facts: green(selfReviewState: .failing),
             rules: mwrSelfReview, reasons: [.selfReviewFailing]),
        Case(name: "a self-review repo, crow/review passed", facts: green(selfReviewState: .passing),
             rules: mwrSelfReview, reasons: []),
        Case(name: "changes requested", facts: green(reviewDecision: "CHANGES_REQUESTED"), rules: .approvedOnly,
             reasons: [.changesRequested]),
        Case(name: "changes requested, even merging without review",
             facts: green(reviewDecision: "CHANGES_REQUESTED"), rules: mwr, reasons: [.changesRequested]),
        Case(name: "review required, even merging without review",
             facts: green(reviewDecision: "REVIEW_REQUIRED"), rules: mwr, reasons: [.notApproved]),
        Case(name: "a latest review requesting changes stands",
             facts: green(latestReviewStates: ["CHANGES_REQUESTED"]), rules: mwr, reasons: [.changeRequestStands]),
        Case(name: "reviews not read", facts: green(reviewsFetched: false), rules: mwr,
             reasons: [.reviewsNotFetched]),
        Case(name: "a pending request may hide a change request",
             facts: green(changesRequestedReviewerLogins: ["alice"], pendingReviewerLogins: ["alice"],
                          hasPendingReviewRequest: true),
             rules: mwr, reasons: [.reviewRequestPending]),
        Case(name: "draft", facts: green(isDraft: true, mergeStateStatus: "DRAFT", reviewDecision: "APPROVED"),
             rules: .approvedOnly, reasons: [.draft]),
        Case(name: "conflicting",
             facts: green(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", reviewDecision: "APPROVED"),
             rules: .approvedOnly, reasons: [.conflicting]),
        Case(name: "mergeability not worked out",
             facts: green(mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN", reviewDecision: "APPROVED"),
             rules: .approvedOnly, reasons: [.mergeabilityUnknown, .notClean]),
        Case(name: "behind", facts: green(mergeStateStatus: "BEHIND", reviewDecision: "APPROVED"),
             rules: .approvedOnly, reasons: [.behind]),
        Case(name: "checks pending", facts: green(checksState: "PENDING", reviewDecision: "APPROVED"),
             rules: .approvedOnly, reasons: [.checksNotPassing]),
        Case(name: "no crow:merge label", facts: green(reviewDecision: "APPROVED", labels: []),
             rules: .approvedOnly, reasons: [.noMergeLabel]),
        Case(name: "the label in another case still counts",
             facts: green(reviewDecision: "APPROVED", labels: ["CROW:MERGE"]), rules: .approvedOnly, reasons: []),
        Case(name: "merged: nothing else to explain",
             facts: green(state: "MERGED", isDraft: true, checksState: "FAILURE", labels: []),
             rules: .approvedOnly, reasons: [.notOpen]),
        Case(name: "no check ever ran is said once",
             facts: green(checksState: ""), rules: mwr, reasons: [.checksNotPassing]),
    ]

    @Test(arguments: cases)
    func theGate(_ c: Case) {
        let verdict = MergeGate.evaluate(c.facts, rules: c.rules)
        #expect(verdict.reasons == c.reasons)
        #expect(verdict.pass == c.reasons.isEmpty)
    }

    @Test func holdAndAskMeComeFirstAndNeverPass() {
        for (setting, reason) in [(SessionAutonomy.hold, MergeGateReason.onHold), (.ask, .askMe)] {
            let verdict = MergeGate.evaluate(
                Self.green(reviewDecision: "APPROVED"), rules: .approvedOnly, setting: setting)
            #expect(verdict.reasons == [reason])
        }
        for setting: SessionAutonomy? in [.ship, nil] {
            #expect(MergeGate.evaluate(
                Self.green(reviewDecision: "APPROVED"), rules: .approvedOnly, setting: setting).pass)
        }
    }

    @Test func theLabelCanBeLeftOut() {
        let facts = Self.green(reviewDecision: "APPROVED", labels: [])
        #expect(MergeGate.evaluate(facts, rules: .approvedOnly, requireMergeLabel: false).pass)
    }

    @Test func theBoardCountsAnApprovingReviewWhenNoneIsRequired() {
        // Merge PR's rule: the card that offered it and the gate agree.
        let facts = Self.green(reviewDecision: "", latestReviewStates: ["APPROVED"])
        #expect(MergeGate.reviewPasses(facts, rules: MergeGateRules(approval: .board)))
        #expect(!MergeGate.reviewPasses(facts, rules: .approvedOnly))
    }

    // MARK: - The unattended rule (crow#1817 review round 4)

    static let unattended = MergeGateRules(approval: .unattended)

    @Test func theUnattendedRuleCountsAnApprovalOfTheHead() {
        let onHead = Self.green(latestReviewStates: ["APPROVED"], approvedCommitOids: ["ABC1234"])
        #expect(MergeGate.reviewReasons(onHead, rules: Self.unattended) == [])
        // GitHub's decision alone isn't enough either: the approval must be of the head.
        let decided = Self.green(reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"])
        #expect(MergeGate.reviewReasons(decided, rules: Self.unattended) == [.approvalStale])
        #expect(MergeGate.reviewReasons(Self.green(), rules: Self.unattended) == [.notApproved])
    }

    @Test func anApprovalOfAnEarlierCommitIsStale() {
        let stale = Self.green(
            latestReviewStates: ["APPROVED"], headRefOid: "def5678", approvedCommitOids: ["abc1234"])
        #expect(MergeGate.reviewReasons(stale, rules: Self.unattended) == [.approvalStale])
        #expect(MergeGate.reviewPasses(stale, rules: MergeGateRules(approval: .board)), "Merge PR's rule is unchanged")
        #expect(MergeGateReason.approvalStale.sentence(stale).contains("def5678"))
        let noHead = Self.green(latestReviewStates: ["APPROVED"], headRefOid: "", approvedCommitOids: [""])
        #expect(MergeGate.reviewReasons(noHead, rules: Self.unattended) == [.approvalStale])
        // In a repo that merges without review, it is judged as unreviewed.
        let mwrUnattended = MergeGateRules(approval: .unattended, mergeWithoutReview: true)
        #expect(MergeGate.reviewReasons(stale, rules: mwrUnattended) == [])
        let staleWithAPendingRequest = Self.green(
            latestReviewStates: ["APPROVED"], hasPendingReviewRequest: true, headRefOid: "def5678",
            approvedCommitOids: ["abc1234"])
        #expect(MergeGate.reviewReasons(staleWithAPendingRequest, rules: mwrUnattended) == [.reviewRequestPending])
    }

    @Test func aPendingReRequestHoldsTheUnattendedRuleOnly() {
        // One reviewer asked for changes and was re-requested (GitHub drops
        // that review from `latestReviews`); another approved the head.
        let reRequested = Self.green(
            latestReviewStates: ["APPROVED"], pendingReviewerLogins: ["alice"], hasPendingReviewRequest: true,
            approvedCommitOids: ["abc1234"])
        #expect(MergeGate.reviewReasons(reRequested, rules: Self.unattended) == [.reviewRequestPending])
        #expect(MergeGate.reviewPasses(reRequested, rules: MergeGateRules(approval: .board)))
        let both = Self.green(
            latestReviewStates: ["APPROVED"], changesRequestedReviewerLogins: ["alice"],
            pendingReviewerLogins: ["alice"], hasPendingReviewRequest: true, headRefOid: "def5678",
            approvedCommitOids: ["abc1234"])
        #expect(MergeGate.reviewReasons(both, rules: Self.unattended) == [.approvalStale, .reviewRequestPending])
    }

    @Test func theUnattendedRuleNeedsTheReviews() {
        let unread = Self.green(
            reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"], reviewsFetched: false,
            approvedCommitOids: ["abc1234"])
        #expect(MergeGate.reviewReasons(unread, rules: Self.unattended) == [.reviewsNotFetched])
        #expect(MergeGate.reviewPasses(unread, rules: .approvedOnly), "the queue's own rule is unchanged")
    }

    @Test func everyReasonHasACodeAndASentence() {
        let facts = Self.green()
        for reason in MergeGateReason.allCases {
            #expect(!reason.rawValue.isEmpty)
            #expect(!reason.sentence(facts).isEmpty)
        }
        #expect(Set(MergeGateReason.allCases.map(\.rawValue)).count == MergeGateReason.allCases.count)
    }

    @Test func reposListsBecomeRules() {
        let config = AppConfig(workspaces: [WorkspaceInfo(
            name: "w", mergeWithoutReviewRepos: ["acme/tools"], selfReviewRepos: ["acme/tools"])])
        #expect(MergeGateRules.forRepo("acme/tools", config: config)
            == MergeGateRules(approval: .decision, mergeWithoutReview: true, selfReview: true))
        #expect(MergeGateRules.forRepo("acme/other", config: config) == .approvedOnly)
        #expect(MergeGateRules.forRepo("acme/tools", config: nil) == .approvedOnly)
    }

    // MARK: - The watcher's bar is the gate

    static func prRecord(
        mergeable: String, mergeStateStatus: String, reviewDecision: String, isDraft: Bool,
        checksState: String, latestReviewStates: [String], reviewsFetched: Bool, selfReviewState: SelfReviewState
    ) -> PRRecord {
        PRRecord(
            number: 7, url: "https://github.com/acme/tools/pull/7", state: "OPEN", mergeable: mergeable,
            mergeStateStatus: mergeStateStatus, reviewDecision: reviewDecision, isDraft: isDraft,
            headRefName: "feature/x", headRefOid: "abc1234", baseRefName: "main", repoNameWithOwner: "acme/tools",
            labels: [LabelInfo(name: "crow:merge", color: "0E8A16")], checksState: checksState,
            latestReviewStates: latestReviewStates,
            approvedCommitOids: reviewDecision == "APPROVED" ? ["abc1234"] : [], reviewsFetched: reviewsFetched,
            selfReviewState: selfReviewState)
    }

    /// Whatever the gate passes is also a candidate the watcher looks at, on
    /// every combination it sees: no skip reason holds a PR the gate wouldn't.
    @Test func theWatcherMergesWhateverTheGatePasses() {
        let session = Session(id: UUID(), name: "s")
        var checked = 0
        for decision in ["APPROVED", "", "CHANGES_REQUESTED", "REVIEW_REQUIRED"] {
            for checks in ["SUCCESS", "PENDING", ""] {
                for mergeState in ["CLEAN", "BEHIND", "BLOCKED"] {
                    for mergeable in ["MERGEABLE", "CONFLICTING", "UNKNOWN"] {
                        for draft in [false, true] {
                            for latest in [[], ["CHANGES_REQUESTED"]] as [[String]] {
                                for fetched in [true, false] {
                                    for selfReview in [SelfReviewState.missing, .passing] {
                                        for mwr in [false, true] {
                                            for sr in [false, true] {
                                                let pr = Self.prRecord(
                                                    mergeable: mergeable, mergeStateStatus: mergeState,
                                                    reviewDecision: decision, isDraft: draft,
                                                    checksState: checks, latestReviewStates: latest,
                                                    reviewsFetched: fetched, selfReviewState: selfReview)
                                                let watcher = shipMerges(
                                                    pr: pr, session: session, mergeWithoutReview: mwr, selfReview: sr)
                                                let gate = MergeGate.evaluate(
                                                    MergeGateFacts(pr),
                                                    rules: MergeGateRules(
                                                        approval: .unattended, mergeWithoutReview: mwr, selfReview: sr))
                                                #expect(watcher == gate.pass, "\(decision) \(checks) \(mergeState) \(mergeable) draft=\(draft) \(latest) fetched=\(fetched) \(selfReview) mwr=\(mwr) sr=\(sr)")
                                                checked += 1
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(checked > 1000)
    }

    // MARK: - Merge PR

    static func snapshot(
        reviewDecision: String = "", latestReviewStates: [String] = [], reviewsFetched: Bool = true,
        checksState: String = "SUCCESS", selfReviewState: SelfReviewState = .missing
    ) -> PRMergeSnapshot {
        PRMergeSnapshot(
            number: 7, url: "https://github.com/acme/tools/pull/7", state: "OPEN", isDraft: false,
            mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewDecision: reviewDecision,
            latestReviewStates: latestReviewStates, checksState: checksState, headRefOid: "abc1234",
            allowedMergeMethods: [.squash], reviewsFetched: reviewsFetched, selfReviewState: selfReviewState)
    }

    @Test func mergePRKeepsItsRuleByDefault() {
        // Flag off: no approving review refuses, as before.
        let decision = ManualMergePolicy.decide(Self.snapshot(), expectedHeadSha: nil, canUpdateBranch: true)
        #expect(decision == .refuse(.notApproved, "PR #7 isn't approved (no approving review)"))
        let approved = ManualMergePolicy.decide(
            Self.snapshot(reviewDecision: "APPROVED"), expectedHeadSha: nil, canUpdateBranch: true)
        #expect(approved == .merge(.squash))
    }

    @Test func mergePRFollowsTheWatchersRuleWithTheRepoLists() {
        // Flag on: a merge-without-review repo's green, unreviewed PR merges.
        let rules = MergeGateRules(approval: .board, mergeWithoutReview: true)
        #expect(ManualMergePolicy.decide(Self.snapshot(), expectedHeadSha: nil, canUpdateBranch: true, rules: rules)
            == .merge(.squash))
        // ...and a self-review repo holds it on crow/review, saying so.
        let held = ManualMergePolicy.decide(
            Self.snapshot(), expectedHeadSha: nil, canUpdateBranch: true,
            rules: MergeGateRules(approval: .board, mergeWithoutReview: true, selfReview: true))
        guard case .refuse(let gate, let message) = held else {
            Issue.record("expected a refusal, got \(held)")
            return
        }
        #expect(gate == .notApproved)
        #expect(message.contains("crow/review"))
        // A change request still refuses in the old words.
        let changes = ManualMergePolicy.decide(
            Self.snapshot(reviewDecision: "CHANGES_REQUESTED"), expectedHeadSha: nil, canUpdateBranch: true,
            rules: rules)
        #expect(changes == .refuse(.notApproved, "PR #7 isn't approved (changes requested)"))
    }

    // MARK: - The CI queue

    @Test func theQueueKeepsItsWordsByDefault() {
        #expect(CIQueuePR(number: 1, review: "APPROVED").reviewReasons.isEmpty)
        #expect(CIQueuePR(number: 1, review: "CHANGES_REQUESTED").reviewReasons == ["changes requested"])
        #expect(CIQueuePR(number: 1, review: "REVIEW_REQUIRED").reviewReasons == ["not approved yet"])
        #expect(CIQueuePR(number: 1, review: nil).reviewReasons == ["review decision is none"])
        #expect(CIQueuePR(number: 1, review: "").reviewReasons == ["review decision is "])
    }

    @Test func theQueueFollowsTheWatchersRuleWithTheRepoLists() {
        // No review decision, a check reported, reviews read: ready under the
        // repo's merge-without-review rule, not before.
        var pr = CIQueuePR(number: 1, review: "", checksState: "PENDING", reviewsFetched: true)
        #expect(!pr.reviewReasons.isEmpty)
        pr.gate = Self.mwr
        #expect(pr.reviewReasons.isEmpty)
        pr.gate = Self.mwrSelfReview
        #expect(pr.reviewReasons == [MergeGateReason.selfReviewMissing.sentence(pr.gateFacts)])
        pr.gate = Self.mwr
        pr.reviewsFetched = false
        #expect(pr.reviewReasons == [MergeGateReason.reviewsNotFetched.sentence(pr.gateFacts)])
    }
}
