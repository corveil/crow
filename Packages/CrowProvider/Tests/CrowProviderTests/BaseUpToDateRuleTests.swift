import XCTest
import CrowCore
@testable import CrowProvider

/// crow#1972: whether a base branch only merges up-to-date PRs. The shapes are
/// GitHub's own answers for repos the viewer does and doesn't administer.
final class BaseUpToDateRuleTests: XCTestCase {
    private func parse(
        classic: String = "null", updateRule: String? = "null", rules: String = "", total: Int? = nil
    ) throws -> Bool? {
        let count = total ?? (rules.isEmpty ? 0 : rules.components(separatedBy: #""type""#).count - 1)
        let update = updateRule.map { #""refUpdateRule":\#($0),"# } ?? ""
        return try GitHubCodeBackend.parseBaseUpToDateRule(
            #"{"data":{"repository":{"ref":{"branchProtectionRule":\#(classic),\#(update)"#
                + #""rules":{"totalCount":\#(count),"nodes":[\#(rules)]}}}}}"#)
    }

    private func checks(_ strict: String) -> String {
        #"{"type":"REQUIRED_STATUS_CHECKS","parameters":{"strictRequiredStatusChecksPolicy":\#(strict)}}"#
    }

    func testARulesetAnswers() throws {
        XCTAssertEqual(try parse(rules: checks("true")), true)
        XCTAssertEqual(try parse(rules: checks("false") + #",{"type":"DELETION","parameters":null}"#), false)
        XCTAssertEqual(try parse(rules: checks("false") + "," + checks("true")), true, "the strictest wins")
    }

    func testABaseWithNoRulesRequiresNothing() throws {
        XCTAssertEqual(try parse(), false)
    }

    func testClassicProtectionAnswersWhenReadable() throws {
        let update = #"{"requiredStatusCheckContexts":["build"]}"#
        XCTAssertEqual(try parse(
            classic: #"{"requiresStatusChecks":true,"requiresStrictStatusChecks":true}"#, updateRule: update), true)
        XCTAssertEqual(try parse(
            classic: #"{"requiresStatusChecks":true,"requiresStrictStatusChecks":false}"#, updateRule: update), false)
        XCTAssertEqual(try parse(
            classic: #"{"requiresStatusChecks":false,"requiresStrictStatusChecks":true}"#, updateRule: update), false)
    }

    func testClassicProtectionTheViewerCannotReadIsNoAnswer() throws {
        // cli/cli as a reader: the rule is null, but refUpdateRule shows one.
        let update = #"{"requiredStatusCheckContexts":["build"]}"#
        XCTAssertNil(try parse(updateRule: update))
        XCTAssertNil(try parse(updateRule: update, rules: checks("false")))
        XCTAssertEqual(try parse(updateRule: update, rules: checks("true")), true, "a strict ruleset is enough")
        XCTAssertNil(try parse(updateRule: nil), "refUpdateRule wasn't read")
    }

    func testAnIncompleteAnswerIsNoAnswer() throws {
        XCTAssertNil(try parse(rules: checks("null")))
        XCTAssertNil(try parse(rules: checks("false") + ",null", total: 2), "a rule came back null")
        XCTAssertNil(try parse(rules: checks("false"), total: 101), "more rules than one page")
        XCTAssertNil(try GitHubCodeBackend.parseBaseUpToDateRule(#"{"data":{"repository":{"ref":null}}}"#))
        XCTAssertNil(try GitHubCodeBackend.parseBaseUpToDateRule(#"{"data":{"repository":null}}"#))
        XCTAssertThrowsError(try GitHubCodeBackend.parseBaseUpToDateRule("gateway timeout"))
    }

    func testTheReadGoesToThePRsHostAndBase() async throws {
        let fake = FakeShellRunner()
        fake.responses = [.success(#"{"data":{"repository":{"ref":null}}}"#)]
        let backend = GitHubCodeBackend(shellRunner: fake)
        let answer = try await backend.baseRequiresUpToDateBranch(
            prURL: "https://ghe.example.com/acme/api/pull/7", baseBranch: "release/1.0")
        XCTAssertNil(answer)
        let args = try XCTUnwrap(fake.calls.first?.args)
        XCTAssertEqual(Array(args.prefix(5)), ["gh", "api", "graphql", "--hostname", "ghe.example.com"])
        for arg in ["owner=acme", "name=api", "ref=refs/heads/release/1.0"] {
            XCTAssertTrue(args.contains(arg), arg)
        }
    }

    func testOtherHostsGiveNoAnswer() async throws {
        let backend = GitLabCodeBackend(shellRunner: FakeShellRunner(), host: nil)
        let answer = try await backend.baseRequiresUpToDateBranch(
            prURL: "https://gitlab.com/acme/api/-/merge_requests/7", baseBranch: "main")
        XCTAssertNil(answer)
    }
}
