import ArgumentParser
import CrowIPC
import Foundation
import Testing
@testable import CrowCLILib

// The agent a new session runs, and how (crow#1988): one set of flags on every
// verb that starts a session, as New's options control sends them.

private let options = ["--agent", "codex", "--model", "gpt-x", "--effort", "high", "--permission-mode", "auto"]
private let sent: [String: JSONValue] = [
    "agent_kind": .string("codex"), "model": .string("gpt-x"), "effort": .string("high"),
    "permission_mode": .string("auto"),
]
private let issueURL = "https://github.com/acme/api/issues/7"
private let prURL = "https://github.com/acme/api/pull/7"

@Test func everyStartVerbSendsTheAgentOptions() throws {
    let cases: [(ParsableCommand, [String: JSONValue])] = try [
        (WorkOnIssue.parse(["--url", issueURL] + options), WorkOnIssue.parse(["--url", issueURL] + options).sentParams()),
        (StartWork.parse(["--url", issueURL] + options),
         StartWork.parse(["--url", issueURL] + options).sentParams(environment: [:])),
        (StartReview.parse(["--url", prURL] + options),
         StartReview.parse(["--url", prURL] + options).sentParams(environment: [:])),
        (SpawnChild.parse(["--repo", "api", "--task", "Fix it"] + options),
         SpawnChild.parse(["--repo", "api", "--task", "Fix it"] + options).sentParams(environment: [:])),
        (NewSession.parse(["--name", "x"] + options), NewSession.parse(["--name", "x"] + options).sentParams(environment: [:])),
    ]
    for (command, params) in cases {
        var command = command
        try command.validate()
        for (key, value) in sent {
            #expect(params[key] == value, "\(type(of: command)) \(key)")
        }
    }
}

@Test func withoutThemNothingIsSent() throws {
    #expect(try WorkOnIssue.parse(["--url", issueURL]).sentParams() == ["url": .string(issueURL)])
    #expect(try SpawnChild.parse(["--pr", prURL]).sentParams(environment: [:]) == ["pr_url": .string(prURL)])
    #expect(try NewSession.parse(["--name", "x"]).sentParams(environment: [:]) == ["name": .string("x")])
}

@Test func badAgentOptionsAreUsageErrors() {
    let bad = [["--permission-mode", "yolo"], ["--model", " "], ["--effort", ""], ["--agent", " "]]
    for extra in bad {
        #expect(throws: (any Error).self, "\(extra)") { try WorkOnIssue.parse(["--url", issueURL] + extra) }
        #expect(throws: (any Error).self, "\(extra)") { try StartReview.parse(["--url", prURL] + extra) }
    }
    #expect(throws: (any Error).self) { try CreateManager.parse(["--permission-mode", "yolo"]) }
    #expect(throws: (any Error).self) { try NewSession.parse(["--name", "x", "--effort", " "]) }
}

@Test func workOnIssueWaitsWhenAsked() throws {
    #expect(try WorkOnIssue.parse(["--url", issueURL, "--wait"]).sentParams()
        == ["url": .string(issueURL), "wait": .bool(true)])
}

@Test func startPreviewAndOptionsAreReachableFromTheRoot() throws {
    #expect(try CrowCommand.parseAsRoot(["start-preview", "--url", "OPS-9"]) is StartPreviewCommand)
    #expect(try CrowCommand.parseAsRoot(["start-options"]) is StartOptionsCommand)
    #expect(throws: (any Error).self) { try StartPreviewCommand.parse(["--url", " "]) }
}
