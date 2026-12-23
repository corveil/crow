import Foundation
import Testing
@testable import CrowCore

/// CROW-963: the per-workspace review verdict severity policy.
///
/// The load-bearing property is the first test in this file: an install that
/// never sets `reviewBlockingSeverities` must receive **byte-identical**
/// instructions to the ones Crow shipped before the setting existed. The golden
/// strings below are the pre-change `skills/crow-review-pr/SKILL.md` text
/// verbatim. If a future edit rewords the default policy, this suite fails — and
/// it should, because that reword changes the verdict behaviour of every install
/// that never opted in.
@Suite("Review verdict policy")
struct ReviewVerdictPolicyTests {

    // MARK: - Golden default text (pre-CROW-963 SKILL.md, verbatim)

    private static let goldenRule = """
    Verdict rule — **only a review whose findings are entirely Green (or empty) may approve**. Any Yellow or Red finding forces `--request-changes`.

    - **Approve** (`--approve`): no Red, no Yellow, only Green or no findings.
    - **Request Changes** (`--request-changes`): any Red **or** any Yellow finding.

    Yellow findings are "should fix" — the implementing agent will address them as soon as it sees the request-changes verdict, so rejecting on Yellow lands them in the same round trip instead of a follow-up. Comment-only reviews remain forbidden; if uncertain, request changes.
    """

    private static let goldenNotes = """
    - Use `--approve` only when findings are entirely Green or empty (no Red, no Yellow).
    - Use `--request-changes` when there is any Red or Yellow finding.
    """

    // MARK: - Default preservation

    @Test func defaultPolicyRendersTodaysExactVerdictRule() {
        #expect(ReviewVerdictPolicy.ruleBlock(blocking: ReviewSeverity.defaultBlocking) == Self.goldenRule)
    }

    @Test func defaultPolicyRendersTodaysExactImportantNotes() {
        #expect(ReviewVerdictPolicy.notesBullets(blocking: ReviewSeverity.defaultBlocking) == Self.goldenNotes)
    }

    // MARK: - Non-default policies

    @Test func redOnlyPolicyDiffersFromTheDefaultInEveryBlock() {
        let redOnly = [ReviewSeverity.red]
        #expect(ReviewVerdictPolicy.ruleBlock(blocking: redOnly) != Self.goldenRule)
        #expect(ReviewVerdictPolicy.notesBullets(blocking: redOnly) != Self.goldenNotes)
    }

    /// The whole point of the setting: Yellow stops gating the verdict, and Red
    /// still does. CROW-1511 dropped the summary table that used to carry this,
    /// so it is asserted on the rule block the agent actually applies.
    @Test func redOnlyPolicyReleasesYellowButNotRed() {
        let rule = ReviewVerdictPolicy.ruleBlock(blocking: [.red])
        #expect(rule.contains("**Request Changes** (`--request-changes`): any Red finding."))
        #expect(rule.contains("Yellow and Green findings do not gate the verdict."))
    }

    /// Q4 of the ticket: a finding that stops gating the verdict must still be
    /// reported. Losing it entirely would be worse than the over-strictness the
    /// setting relaxes, so the relaxed prose says so explicitly.
    @Test func nonDefaultPolicyStillInstructsTheAgentToReportEveryFinding() {
        let rule = ReviewVerdictPolicy.ruleBlock(blocking: [.red])
        #expect(rule.contains("Report every one of them in the review body"))
        #expect(rule.contains("never which findings you report"))
    }

    @Test func notesBulletsNameOnlyTheBlockingSeverities() {
        let notes = ReviewVerdictPolicy.notesBullets(blocking: [.red])
        #expect(notes.contains("- Use `--request-changes` when there is any Red finding."))
        #expect(notes.contains("no Red"))
        #expect(!notes.contains("no Yellow"))
    }

    /// Blocking everything is legal (if unusual): only an empty review approves.
    /// There is no advisory tier left, so the prose must not dangle one.
    @Test func blockingEverySeverityLeavesNoAdvisoryTier() {
        let rule = ReviewVerdictPolicy.ruleBlock(blocking: ReviewSeverity.allCases)
        #expect(rule.contains("no findings at all"))
        #expect(!rule.contains("advisory"))
        let notes = ReviewVerdictPolicy.notesBullets(blocking: ReviewSeverity.allCases)
        #expect(notes.contains("there are no findings at all"))
    }

    /// Order is an input artifact, not a policy difference — a workspace that
    /// stored `[yellow, red]` must render exactly like the default.
    @Test func policyRenderingIsIndependentOfInputOrder() {
        #expect(ReviewVerdictPolicy.ruleBlock(blocking: [.yellow, .red]) == Self.goldenRule)
        #expect(ReviewVerdictPolicy.ruleBlock(blocking: [.green, .red]) ==
                ReviewVerdictPolicy.ruleBlock(blocking: [.red, .green]))
        #expect(ReviewVerdictPolicy.notesBullets(blocking: [.green, .red]) ==
                ReviewVerdictPolicy.notesBullets(blocking: [.red, .green]))
    }

    // MARK: - Expansion

    @Test func expandLeavesNoPlaceholderBehindForAnyPolicy() {
        let body = [
            ReviewVerdictPolicy.rulePlaceholder,
            ReviewVerdictPolicy.gradingGuidancePlaceholder,
            ReviewVerdictPolicy.notesPlaceholder,
        ].joined(separator: "\n\n")
        for blocking in [[ReviewSeverity.red], ReviewSeverity.defaultBlocking, ReviewSeverity.allCases] {
            let expanded = ReviewVerdictPolicy.expand(body, blocking: blocking)
            #expect(!expanded.contains("{{CROW_REVIEW_"))
        }
    }

    /// `SessionService.prepareReviewClone` pre-expands the policy once, then the
    /// body flows through `CrowAttribution.expandSkillBody`, which expands again
    /// with the default set. That is only safe because the second pass finds no
    /// placeholders — otherwise the default would overwrite the workspace's
    /// policy on the way to disk.
    @Test func expandIsIdempotentSoThePreExpandedReviewBodySurvivesASecondPass() {
        let body = """
        \(ReviewVerdictPolicy.rulePlaceholder)

        \(ReviewVerdictPolicy.notesPlaceholder)
        """
        let once = ReviewVerdictPolicy.expand(body, blocking: [.red])
        let twice = ReviewVerdictPolicy.expand(once, blocking: ReviewSeverity.defaultBlocking)
        #expect(once == twice)
        #expect(twice.contains("any Red finding"))
        #expect(!twice.contains("any Red **or** any Yellow finding"))
    }

    @Test func expandLeavesABodyWithNoPlaceholdersUnchanged() {
        let stub = "# Crow Review PR Skill\n\nNo placeholders here."
        #expect(ReviewVerdictPolicy.expand(stub, blocking: [.red]) == stub)
    }

    // MARK: - Regions (CROW-1814)

    /// The skill carries each block between markers, with Crow's default in
    /// between. Expanding it renders exactly what a `{{…}}` placeholder on that
    /// line did, so a Crow install reads the same brief as before, and the
    /// workspace's policy still replaces the default.
    @Test func expandReplacesEachRegionAsItsPlaceholderDid() {
        func region(_ r: SkillRegion, _ text: String) -> String { "\(r.open)\n\(text)\n\(r.close)" }
        let regions = """
        Before.

        \(region(ReviewVerdictPolicy.ruleRegion, "default rule"))

        \(region(ReviewVerdictPolicy.gradingGuidanceRegion, "default grading"))

        - a note
        \(region(ReviewVerdictPolicy.notesRegion, "- default notes"))
        - after
        """
        let placeholders = """
        Before.

        \(ReviewVerdictPolicy.rulePlaceholder)

        \(ReviewVerdictPolicy.gradingGuidancePlaceholder)

        - a note
        \(ReviewVerdictPolicy.notesPlaceholder)
        - after
        """
        for blocking in [[ReviewSeverity.red], ReviewSeverity.defaultBlocking, ReviewSeverity.allCases] {
            let expanded = ReviewVerdictPolicy.expand(regions, blocking: blocking)
            #expect(expanded == ReviewVerdictPolicy.expand(placeholders, blocking: blocking))
            #expect(!expanded.contains("<!-- crow:") && !expanded.contains("<!-- /crow:"))
            #expect(!expanded.contains("default rule") && !expanded.contains("- default notes"))
            #expect(ReviewVerdictPolicy.expand(expanded, blocking: ReviewSeverity.defaultBlocking) == expanded)
        }
    }

    /// What a plugin install reads, with no Crow expansion: each region's text
    /// is Crow's default policy, word for word. A reword of the default must
    /// land in the skill too, or plugin users get a different rule.
    @Test func theShippedRegionsHoldTheDefaultPolicy() throws {
        let skill = try Self.realSkill()
        #expect(ReviewVerdictPolicy.ruleRegion.content(in: skill) == Self.goldenRule)
        #expect(ReviewVerdictPolicy.gradingGuidanceRegion.content(in: skill) == ReviewVerdictPolicy.gradingGuidanceBlock)
        #expect(ReviewVerdictPolicy.notesRegion.content(in: skill) == Self.goldenNotes)
        #expect(!skill.contains("{{CROW_"), "a plugin install would show a raw placeholder")
    }

    // MARK: - The bundled skill actually carries the regions

    /// Both halves of the skill must carry every region, or the policy
    /// silently stops reaching the agent for whichever build reads that half
    /// (dev reads `skills/`, release reads `Resources/*.template`). The shell
    /// gate `check-workspace-custom-instructions.sh` asserts this too; this is
    /// the version that runs in `swift test`.
    @Test func bothHalvesOfTheBundledSkillCarryEveryRegion() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var root: URL?
        for _ in 0..<10 {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("skills/crow-review-pr/SKILL.md").path) {
                root = dir
                break
            }
            dir = dir.deletingLastPathComponent()
        }
        let repoRoot = try #require(root, "could not locate the repo root from \(#filePath)")

        let skill = try String(
            contentsOf: repoRoot.appendingPathComponent("skills/crow-review-pr/SKILL.md"),
            encoding: .utf8)
        let template = try String(
            contentsOf: repoRoot.appendingPathComponent("Resources/crow-review-pr-SKILL.md.template"),
            encoding: .utf8)

        #expect(skill == template, "the two halves of crow-review-pr must stay byte-identical")
        for region in [
            ReviewVerdictPolicy.ruleRegion,
            ReviewVerdictPolicy.gradingGuidanceRegion,
            ReviewVerdictPolicy.notesRegion,
        ] {
            #expect(region.content(in: skill) != nil, "SKILL.md lost the \(region.name) region")
            #expect(skill.components(separatedBy: region.open).count == 2, "\(region.name) appears once")
        }
        // CROW-1511: the static Summary Table legend and its placeholder are gone.
        #expect(!skill.contains("{{CROW_REVIEW_VERDICT_TABLE}}"))
        #expect(!skill.contains("### Summary Table"))
    }

    /// End-to-end on the real skill: the default expansion reproduces the exact
    /// prose the file carried before CROW-963, and a red-only workspace does not.
    @Test func expandingTheRealSkillReproducesTodaysDefaultText() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var found: URL?
        for _ in 0..<10 {
            let candidate = dir.appendingPathComponent("skills/crow-review-pr/SKILL.md")
            if FileManager.default.fileExists(atPath: candidate.path) {
                found = candidate
                break
            }
            dir = dir.deletingLastPathComponent()
        }
        let skill = try String(contentsOf: try #require(found), encoding: .utf8)

        let asDefault = ReviewVerdictPolicy.expand(skill, blocking: ReviewSeverity.defaultBlocking)
        #expect(asDefault.contains(Self.goldenRule))
        #expect(asDefault.contains(Self.goldenNotes))
        // CROW-986: the real skill carries the grading guidance and expands it.
        #expect(asDefault.contains("An accepted risk is not a blocker."))

        let asRedOnly = ReviewVerdictPolicy.expand(skill, blocking: [.red])
        #expect(!asRedOnly.contains(Self.goldenRule))
        #expect(asRedOnly.contains("Yellow and Green findings do not gate the verdict."))
        // The verdict still lands in the Recommendation line Step 5a checks.
        #expect(asRedOnly.contains("**Recommendation:** [Approve | Request Changes] — driven by [N Red, M Yellow, K Green] findings."))
        #expect(!asRedOnly.contains("### Summary Table"))
    }

    // MARK: - Severity model

    @Test func canonicalizeSortsSeverestFirstAndDropsDuplicates() {
        #expect(ReviewSeverity.canonicalize([.green, .red, .yellow]) == [.red, .yellow, .green])
        #expect(ReviewSeverity.canonicalize([.yellow, .yellow]) == [.yellow])
        #expect(ReviewSeverity.canonicalize([]) == [])
    }

    @Test func defaultBlockingIsRedAndYellow() {
        #expect(ReviewSeverity.defaultBlocking == [.red, .yellow])
    }

    // MARK: - Grading guidance (CROW-986)

    /// CROW-1511: the grading block carries three rules for findings that are
    /// not cross-tenant — the consequence principle, the accepted-risk rule
    /// (kept verbatim in triage), and judging a declined finding on its merits.
    /// The two rules it replaced must be gone.
    @Test func gradingGuidanceCarriesTheThreeGradingRules() {
        let guidance = ReviewVerdictPolicy.gradingGuidanceBlock
        #expect(guidance.contains(Self.consequenceRule))
        #expect(guidance.contains(Self.acceptedRiskRule))
        #expect(guidance.contains(Self.declinedRule))
        // An accepted risk is still capped at Green rather than dropped.
        #expect(guidance.contains("at most **Green**"))

        #expect(!guidance.contains("Do not re-block a declined finding."))
        #expect(!guidance.contains("Grade against the diff, not the roadmap."))
        #expect(!guidance.contains("restated at most as **Green**"))
    }

    /// The triage dropped "only a human can accept a risk": the accepted-risk
    /// rule ships byte-for-byte as CROW-986/CROW-1321 left it.
    @Test func acceptedRiskRuleIsUnchanged() throws {
        let line = try #require(Self.ruleLine(Self.acceptedRiskRule, in: ReviewVerdictPolicy.gradingGuidanceBlock))
        #expect(line == "- **An accepted risk is not a blocker.** A hazard the PR explicitly documents and consciously accepts is at most **Green** — except a cross-tenant finding, which stays **Red** under the floor above. When the diff is correct and the only disagreement is whether to accept a risk the author has already called out, and that risk is not cross-tenant, the acceptance is the author's decision to make — state your view in the body and let the verdict follow the grade, rather than blocking on it. A cross-tenant risk is never the author's to accept: it stays **Red**, and the verdict follows the floor.")
    }

    /// CROW-1511: an author's reply no longer caps a finding at Green. The
    /// reviewer checks the reply against the code, keeps the grade when it does
    /// not hold, and asks for evidence rather than a preference.
    @Test func declinedFindingIsJudgedOnItsMerits() throws {
        let line = try #require(Self.ruleLine(Self.declinedRule, in: ReviewVerdictPolicy.gradingGuidanceBlock))
        #expect(line.contains("the reply is an argument, not a waiver: check it against the code"))
        #expect(line.contains("If it holds — it cites code, a test or a spec"))
        #expect(line.contains("say in the body why it holds"))
        #expect(line.contains("If the reply does not hold, keep the grade and say why not"))
        #expect(line.contains("A preference, a restatement of the design, or a promised follow-up is not evidence"))
    }

    /// CROW-1511: what keeps a disputed finding from looping forever is a
    /// two-round hand-off to a human, not a Green cap. The reviewer stops
    /// re-blocking and leaves the finding, with both cases, in the body.
    @Test func twoRoundsOfDisagreementHandTheFindingToAHuman() throws {
        let line = try #require(Self.ruleLine(Self.declinedRule, in: ReviewVerdictPolicy.gradingGuidanceBlock))
        #expect(line.contains("After **two** rounds of disagreement on the same finding"))
        #expect(line.contains("stop re-blocking it on your own judgment"))
        #expect(line.contains("take it out of the verdict by recording it as **Green (needs a human)**"))
        #expect(!line.contains("label"))
        #expect(line.contains("list it under **Needs a human** in the review body"))
        // The cross-tenant finding is restated at Red every round instead.
        #expect(line.contains("restated at **Red** every round until it is fixed or clears the deferral bar"))
        #expect(line.contains("a follow-up issue on its own is not a deferral"))
    }

    /// CROW-1511: one principle — the consequence if this merges as-is — in
    /// place of the "grade against the diff, not the roadmap" cap. Each grade
    /// is defined by its consequence.
    @Test func gradingGuidanceGradesByConsequenceIfMergedAsIs() throws {
        let line = try #require(Self.ruleLine(Self.consequenceRule, in: ReviewVerdictPolicy.gradingGuidanceBlock))
        #expect(line.contains("Ask what goes wrong if the PR merges exactly as written"))
        #expect(line.contains("**Red**: merging breaks something"))
        #expect(line.contains("**Yellow**: it works on the main path, but what is written has a real defect"))
        #expect(line.contains("a \"Done when\" item of the ticket it closes left unmet"))
        #expect(line.contains("**Green**: nothing goes wrong if it merges"))
        #expect(line.contains("Grade the code that is written, not the roadmap"))
    }

    /// The guidance bounds the *grade*, not the *gate*: it must render identically
    /// no matter which severities a workspace blocks on. Expanding a body that
    /// carries only the grading placeholder proves the substituted text does not
    /// vary with `blocking`.
    @Test func gradingGuidanceIsIndependentOfTheBlockingPolicy() {
        let body = ReviewVerdictPolicy.gradingGuidancePlaceholder
        let redOnly = ReviewVerdictPolicy.expand(body, blocking: [.red])
        let byDefault = ReviewVerdictPolicy.expand(body, blocking: ReviewSeverity.defaultBlocking)
        let everything = ReviewVerdictPolicy.expand(body, blocking: ReviewSeverity.allCases)
        #expect(redOnly == byDefault)
        #expect(byDefault == everything)
        #expect(redOnly == ReviewVerdictPolicy.gradingGuidanceBlock)
    }

    // MARK: - Architecture study (CROW-1062)

    /// The Step 3 "Architecture & Existing Patterns" study step is static prose in
    /// the skill body (not a placeholder), so it must survive expansion under any
    /// workspace policy and reach every harness. Pin it on the real skill the same
    /// way `expandingTheRealSkillReproducesTodaysDefaultText` pins the verdict
    /// blocks: a reword or a dropped step fails here.
    @Test func expandedSkillCarriesTheArchitectureStudyStepForEveryPolicy() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var found: URL?
        for _ in 0..<10 {
            let candidate = dir.appendingPathComponent("skills/crow-review-pr/SKILL.md")
            if FileManager.default.fileExists(atPath: candidate.path) {
                found = candidate
                break
            }
            dir = dir.deletingLastPathComponent()
        }
        let skill = try String(contentsOf: try #require(found), encoding: .utf8)

        for blocking in [ReviewSeverity.defaultBlocking, [.red], ReviewSeverity.allCases] {
            let expanded = ReviewVerdictPolicy.expand(skill, blocking: blocking)
            // The study step, its two load-bearing instructions, and the grade it
            // mandates for architectural mismatch.
            #expect(expanded.contains("Architecture & Existing Patterns (study this before scoring the diff):"),
                    "\(blocking) lost the architecture study step")
            #expect(expanded.contains("Name the existing pathway the change should have extended"),
                    "\(blocking) lost the name-the-existing-pathway instruction")
            #expect(expanded.contains("Invents a parallel mechanism where a small extension of current behavior would do."),
                    "\(blocking) lost the reinvented-pathway finding")
            #expect(expanded.contains("grade them **Yellow** (should-fix) or **Red** (must-fix), never Green"),
                    "\(blocking) lost the Yellow/Red grade for architecture findings")
            // The posted review body must carry the section too, so the study is visible.
            #expect(expanded.contains("### Architecture / Existing Patterns"),
                    "\(blocking) lost the review-body architecture section")
        }
    }

    /// The grade-side reconciliation (CROW-1062), carried by the consequence
    /// principle since CROW-1511: an architectural defect is not "roadmap", so a
    /// reviewer cannot cap a reinvented-pathway finding at Green by calling it a
    /// future refactor.
    @Test func gradingGuidanceLetsArchitectureDefectsBlock() throws {
        let line = try #require(Self.ruleLine(Self.consequenceRule, in: ReviewVerdictPolicy.gradingGuidanceBlock))
        #expect(line.contains("a change that reinvents a pathway the codebase already has"))
        #expect(line.contains("may be graded **Yellow** or **Red**, not waved through as a future refactor."))
    }

    // MARK: - Cross-tenant Red floor (CROW-1321)

    private static let floorRule = "**Cross-tenant effect or exposure is always Red.**"
    private static let consequenceRule = "**Grade by the consequence if this merges as-is.**"
    private static let acceptedRiskRule = "**An accepted risk is not a blocker.**"
    private static let declinedRule = "**Judge a declined finding on its merits.**"

    /// The bullet that opens with `header`, up to the end of its line. Each
    /// grading rule is one line, so a carve-out asserted here sits in the rule
    /// the agent is applying — not somewhere else in the block.
    private static func ruleLine(_ header: String, in text: String) -> Substring? {
        text.split(separator: "\n").first { $0.hasPrefix("- \(header)") }
    }

    /// corveil/corveil#620 graded "Org A's keyword/regex rules apply to Org B's
    /// traffic" Green under the accepted-risk rule. The floor must name both
    /// halves of the class — effect and exposure — and define effect in the
    /// ticket's terms, so a reviewer can't argue a finding out of it.
    @Test func gradingGuidanceCarriesTheCrossTenantRedFloor() {
        let guidance = ReviewVerdictPolicy.gradingGuidanceBlock
        #expect(guidance.contains(Self.floorRule))
        #expect(guidance.contains(
            "*Cross-tenant effect* means one tenant's config or data changes another tenant's requests, responses, records, limits, availability or costs."))
        #expect(guidance.contains("*Cross-tenant exposure* means one tenant can read another tenant's config or data"))
        #expect(guidance.contains("A finding of either is **Red** — never Yellow, never Green."))
        #expect(guidance.contains(
            "The consequence, accepted-risk and declined-finding rules below **do not apply** to it"))
    }

    /// The floor has to be read before the caps, or an agent applying the
    /// accepted-risk rule top-down never reaches it. Order is asserted on all three.
    @Test func crossTenantFloorPrecedesEveryCap() throws {
        let guidance = ReviewVerdictPolicy.gradingGuidanceBlock
        let floor = try #require(guidance.range(of: Self.floorRule))
        for cap in [Self.consequenceRule, Self.acceptedRiskRule, Self.declinedRule] {
            let capRange = try #require(guidance.range(of: cap), "lost \(cap)")
            #expect(floor.lowerBound < capRange.lowerBound, "\(cap) precedes the cross-tenant floor")
        }
    }

    /// Stating the floor once is not enough: the #620 reviewer applied the
    /// accepted-risk rule on its own terms. Each cap carries its own carve-out,
    /// on the same line as the cap.
    @Test func everyCapExemptsCrossTenantFindings() throws {
        let guidance = ReviewVerdictPolicy.gradingGuidanceBlock
        #expect(guidance.contains("A cross-tenant finding is exempt from all three:"))

        let acceptedRisk = try #require(Self.ruleLine(Self.acceptedRiskRule, in: guidance))
        #expect(acceptedRisk.contains("except a cross-tenant finding, which stays **Red**"))

        let declined = try #require(Self.ruleLine(Self.declinedRule, in: guidance))
        #expect(declined.contains("unless it is a cross-tenant finding, which stays **Red**"))

        let consequence = try #require(Self.ruleLine(Self.consequenceRule, in: guidance))
        #expect(consequence.contains("unless the finding is cross-tenant, which is **Red** under the floor above"))
    }

    /// A carve-out in a cap's first sentence does not qualify the sentences after
    /// it. A reviewer reads "if you remain unconvinced, leave it Green" on its own
    /// terms — the #620 failure mode — so every sentence or clause in a cap that
    /// tells the reviewer to grade Green or stand down must itself carve out a
    /// cross-tenant finding.
    @Test func everyStandDownClauseInACapCarvesOutCrossTenantFindings() throws {
        let guidance = ReviewVerdictPolicy.gradingGuidanceBlock
        let standDownMarkers = [
            "Green", "rather than blocking", "instead of holding up", "not permitted",
            // CROW-1511: the declined-finding rule's ways of standing down.
            "drop the finding", "lower its grade", "stop re-blocking", "needs a human",
        ]

        for cap in [Self.consequenceRule, Self.acceptedRiskRule, Self.declinedRule] {
            let line = try #require(Self.ruleLine(cap, in: guidance))
            let clauses = line
                .replacingOccurrences(of: "; ", with: ". ")
                .components(separatedBy: ". ")
            for clause in clauses where standDownMarkers.contains(where: clause.contains) {
                #expect(clause.contains("cross-tenant"),
                        "\(cap) stands down without a cross-tenant carve-out: \(clause)")
            }
        }
    }

    /// #620 deferred the hazard to an issue the same PR closed. All three bar
    /// items must be present, each checked by the reviewer, and a closed — or
    /// about-to-be-closed — issue must not satisfy the first.
    @Test func gradingGuidanceCarriesTheDeferralBar() {
        let guidance = ReviewVerdictPolicy.gradingGuidanceBlock
        #expect(guidance.contains("**Deferral bar.**"))
        #expect(guidance.contains("you have checked each one yourself rather than taking the PR's word for it"))
        #expect(guidance.contains("an **open** tracking issue"))
        #expect(guidance.contains("an issue this PR closes does not count"))
        #expect(guidance.contains("a `// DEFERRED(#N):` marker at the site"))
        #expect(guidance.contains("the exceptions table of the repo's tenant-isolation ADR, where the repo has one"))
        #expect(guidance.contains("When any one is missing, the finding stays **Red**."))
    }

    @Test func gradingGuidanceCarriesTheTenantEffectChecklist() {
        let guidance = ReviewVerdictPolicy.gradingGuidanceBlock
        #expect(guidance.contains("`### Tenant effect`"))
        for question in [
            "1. Which org's requests consult this state?",
            "2. Can org A's row change org B's outcome?",
            "3. Is any org argument dropped, Nil, or optional?",
            "4. Does a test pin cross-org behavior?",
        ] {
            #expect(guidance.contains(question), "lost checklist question \(question)")
        }
        #expect(guidance.contains("`n/a — <why>`"))
        // CROW-1511: an n/a section is one line, not four answered questions.
        #expect(guidance.contains("the section is the single line `n/a — <why>`, without the four questions"))
        // Generic: repo rules stack on the floor, never under it.
        #expect(guidance.contains("they can add to it, never lower it"))
    }

    /// End-to-end on the real skill: under every policy the floor reaches the
    /// agent ahead of the accepted-risk rule, the review body asks for the
    /// Tenant effect section, and Step 5a refuses a draft without it.
    @Test func expandedSkillCarriesTheTenantEffectGateForEveryPolicy() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var found: URL?
        for _ in 0..<10 {
            let candidate = dir.appendingPathComponent("skills/crow-review-pr/SKILL.md")
            if FileManager.default.fileExists(atPath: candidate.path) {
                found = candidate
                break
            }
            dir = dir.deletingLastPathComponent()
        }
        let skill = try String(contentsOf: try #require(found), encoding: .utf8)

        for blocking in [ReviewSeverity.defaultBlocking, [.red], ReviewSeverity.allCases] {
            let expanded = ReviewVerdictPolicy.expand(skill, blocking: blocking)
            let floor = try #require(expanded.range(of: Self.floorRule), "\(blocking) lost the floor")
            let acceptedRisk = try #require(expanded.range(of: Self.acceptedRiskRule))
            #expect(floor.lowerBound < acceptedRisk.lowerBound, "\(blocking) put the floor after the accepted-risk rule")

            #expect(expanded.contains("### Tenant effect\n"), "\(blocking) lost the review-body section")
            #expect(expanded.contains("#### Tenant effect check"), "\(blocking) lost the Step 5a check")
            #expect(expanded.contains("**No section** ⇒ do not post."))
            #expect(expanded.contains("Only after **all three** checks pass"))
            // Step 4b's unverified-Red downgrade must not become a back door.
            #expect(expanded.contains("its absence is the verification — the finding stays **Red**"))
        }
    }

    // MARK: - Finding defects, not grading or format (CROW-1511)

    private static func realSkill() throws -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<10 {
            let candidate = dir.appendingPathComponent("skills/crow-review-pr/SKILL.md")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return try String(contentsOf: candidate, encoding: .utf8)
            }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    /// Step 3 names the three likeliest production failures and checks each,
    /// states findings without writing the fix, and makes a re-review a fresh
    /// pass over the whole diff before the earlier findings are checked off.
    /// Static prose, so pinned on the expanded real skill under every policy.
    @Test func expandedSkillSpendsStepThreeOnFindingDefects() throws {
        let skill = try Self.realSkill()
        for blocking in [ReviewSeverity.defaultBlocking, [.red], ReviewSeverity.allCases] {
            let expanded = ReviewVerdictPolicy.expand(skill, blocking: blocking)
            // Adversarial step.
            #expect(expanded.contains("Name the **three likeliest ways this change fails in production**"))
            #expect(expanded.contains("A failure mode you could not check is a finding, not a pass."))
            #expect(expanded.contains("### Failure modes checked"))
            // Findings, not fixes.
            #expect(expanded.contains("**State findings, not fixes:**"))
            #expect(expanded.contains("Add at most one line of direction."))
            #expect(expanded.contains("patches, diffs or code blocks of the fix;"))
            #expect(expanded.contains("step-by-step change lists;"))
            #expect(expanded.contains("product decisions that belong to the ticket owner"))
            #expect(expanded.contains("predictions about your next verdict (\"I'd expect to approve once…\")."))
            // Fresh re-review.
            #expect(expanded.contains("Do the full review above on the **whole PR diff**, as if you were seeing it for the first time."))
            #expect(expanded.contains("Check each earlier finding off against the current code"))
            #expect(expanded.contains("Do not copy your earlier review and add \"fixed in <sha>\"."))
        }
    }

    /// PR #1514 review: reading the earlier reviews before the fresh pass is the
    /// anchoring the re-review rule removes. Step 2 must not fetch them, and the
    /// fetch must come after the fresh-pass step, as in `reReviewPrompt`. The
    /// inline-comments call takes the PR number, never a literal placeholder.
    @Test func earlierReviewsAreReadOnlyAfterTheFreshPass() throws {
        let skill = try Self.realSkill()
        let step2 = try #require(skill.range(of: "### Step 2: Gather PR Information"))
        let step3 = try #require(skill.range(of: "### Step 3: Review the Code"))
        let fetch = try #require(skill.range(of: "gh pr view \"$PR\" --json reviews,comments"))
        let freshPass = try #require(skill.range(of: "Do the full review above on the **whole PR diff**"))

        #expect(skill[step2.upperBound..<step3.lowerBound].contains("Do **not** read the PR's earlier reviews yet."))
        #expect(step3.lowerBound < fetch.lowerBound, "Step 2 still fetches the earlier reviews")
        #expect(freshPass.lowerBound < fetch.lowerBound, "earlier reviews are read before the fresh pass")
        #expect(skill.contains("gh api \"repos/{owner}/{repo}/pulls/$PR_NUMBER/comments\""))
        #expect(!skill.contains("<PR number>"))
    }

    /// The template trims what repeats every review: no Summary Table, a
    /// one-line Tenant effect when tenancy is n/a (Step 5a still requires the
    /// section), optional Strengths. A disputed finding gets its own section
    /// and adds no label (crow#1914).
    @Test func expandedSkillTrimsTheFixedTemplateSections() throws {
        let skill = try Self.realSkill()
        let expanded = ReviewVerdictPolicy.expand(skill, blocking: ReviewSeverity.defaultBlocking)
        #expect(!expanded.contains("### Summary Table"))
        #expect(!expanded.contains("| Color  | Meaning"))
        #expect(expanded.contains("this section is one line, `n/a — <why>`, with no checklist"))
        #expect(expanded.contains("**No section** ⇒ do not post."))
        #expect(expanded.contains("- **Strengths:** [optional — only when something is worth calling out]"))
        #expect(!expanded.contains("**Strengths:**\n- [Positive security aspects]"))
        #expect(expanded.contains("### Needs a human (only when a finding is handed off)"))
        #expect(expanded.contains("### Step 5d: The review line (crow#1816)"))
        // `ci:full` is the only label the skill adds.
        #expect(expanded.components(separatedBy: "--add-label \"").count == 2)
        #expect(expanded.contains("--add-label \"ci:full\""))
    }

    /// crow#1937: a grown diff is a note under its own heading. Whatever the
    /// workspace blocks on, nothing in the skill ties the verdict to the size,
    /// asks a person to accept it, or puts it under **Needs a human**.
    @Test(arguments: [ReviewSeverity.defaultBlocking, [.red], [.red, .yellow, .green]])
    func growthIsANoteThatNeverAffectsTheVerdict(blocking: [ReviewSeverity]) throws {
        let expanded = ReviewVerdictPolicy.expand(try Self.realSkill(), blocking: blocking)
        #expect(expanded.contains("**The growth never affects the verdict.**"))
        #expect(expanded.contains("This is a note and doesn't affect the verdict."))
        #expect(expanded.range(of: "growth[ _-]?stop", options: [.regularExpression, .caseInsensitive]) == nil)
        #expect(!expanded.contains("accept this size"))

        let human = try #require(expanded.range(of: "### Needs a human ("))
        let growth = try #require(expanded.range(of: "### Diff growth (only when `GROWTH_NOTE=true`)"))
        let verdict = try #require(expanded.range(of: "**Recommendation:** [Approve | Request Changes]"))
        #expect(human.upperBound < growth.lowerBound && growth.upperBound < verdict.lowerBound)
        #expect(!expanded[human.upperBound..<growth.lowerBound].lowercased().contains("grew"))
    }
}
