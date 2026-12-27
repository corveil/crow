import CrowIPC
import Foundation
import Testing
@testable import CrowCLILib

// MARK: - Waiting for an AWS sign-in (crow#2014)

private let validUUID = "b7c1e2d3-4f5a-6789-abcd-0123456789ab"

@Test func awsWaitTakesASessionAProfileAndSteps() throws {
    let wait = try AWSWait.parse(["--session", validUUID, "--profile", "demo", "--step", "read the logs", "--step", "roll out"])
    #expect(wait.params() == [
        "session_id": .string(validUUID), "profile": .string("demo"),
        "steps": .array([.string("read the logs"), .string("roll out")]),
    ])
    for bad in [
        ["--session", validUUID, "--profile", "demo"],
        ["--session", validUUID, "--profile", "demo", "--step", " "],
        ["--session", validUUID, "--profile=--debug", "--step", "a"],
        ["--session", "x", "--profile", "demo", "--step", "a"],
        ["--session", validUUID, "--step", "a"],
    ] {
        #expect(throws: (any Error).self, "\(bad)") { _ = try AWSWait.parse(bad) }
    }
}

@Test func awsCancelWaitAndCheckParse() throws {
    #expect(try AWSCancelWait.parse(["--session", validUUID]).params() == ["session_id": .string(validUUID)])
    #expect(try AWSCancelWait.parse(["--session", validUUID, "--profile", "demo"]).params()["profile"] == .string("demo"))
    #expect(try AWSCheck.parse(["--profile", "demo"]).profile == "demo")
    #expect(throws: (any Error).self) { _ = try AWSCheck.parse([]) }
    #expect(throws: (any Error).self) { _ = try AWSCheck.parse(["--profile", "a`b"]) }
}

@Test func awsHasNoVerbToAddAProfileOrSignIn() {
    let verbs = AWSCommand.configuration.subcommands.map { $0.configuration.commandName }
    #expect(verbs == ["wait", "cancel-wait", "check", "status"])
}
