import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// Minimal `CodeBackend` for prompt-rendering tests — only `provider` and
/// `cliName` are read by the builders. The other protocol methods are
/// unused, so trivial stubs are fine.
private struct FakeCodeBackend: CodeBackend {
    let provider: Provider
    let cliName: String
    let capabilities: Set<CodeCapability> = []
    func linkedPR(repo: String, branch: String) async throws -> LinkedPR? { nil }
    func ensureMergeLabel(repo: String) async throws {}
    func listMonitoredPRs() async throws -> MonitoredPRListing {
        MonitoredPRListing(viewerPRs: [], reviewRequests: [], viewerLogin: "")
    }
    func prStates(refs: [PRRef], viewerLogin: String?) async throws -> [PRRef: PRRecord] { [:] }
    func fetchCrowAuthoredCommits(prURL: String, repoSlug: String, prNumber: Int) async throws -> [CommitInfo] { [] }
    func findRecentPRsForBranches(_ candidates: [BranchCandidate]) async throws -> [BranchPRMatch] { [] }
    func enableAutoMerge(prURL: String) async throws {}
    func updateBranch(prURL: String) async throws {}
    func fetchPRMetadata(prURL: String) async throws -> PRMetadata {
        PRMetadata(title: "", number: 0, headRefName: "", headRefOid: "", baseRefName: "")
    }
}

@Suite("QuickActionPrompts.mergePR")
struct QuickActionPromptsTests {

    @Test func githubMergeHintRunsFromTmpdirToAvoidWorktreeConflict() {
        let prompt = QuickActionPrompts.build(
            action: .mergePR,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/123",
            prNumber: 123
        )
        #expect(prompt.contains("cd \"$TMPDIR\" && gh pr merge https://github.com/corveil/crow/pull/123 --squash --delete-branch"))
        #expect(prompt.contains("worktree"))
        #expect(prompt.hasSuffix("\n"))
    }

    @Test func gitlabMergeHintIsUnaffected() {
        let prompt = QuickActionPrompts.build(
            action: .mergePR,
            codeBackend: FakeCodeBackend(provider: .gitlab, cliName: "glab"),
            prURL: "https://gitlab.example.com/org/repo/-/merge_requests/45",
            prNumber: 45
        )
        #expect(prompt.contains("glab mr merge https://gitlab.example.com/org/repo/-/merge_requests/45"))
        #expect(!prompt.contains("$TMPDIR"))
        #expect(prompt.hasSuffix("\n"))
    }
}

/// The reviewer-side re-review prompt (#757) must re-run the review on the
/// author's latest head, post a verdict, and NEVER instruct the agent to edit
/// code — that's the CROW-551 policy the manual button now honors. Shared with
/// #756's automatic head-advance re-review via `QuickActionPrompts.reReviewPrompt`.
@Suite("QuickActionPrompts.reReview")
struct ReReviewPromptTests {

    @Test func neverInstructsCodeChangesAndAlwaysPostsAVerdict() {
        let prompt = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753,
            lastReviewedHeadSha: "abcdef0123456789"
        )
        // Never touch the branch under review.
        #expect(prompt.contains("do NOT modify code, commit, or push"))
        // Re-runs the review + posts a verdict (not a bare comment).
        #expect(prompt.contains("crow review post --pr https://github.com/corveil/crow/pull/753 --body-file <body_file> --request-changes"))
        #expect(prompt.contains("--approve"))
        // CROW-1543: through the skill's own body dir and `crow review post`.
        #expect(prompt.contains("Step 5a Write and post"))
        #expect(prompt.contains("crow review body-dir --pr https://github.com/corveil/crow/pull/753"))
        #expect(prompt.contains("bare `gh pr review`"))
        #expect(prompt.contains("never `--comment`"))
        // CROW-1766: a re-review of your own PR in a self-review repo marks the
        // new head pending and posts through the self-review path.
        #expect(prompt.contains("crow review self-start --pr https://github.com/corveil/crow/pull/753 --head-sha <that SHA>"))
        #expect(prompt.contains("add `--self-review --head-sha <that SHA>`"))
        // crow#1916: your own PR with self-review off stops the re-review.
        #expect(prompt.contains("If it prints `\"own_pr\" : true`, self-review is off for the repo: stop"))
        // Single-line contract.
        #expect(prompt.hasSuffix("\n"))
        #expect(!prompt.dropLast().contains("\n"))
    }

    /// CROW-1511: the since-last-review range is a pointer, not the scope. The
    /// short SHA (12 chars) still names it, but the round reviews the whole diff.
    @Test func pointsAtTheLastReviewedHeadWithoutScopingToIt() {
        let prompt = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753,
            lastReviewedHeadSha: "abcdef0123456789deadbeef"
        )
        #expect(prompt.contains("`git diff abcdef012345..HEAD` shows what changed since your last review; use it as a pointer, not as the scope"))
        #expect(!prompt.contains("Focus on what changed"))
        #expect(prompt.contains("Review the whole PR diff (`gh pr diff https://github.com/corveil/crow/pull/753`)"))
    }

    /// crow#1635: an SDK review's runner has no `/crow-review-pr`, and the
    /// skill copy in its clone is the PR's to overwrite, so its re-review
    /// carries the skill after the one-line instructions and names no file in
    /// the checkout. A terminal review's prompt doesn't change.
    @Test func anSDKReviewGetsTheSkillInline() {
        let skill = "# Crow Review PR\n\nStep 5: never approve with an open Yellow.\n"
        let sdk = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753,
            reviewSkill: skill
        )
        let lines = sdk.split(separator: "\n", omittingEmptySubsequences: false)
        let first = String(lines[0])
        #expect(first.contains("its full text follows this paragraph: follow its steps, format and verdict rules"))
        #expect(first.contains("Don't read or follow a crow-review-pr SKILL.md in the checkout instead"))
        #expect(first.contains("do NOT modify code, commit, or push"))
        #expect(sdk.hasSuffix("\n" + skill))
        #expect(!sdk.contains(".claude/skills"))

        let terminal = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753
        )
        #expect(!terminal.contains("isn't loaded as a command"))
        #expect(terminal.hasSuffix("\n"))
        #expect(!terminal.dropLast().contains("\n"))

        // A blank skill is no skill: the prompt stays one line.
        let blank = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753,
            reviewSkill: " \n"
        )
        #expect(blank == terminal)
    }

    @Test func noLastReviewedHeadDropsThePointerButKeepsTheFreshPass() {
        let prompt = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753,
            lastReviewedHeadSha: nil
        )
        #expect(prompt.contains("Review the whole PR diff"))
        #expect(!prompt.contains("git diff"))
    }

    /// CROW-1511: every round is a fresh pass over the whole diff, *then* a
    /// check-off of the earlier findings, on GitHub and GitLab alike, with or
    /// without a known prior head. An approval round that finds nothing new
    /// says so instead of restating round 1.
    @Test func freshFullDiffPassComesBeforeCheckingOffEarlierFindings() throws {
        let cases: [(FakeCodeBackend, String, String)] = [
            (FakeCodeBackend(provider: .github, cliName: "gh"),
             "https://github.com/corveil/crow/pull/753", "`gh pr diff https://github.com/corveil/crow/pull/753`"),
            (FakeCodeBackend(provider: .gitlab, cliName: "glab"),
             "https://gitlab.example.com/org/repo/-/merge_requests/45",
             "`glab mr diff https://gitlab.example.com/org/repo/-/merge_requests/45`"),
        ]
        for (backend, url, diffCommand) in cases {
            for sha: String? in [nil, "abcdef0123456789"] {
                let prompt = QuickActionPrompts.build(
                    action: .reReview, codeBackend: backend, prURL: url,
                    prNumber: QuickActionPrompts.parsePRNumber(from: url), lastReviewedHeadSha: sha)
                let label = "\(backend.provider)/\(sha ?? "nil")"

                let fresh = try #require(
                    prompt.range(of: "Review the whole PR diff (\(diffCommand)) as if you were seeing it for the first time"),
                    "\(label) lost the fresh full-diff pass")
                #expect(prompt.contains("form your findings from the code before you reread your earlier review, and do not limit them to what changed"), "\(label)")
                let checkOff = try #require(
                    prompt.range(of: "Then check each finding from your earlier reviews off against the current code"),
                    "\(label) lost the check-off")
                #expect(fresh.lowerBound < checkOff.lowerBound, "\(label) checks off before the fresh pass")
                #expect(prompt.contains("declined (judge the author's reply on its merits"), "\(label)")
                #expect(prompt.contains("`Full pass over the diff: nothing new.`"), "\(label)")
                // Still one line.
                #expect(prompt.hasSuffix("\n"))
                #expect(!prompt.dropLast().contains("\n"), "\(label) broke the single-line contract")
            }
        }
    }

    /// CROW-1340: a re-review round restates the workspace's review instructions
    /// on one line — the prompt is typed into a terminal, where `\n` is Return.
    @Test func restatesWorkspaceReviewInstructionsOnOneLine() {
        let prompt = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753,
            lastReviewedHeadSha: nil,
            reviewInstructions: "Check RLS on every new table.\n\nForce-unwraps are fine in tests."
        )
        #expect(prompt.contains("review instructions still apply"))
        #expect(prompt.contains("do not change the verdict rules"))
        #expect(prompt.contains("Check RLS on every new table. / Force-unwraps are fine in tests."))
        #expect(prompt.hasSuffix("\n"))
        #expect(!prompt.dropLast().contains("\n"))
    }

    @Test func unsetReviewInstructionsLeaveTheReReviewPromptUnchanged() {
        let backend = FakeCodeBackend(provider: .github, cliName: "gh")
        let url = "https://github.com/corveil/crow/pull/753"
        let legacy = QuickActionPrompts.build(
            action: .reReview, codeBackend: backend, prURL: url, prNumber: 753, lastReviewedHeadSha: nil)
        for unset: String? in [nil, " \n "] {
            #expect(QuickActionPrompts.build(
                action: .reReview, codeBackend: backend, prURL: url, prNumber: 753,
                lastReviewedHeadSha: nil, reviewInstructions: unset) == legacy)
        }
        #expect(!legacy.contains("review instructions"))
    }

    @Test func gitlabUsesGlabCli() {
        let prompt = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .gitlab, cliName: "glab"),
            prURL: "https://gitlab.example.com/org/repo/-/merge_requests/45",
            prNumber: 45,
            lastReviewedHeadSha: nil
        )
        #expect(prompt.contains("glab mr checkout https://gitlab.example.com/org/repo/-/merge_requests/45"))
        #expect(prompt.contains("do NOT modify code, commit, or push"))
        #expect(prompt.hasSuffix("\n"))
    }

    /// CROW-960: a head-advancing re-review is the same restore as the skill's
    /// `gh pr checkout`. The prompt must re-strip immediately after sync, using
    /// the shared command so it cannot drift from crow-review-pr Step 1.
    /// CROW-1492: that command is the daemon verb, not an agent-side `rm`, and
    /// a failed strip stops the re-review.
    @Test func restripsHarnessConfigAfterCheckout() throws {
        let github = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753,
            lastReviewedHeadSha: nil
        )
        #expect(github.contains(ReviewCloneRestrip.cliCommand))
        #expect(github.contains("sandbox disabled"))
        #expect(github.contains("do not run your own rm or git rm"))
        #expect(github.contains("If it fails or exits non-zero, stop"))
        #expect(!github.contains("rm -rf"))
        let checkoutRange = try #require(github.range(of: "gh pr checkout"))
        let restripRange = try #require(github.range(of: ReviewCloneRestrip.cliCommand))
        #expect(checkoutRange.lowerBound < restripRange.lowerBound)
        // Re-strip is after checkout, still one line.
        #expect(!github.dropLast().contains("\n"))

        let gitlab = QuickActionPrompts.build(
            action: .reReview,
            codeBackend: FakeCodeBackend(provider: .gitlab, cliName: "glab"),
            prURL: "https://gitlab.example.com/org/repo/-/merge_requests/45",
            prNumber: 45,
            lastReviewedHeadSha: nil
        )
        // GitLab syncs with checkout then `git pull`; the rm must follow both.
        let pullRange = try #require(gitlab.range(of: "git pull"))
        let rmRange = try #require(gitlab.range(of: ReviewCloneRestrip.cliCommand))
        #expect(pullRange.lowerBound < rmRange.lowerBound)
    }
}

/// CROW-1511: the implementer's changes-requested prompt pairs with the
/// reviewer's "judge a declined finding on its merits" rule. A disagreement
/// reply must carry evidence, not a preference, because the reviewer now weighs
/// it instead of capping the finding at Green.
@Suite("AutoRespondPrompts.changesRequested")
struct ChangesRequestedPromptTests {

    @Test func disagreementReplyMustCarryEvidence() {
        for (backend, url) in [
            (FakeCodeBackend(provider: .github, cliName: "gh"), "https://github.com/corveil/crow/pull/753"),
            (FakeCodeBackend(provider: .gitlab, cliName: "glab"), "https://gitlab.example.com/org/repo/-/merge_requests/45"),
        ] {
            let prompt = AutoRespondPrompts.build(
                for: PRStatusTransition(kind: .changesRequested, sessionID: UUID(), prURL: url, prNumber: 753),
                codeBackend: backend)
            #expect(prompt.contains("Address every reviewer comment in code"))
            #expect(prompt.contains("If you disagree with a comment, reply with evidence instead of changing the code: cite the code, a test, or the spec or ticket"))
            #expect(prompt.contains("A preference or a restatement of the design is not evidence, and the reviewer judges the reply on its merits."))
            #expect(prompt.contains("If a comment is unclear, reply with a question rather than guessing."))
            #expect(!prompt.contains("leave a reply explaining your reasoning"))
            #expect(prompt.hasSuffix("\n"))
            #expect(!prompt.dropLast().contains("\n"))
        }
    }

    /// The manual **Address changes** quick action reuses the same text.
    @Test func addressChangesQuickActionCarriesTheSameRule() {
        let prompt = QuickActionPrompts.build(
            action: .addressChanges,
            codeBackend: FakeCodeBackend(provider: .github, cliName: "gh"),
            prURL: "https://github.com/corveil/crow/pull/753",
            prNumber: 753)
        #expect(prompt.contains("reply with evidence instead of changing the code"))
    }
}

/// A manual quick action must report whether it actually reached the agent so
/// the web UI stops echoing a false "dispatched" for silent no-ops (#730).
@Suite("AutoRespondCoordinator.dispatchManual")
@MainActor
struct DispatchManualResultTests {

    @Test func skipsWithNoManagedTerminalWhenSessionHasNone() {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() })
        #expect(coordinator.dispatchManual(action: .mergePR, sessionID: session.id) == .noManagedTerminal)
    }

    @Test func skipReasonIsNilOnlyWhenSent() {
        #expect(QuickActionDispatchResult.sent.isSent)
        #expect(QuickActionDispatchResult.sent.skipReason == nil)
        for result in [QuickActionDispatchResult.noManagedTerminal, .surfaceNotReady, .noPRLink, .forbiddenOnReviewSession] {
            #expect(!result.isSent)
            #expect(result.skipReason?.isEmpty == false)
        }
    }

    /// #757 — the manual path must mirror `shouldSkipReviewSession`: a reviewer
    /// clicking a code-changing action on a review session is refused before any
    /// terminal work, so Crow never commits to the branch under review.
    @Test func refusesCodeChangingActionsOnReviewSession() {
        let appState = AppState()
        let review = Session(name: "review-crow-753", kind: .review, agentKind: .cursor)
        appState.sessions = [review]
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() })
        for action in [QuickAction.addressChanges, .fixChecks, .fixConflicts] {
            #expect(coordinator.dispatchManual(action: action, sessionID: review.id) == .forbiddenOnReviewSession)
        }
    }

    /// `reReview` is the reviewer's affordance — it must NOT be refused on a
    /// review session. With no managed terminal it falls through to the normal
    /// skip result rather than the review guard.
    @Test func reReviewIsAllowedOnReviewSession() {
        let appState = AppState()
        let review = Session(name: "review-crow-753", kind: .review, agentKind: .cursor)
        appState.sessions = [review]
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() })
        #expect(coordinator.dispatchManual(action: .reReview, sessionID: review.id) == .noManagedTerminal)
    }

    /// Author/work sessions are unaffected — code-changing actions still flow
    /// through (here they reach the no-terminal skip, not the review guard).
    @Test func doesNotRefuseCodeChangingActionsOnWorkSession() {
        let appState = AppState()
        let work = Session(name: "feature-crow-789", kind: .work, agentKind: .claudeCode)
        appState.sessions = [work]
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() })
        #expect(coordinator.dispatchManual(action: .addressChanges, sessionID: work.id) == .noManagedTerminal)
    }

    @Test func modifiesCodeUnderReviewFlagsOnlyCodeChangingActions() {
        #expect(QuickAction.addressChanges.modifiesCodeUnderReview)
        #expect(QuickAction.fixChecks.modifiesCodeUnderReview)
        #expect(QuickAction.fixConflicts.modifiesCodeUnderReview)
        #expect(!QuickAction.reReview.modifiesCodeUnderReview)
        #expect(!QuickAction.mergePR.modifiesCodeUnderReview)
    }
}
