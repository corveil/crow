import Foundation
import Testing
import ArgumentParser
import CrowCore
import CrowIPC
@testable import CrowCLILib

// MARK: - Board & workflow command parsing (CROW-817)

private let sessionUUID = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
private let issueURL = "https://github.com/corveil/crow/issues/817"
private let prURL = "https://github.com/corveil/crow/pull/842"

// MARK: work-on-issue

@Test func workOnIssueParsesURL() throws {
    let cmd = try WorkOnIssue.parse(["--url", issueURL])
    #expect(cmd.url == issueURL)
}

@Test func workOnIssueRejectsUnsafeURLs() {
    // Mirrors the daemon's `isSafeIssueURL`: the URL is typed into the Manager
    // terminal, so whitespace/control characters would split the prompt.
    for bad in ["", "not-a-url", "ftp://example.com/x", "https://ex.com/a b",
                "https://ex.com/a\nrm -rf /", "https://ex.com/a\u{7F}"] {
        #expect(throws: (any Error).self) {
            _ = try WorkOnIssue.parse(["--url", bad])
        }
    }
}

/// `--wait` exits 0 only for a setup that finished (crow#1988).
@Test func workOnIssueWaitFailsWithoutAnOutcome() {
    func failed(_ status: String, wait: Bool) -> Bool { WorkOnIssue.failed(["status": .string(status)], wait: wait) }
    #expect(!failed("ok", wait: true))
    #expect(failed("error", wait: true))
    #expect(failed("already_dispatching", wait: true))
    #expect(!failed("already_dispatching", wait: false))
    #expect(!failed("dispatched", wait: false))
}

// MARK: batch-work-on-issues

@Test func batchWorkOnIssuesCollectsRepeatedURLsInOrder() throws {
    let cmd = try BatchWorkOnIssues.parse([
        "--url", issueURL, "--url", "https://github.com/corveil/crow/issues/818",
    ])
    #expect(cmd.url == [issueURL, "https://github.com/corveil/crow/issues/818"])
    #expect(cmd.urlsFile == nil)
}

@Test func batchWorkOnIssuesParsesURLsFile() throws {
    let cmd = try BatchWorkOnIssues.parse(["--urls-file", "-"])
    #expect(cmd.url.isEmpty)
    #expect(cmd.urlsFile == "-")
}

@Test func batchWorkOnIssuesRequiresAtLeastOneSource() {
    #expect(throws: (any Error).self) {
        _ = try BatchWorkOnIssues.parse([])
    }
}

@Test func batchWorkOnIssuesRejectsBlankInlineURL() {
    #expect(throws: (any Error).self) {
        _ = try BatchWorkOnIssues.parse(["--url", "   "])
    }
}

@Test func batchWorkOnIssuesAcceptsMalformedURLs() throws {
    // Deliberate: the daemon drops unsafe URLs into `rejected` and starts the
    // rest, so one bad ticket can't block the batch. Rejecting locally would
    // destroy that behavior.
    let cmd = try BatchWorkOnIssues.parse(["--url", "not-a-url", "--url", issueURL])
    #expect(cmd.url == ["not-a-url", issueURL])
}

@Test func exploreIssueParsesURL() throws {
    let cmd = try ExploreIssue.parse(["--url", issueURL])
    #expect(cmd.url == issueURL)
}

@Test func exploreIssueRejectsUnsafeURLs() {
    for bad in ["", "not-a-url", "ftp://example.com/x", "https://ex.com/a b"] {
        #expect(throws: (any Error).self) {
            _ = try ExploreIssue.parse(["--url", bad])
        }
    }
}

@Test func batchExploreIssuesCollectsRepeatedURLsInOrder() throws {
    let cmd = try BatchExploreIssues.parse([
        "--url", issueURL, "--url", "https://github.com/corveil/crow/issues/818",
    ])
    #expect(cmd.url == [issueURL, "https://github.com/corveil/crow/issues/818"])
}

@Test func batchExploreIssuesRequiresAtLeastOneSource() {
    #expect(throws: (any Error).self) {
        _ = try BatchExploreIssues.parse([])
    }
}

// MARK: start-review

@Test func startReviewParsesURL() throws {
    let cmd = try StartReview.parse(["--url", prURL])
    #expect(cmd.url == prURL)
}

@Test func startReviewAcceptsURLWorkOnIssueWouldReject() throws {
    // Intentional asymmetry: start-review's URL goes to git clone /
    // SessionService, not terminal keystrokes, so the daemon doesn't run
    // `isSafeIssueURL` on it and neither do we.
    let odd = "ssh://git@example.com/repo"
    #expect(throws: (any Error).self) { _ = try WorkOnIssue.parse(["--url", odd]) }
    let cmd = try StartReview.parse(["--url", odd])
    #expect(cmd.url == odd)
}

@Test func startReviewRejectsBlankURL() {
    #expect(throws: (any Error).self) {
        _ = try StartReview.parse(["--url", "   "])
    }
}

/// `--runtime` (crow#1635): `terminal` or `sdk` goes on the wire; omitted,
/// nothing is sent and the daemon uses the review default.
@Test func startReviewSendsTheRuntime() throws {
    let plain = try StartReview.parse(["--url", prURL])
    #expect(plain.sentParams(environment: [:]) == ["url": .string(prURL)])
    for runtime in ["terminal", "sdk"] {
        let cmd = try StartReview.parse(["--url", prURL, "--runtime", runtime])
        #expect(cmd.sentParams(environment: [:]) == ["url": .string(prURL), "runtime": .string(runtime)])
    }
    #expect(throws: (any Error).self) { _ = try StartReview.parse(["--url", prURL, "--runtime", "tmux"]) }
}

@Test func startReviewTrimsSurroundingWhitespaceBeforeSending() throws {
    // Validation only checked emptiness on the trimmed value, so an untrimmed
    // `--url` could reach `git clone` with padding. Trim what goes on the wire,
    // matching how `BoardArgs.urlList` treats the batch verb's inputs.
    let cmd = try StartReview.parse(["--url", "  \(prURL)\n "])
    #expect(cmd.trimmedURL == prURL)
}

// MARK: start-work (crow#1803)

@Test func startWorkSendsDefaults() throws {
    let cmd = try StartWork.parse(["--url", " \(issueURL)\n"])
    #expect(cmd.sentParams(environment: [:]) == [
        "url": .string(issueURL), "explore": .bool(false), "unattended": .bool(false),
    ])
}

@Test func startWorkSendsEveryFlag() throws {
    let cmd = try StartWork.parse(["--url", issueURL, "--explore", "--unattended", "--runtime", "sdk"])
    #expect(cmd.sentParams(environment: [:]) == [
        "url": .string(issueURL), "explore": .bool(true), "unattended": .bool(true), "runtime": .string("sdk"),
    ])
}

// MARK: An epic's cascade

@Test func startWorkAndWorkOnIssueSendACascade() throws {
    let flags = "--gate auto --reviewer octocat"
    for args in [["--cascade", "--cascade-flags", flags], ["--cascade-flags=\(flags)", "--cascade"]] {
        let start = try StartWork.parse(["--url", issueURL] + args).sentParams(environment: [:])
        #expect(start["cascade"] == .bool(true))
        #expect(start["cascade_flags"] == .string(flags))
        let board = try WorkOnIssue.parse(["--url", issueURL] + args).sentParams()
        #expect(board["cascade"] == .bool(true))
        #expect(board["cascade_flags"] == .string(flags))
    }
    let plain = try StartWork.parse(["--url", issueURL, "--cascade"]).sentParams(environment: [:])
    #expect(plain["cascade"] == .bool(true))
    #expect(plain["cascade_flags"] == nil)
}

@Test func aCascadeCantExploreAndItsFlagsNeedIt() {
    for args in [["--cascade", "--explore"], ["--cascade-flags", "--dry-run"]] {
        #expect(throws: (any Error).self) { _ = try StartWork.parse(["--url", issueURL] + args) }
    }
}

// MARK: Lineage (crow#1820)

/// Run inside a Crow session, the spawn verbs name it as `from_session`, which
/// crowd records as the new session's parent. Outside one, or with a
/// `$CROW_SESSION_ID` that isn't a UUID, they send none and still work.
@Test func spawnVerbsSendTheCallingSession() throws {
    let caller = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
    let inside = ["CROW_SESSION_ID": caller]
    let review = try StartReview.parse(["--url", prURL])
    #expect(review.sentParams(environment: inside) == ["url": .string(prURL), "from_session": .string(caller)])
    let work = try StartWork.parse(["--url", issueURL])
    #expect(work.sentParams(environment: inside)["from_session"] == .string(caller))
    for outside in [[:], ["CROW_SESSION_ID": ""], ["CROW_SESSION_ID": "not-a-uuid"]] {
        #expect(review.sentParams(environment: outside)["from_session"] == nil)
        #expect(work.sentParams(environment: outside)["from_session"] == nil)
    }
}

@Test func startWorkRejectsBadInput() {
    #expect(throws: (any Error).self) { _ = try StartWork.parse(["--url", "  "]) }
    #expect(throws: (any Error).self) { _ = try StartWork.parse(["--url", issueURL, "--runtime", "tmux"]) }
    #expect(throws: (any Error).self) { _ = try StartWork.parse([]) }
}

// MARK: create-manager

@Test func createManagerParsesWithoutAgent() throws {
    let cmd = try CreateManager.parse([])
    #expect(cmd.agent == nil)
}

@Test func createManagerParsesAgent() throws {
    let cmd = try CreateManager.parse(["--agent", "cursor"])
    #expect(cmd.agent == "cursor")
}

@Test func createManagerRejectsBlankAgent() {
    #expect(throws: (any Error).self) {
        _ = try CreateManager.parse(["--agent", "  "])
    }
}

@Test func createManagerAcceptsUnknownAgentKind() throws {
    // `AgentKind` is an open RawRepresentable struct that downstream packages
    // extend, so the CLI must not hold a stale allowlist.
    let cmd = try CreateManager.parse(["--agent", "some-future-agent"])
    #expect(cmd.agent == "some-future-agent")
}

// MARK: create-manager --host (crow#1832)

@Test func createManagerParsesHost() throws {
    #expect(try CreateManager.parse([]).host == nil)
    for host in ["auto", "this", "Mac mini", "BBBB0000-0000-4000-8000-0000000000B1"] {
        #expect(try CreateManager.parse(["--host", host]).host == host)
    }
    #expect(throws: (any Error).self) { _ = try CreateManager.parse(["--host", "  "]) }
}

// MARK: create-manager --runtime (crow#1634)

@Test func createManagerParsesRuntime() throws {
    #expect(try CreateManager.parse([]).runtime == nil)
    for runtime in ["terminal", "sdk"] {
        #expect(try CreateManager.parse(["--runtime", runtime]).runtime == runtime)
    }
    #expect(throws: (any Error).self) { _ = try CreateManager.parse(["--runtime", "rocket"]) }
    // Longer than the daemon's own wait for an SDK Manager's runner.
    #expect(createManagerTimeout > 40)
    // A host that asks the gateway (its key and machines, 15 s each) waits
    // that much longer; this machine asks it nothing (crow#1832).
    #expect(createManagerTimeout(host: "auto") >= 40 + 15 + 15 + 15)
    #expect(createManagerTimeout(host: "Mini") == createManagerTimeout(host: "auto"))
    #expect(createManagerTimeout(host: "this") == createManagerTimeout)
    #expect(createManagerTimeout(host: " Local ") == createManagerTimeout)
    #expect(createManagerTimeout(host: nil) == createManagerTimeout)
}

// MARK: create-manager --name / --prompt / --prompt-file (CROW-1474)

@Test func createManagerParsesNameAndPrompt() throws {
    let cmd = try CreateManager.parse(["--name", "review crow-1078", "--prompt", "Do the thing"])
    #expect(cmd.name == "review crow-1078")
    #expect(cmd.prompt == "Do the thing")
    #expect(try cmd.resolvedPrompt() == "Do the thing")
}

@Test func createManagerWithoutPromptResolvesNil() throws {
    let cmd = try CreateManager.parse([])
    #expect(try cmd.resolvedPrompt() == nil)
}

@Test func createManagerRejectsInvalidNames() {
    // Same rule as rename-session, plus whitespace-only.
    for bad in ["", "   ", "tab\there", String(repeating: "x", count: 257)] {
        #expect(throws: (any Error).self) {
            _ = try CreateManager.parse(["--name", bad])
        }
    }
}

@Test func createManagerRejectsBlankOrOversizedPrompt() {
    #expect(throws: (any Error).self) {
        _ = try CreateManager.parse(["--prompt", " \n "])
    }
    #expect(throws: (any Error).self) {
        _ = try CreateManager.parse([
            "--prompt", String(repeating: "x", count: ManagerCreation.maxPromptBytes + 1)])
    }
}

@Test func createManagerRejectsBothPromptSources() {
    #expect(throws: (any Error).self) {
        _ = try CreateManager.parse(["--prompt", "hi", "--prompt-file", "/tmp/brief.md"])
    }
}

@Test func createManagerReadsPromptFile() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("crow-1474-brief-\(UUID().uuidString).md")
    try "# Brief\n\nShip it.\n".write(to: url, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: url) }
    let cmd = try CreateManager.parse(["--prompt-file", url.path])
    #expect(try cmd.resolvedPrompt() == "# Brief\n\nShip it.\n")
}

@Test func createManagerRejectsEmptyPromptFile() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("crow-1474-empty-\(UUID().uuidString).md")
    try "\n".write(to: url, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: url) }
    let cmd = try CreateManager.parse(["--prompt-file", url.path])
    #expect(throws: (any Error).self) { _ = try cmd.resolvedPrompt() }
}

@Test func createManagerRejectsMissingPromptFile() throws {
    let cmd = try CreateManager.parse(["--prompt-file", "/nonexistent/crow-1474/brief.md"])
    #expect(throws: (any Error).self) { _ = try cmd.resolvedPrompt() }
}

// MARK: quick-action

@Test func quickActionParsesSessionAndAction() throws {
    let cmd = try QuickActionCmd.parse(["--session", sessionUUID, "--action", "fixChecks"])
    #expect(cmd.session == sessionUUID)
    #expect(cmd.action == "fixChecks")
}

@Test func quickActionAcceptsEveryKnownAction() throws {
    for action in validQuickActions {
        let cmd = try QuickActionCmd.parse(["--session", sessionUUID, "--action", action])
        #expect(cmd.action == action)
    }
}

@Test func quickActionRejectsInvalidUUIDAndAction() {
    #expect(throws: (any Error).self) {
        _ = try QuickActionCmd.parse(["--session", "nope", "--action", "fixChecks"])
    }
    #expect(throws: (any Error).self) {
        _ = try QuickActionCmd.parse(["--session", sessionUUID, "--action", "mergepr"])
    }
}

@Test func quickActionMergePRTakesHeadShaAndViaAgent() throws {
    // CROW-1598: a direct merge pinned to a head, or the old prompt path.
    let sha = "abc1234def5678abc1234def5678abc1234def56"
    let pinned = try QuickActionCmd.parse(["--session", sessionUUID, "--action", "mergePR", "--head-sha", sha])
    #expect(pinned.headSha == sha)
    #expect(pinned.viaAgent == false)
    let agent = try QuickActionCmd.parse(["--session", sessionUUID, "--action", "mergePR", "--via-agent"])
    #expect(agent.viaAgent)
    #expect(agent.headSha == nil)
}

@Test func quickActionRejectsMergeFlagsOnOtherActionsAndBadSha() {
    #expect(throws: (any Error).self) {
        _ = try QuickActionCmd.parse(["--session", sessionUUID, "--action", "fixChecks", "--via-agent"])
    }
    #expect(throws: (any Error).self) {
        _ = try QuickActionCmd.parse(["--session", sessionUUID, "--action", "fixChecks", "--head-sha", "abc1234"])
    }
    #expect(throws: (any Error).self) {
        _ = try QuickActionCmd.parse(["--session", sessionUUID, "--action", "mergePR", "--head-sha", "--admin"])
    }
    #expect(throws: (any Error).self) {
        _ = try QuickActionCmd.parse(["--session", sessionUUID, "--action", "mergePR", "--head-sha", "not-a-sha"])
    }
}

// MARK: read verbs + registration

@Test func boardReadVerbsParseWithNoArguments() throws {
    _ = try ListTickets.parse([])
    _ = try ListReviews.parse([])
    _ = try RefreshTickets.parse([])
}

@Test func boardVerbsAreRegisteredOnTheRootCommand() throws {
    // Each board verb must resolve from `crow <verb>`, not just as a type.
    let work = try CrowCommand.parseAsRoot(["work-on-issue", "--url", issueURL])
    #expect(work is WorkOnIssue)
    let batch = try CrowCommand.parseAsRoot(["batch-work-on-issues", "--url", issueURL])
    #expect(batch is BatchWorkOnIssues)
    let explore = try CrowCommand.parseAsRoot(["explore-issue", "--url", issueURL])
    #expect(explore is ExploreIssue)
    let batchExplore = try CrowCommand.parseAsRoot(["batch-explore-issues", "--url", issueURL])
    #expect(batchExplore is BatchExploreIssues)
    let review = try CrowCommand.parseAsRoot(["start-review", "--url", prURL])
    #expect(review is StartReview)
    let manager = try CrowCommand.parseAsRoot(["create-manager"])
    #expect(manager is CreateManager)
    let refresh = try CrowCommand.parseAsRoot(["refresh-tickets"])
    #expect(refresh is RefreshTickets)
    let quick = try CrowCommand.parseAsRoot(["quick-action", "--session", sessionUUID, "--action", "mergePR"])
    #expect(quick is QuickActionCmd)
    let tickets = try CrowCommand.parseAsRoot(["list-tickets"])
    #expect(tickets is ListTickets)
    let reviews = try CrowCommand.parseAsRoot(["list-reviews"])
    #expect(reviews is ListReviews)
}
