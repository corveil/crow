import CrowCore
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// The prompts in `Resources/AgentPrompts/`. What they make an agent do is
/// measured by `evals/field`; these tests hold the contract with the terminal.
@Suite("Agent prompt templates")
struct AgentPromptTemplateTests {
    private static let url = "https://github.com/acme/api/pull/7"

    /// Every template with a file, and whether it is the GitLab one.
    private static let shipped: [(AgentPromptTemplate, Bool)] = AgentPromptTemplate.allCases.flatMap { t in
        t == .selfReviewFailed ? [(t, false)] : [(t, false), (t, true)]
    }

    @Test func everyTemplateIsBundledAndRendersToOneSubmittedLine() {
        for (template, gitlab) in Self.shipped {
            let file = "\(template.rawValue).\(gitlab ? "gitlab" : "github").md"
            #expect(AgentPromptTemplate.source(file) != nil, "\(file) isn't in the bundle")
            let prompt = template.render(gitlab: gitlab, .init(url: Self.url, number: 7, failing: ["test"], headSha: "abc"))
            #expect(prompt.hasSuffix("\n") && !prompt.dropLast().contains(where: \.isNewline), "\(file) submits early")
            #expect(!prompt.contains("{{"), "\(file) names a value render doesn't have")
            #expect(prompt.contains(Self.url), "\(file) doesn't say which PR")
        }
    }

    @Test func noStrayFilesInTheFolder() throws {
        let dir = try #require(Bundle.module.url(forResource: "AgentPrompts", withExtension: nil))
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(files == Self.shipped.map { "\($0.0.rawValue).\($0.1 ? "gitlab" : "github").md" }.sorted())
    }

    @Test func unknownNumberAndNoCheckNamesStillRead() {
        let prompt = AgentPromptTemplate.checksFailing.render(gitlab: false, .init(url: Self.url))
        #expect(prompt.hasPrefix("Crow detected failing CI checks on the PR (\(Self.url)). Run `gh pr checks"))
        let review = AgentPromptTemplate.changesRequested.render(gitlab: false, .init(url: Self.url))
        #expect(review.contains("repos/{owner}/{repo}/pulls/<number>/comments"), "single braces are the agent's to fill")
    }

    @Test func longCheckListsAreCut() {
        let prompt = AgentPromptTemplate.checksFailing.render(
            gitlab: false, .init(url: Self.url, number: 7, failing: (1...7).map { "c\($0)" }))
        #expect(prompt.contains(" Failing checks: c1, c2, c3, c4, c5 (+2 more). "))
    }

    /// A check's name comes from the repo, so it can hold anything.
    @Test func aValueCantSubmitEarlyOrBeFilledAgain() {
        let prompt = AgentPromptTemplate.checksFailing.render(
            gitlab: false, .init(url: Self.url, number: 7, failing: ["a\nb", "{{url}}"]))
        #expect(prompt.contains("Failing checks: a b, {{url}}."))
        #expect(prompt.filter(\.isNewline).count == 1)
    }

    /// Every session shares `$TMPDIR`, so a prompt that has the agent write a
    /// body names a file no other session uses (CROW-1543).
    @Test func aBodyFileIsNamedForTheSession() {
        let file = "$TMPDIR/pr-body-$CROW_SESSION_ID.md"
        for (template, gitlab) in Self.shipped {
            let prompt = template.render(gitlab: gitlab, .init(url: Self.url, number: 7))
            #expect(!prompt.contains("<file>"), "\(template.rawValue) leaves the file name to the agent")
            if template == .changesRequested || template == .selfReviewFailed {
                #expect(prompt.contains(gitlab ? "--description \"$(cat \"\(file)\")\"" : "--body-file \"\(file)\""))
            }
        }
    }

    /// Reviews arrive and PRs merge while an agent works, so both review
    /// prompts read again before the push, and stop on a merged PR.
    @Test func reviewPromptsReadAgainBeforePushing() throws {
        for (template, gitlab) in Self.shipped where template == .changesRequested || template == .selfReviewFailed {
            let prompt = template.render(gitlab: gitlab, .init(url: Self.url, number: 7))
            let again = try #require(prompt.range(of: "un the step 1 command once more"))
            let push = try #require(prompt.range(of: "push so the", options: .caseInsensitive))
            #expect(again.lowerBound < push.lowerBound)
            #expect(prompt.contains("is merged or closed, stop"))
        }
    }
}
