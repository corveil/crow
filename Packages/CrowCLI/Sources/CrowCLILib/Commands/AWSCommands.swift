import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// Waiting for an AWS sign-in (crow#2014) as CLI verbs. crowd notices the
// sign-in and tells the session; these only say what waits, and ask.

// MARK: - crow aws

public struct AWSCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "aws",
        abstract: "Wait for an AWS sign-in: Crow notices it and tells the session",
        discussion: """
        A session whose next steps need AWS says so with crow aws wait, then \
        ends its turn. The Inbox shows what it waits on, with buttons to sign \
        in on this Mac or from a phone. When the profile is signed in to the \
        expected account, wherever that was done, the session gets one message \
        naming the steps it can now run. Nobody has to type that they signed in.

        The operator adds each profile once, with the account number it should \
        reach, in Settings → Integrations → AWS. There is no verb for that. \
        Until then Crow runs no AWS command for it.

        Crow asks with aws sts get-caller-identity and keeps only the account \
        number and whether it worked. It opens no file under ~/.aws. It asks \
        only while a session waits (when a sign-in is written there, and once \
        a minute), and for crow aws check and crow aws wait.
        """,
        subcommands: [AWSWait.self, AWSCancelWait.self, AWSCheck.self, AWSStatus.self]
    )

    public init() {}
}

private func validateProfile(_ profile: String) throws {
    guard AWSSignIn.profileName(profile) != nil else { throw ValidationError("--\(AWSSignIn.badProfileMessage)") }
}

public struct AWSWait: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Say that a session waits on an AWS profile, and which steps wait",
        discussion: """
        Asks AWS first. With waiting: false the profile is signed in to the \
        expected account, so run the steps now: no message follows. With \
        waiting: true, do what needs no AWS and end the turn: Crow sends the \
        session one message when it can go on, after its turn if it is busy.

        state says where the profile stands: signed_in, signed_out, \
        other_account (found_account is the one it reached), not_added (the \
        operator adds it in Settings → Integrations → AWS), no_profile, \
        no_cli, no_answer or failed. message says it in words.

        Waiting again on the same profile adds steps to the wait. The wait \
        survives a crowd restart, and ends when the session is completed, \
        archived or deleted.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "AWS profile name") var profile: String
    @Option(name: .long, help: "A step that waits on the sign-in, in a few words (repeatable)") var step: [String] = []

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        try validateProfile(profile)
        guard AWSSignIn.steps(step) != nil else {
            throw ValidationError("--step: \(AWSSignIn.badStepsMessage)")
        }
    }

    func params() -> [String: JSONValue] {
        ["session_id": .string(session), "profile": .string(profile), "steps": .array(step.map { .string($0) })]
    }

    public func run() throws { printJSON(try rpc("aws-wait", params: params(), timeoutSeconds: 60)) }
}

public struct AWSCancelWait: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "cancel-wait",
        abstract: "Withdraw a session's wait: it no longer needs the sign-in",
        discussion: """
        Without --profile, every wait of the session goes. cancelled lists the \
        profiles it no longer waits on.
        """
    )

    @Option(name: .long, help: "Session UUID") var session: String
    @Option(name: .long, help: "Only the wait on this AWS profile") var profile: String?

    public init() {}

    public func validate() throws {
        try validateUUID(session, label: "session UUID")
        if let profile { try validateProfile(profile) }
    }

    func params() -> [String: JSONValue] {
        var params: [String: JSONValue] = ["session_id": .string(session)]
        if let profile { params["profile"] = .string(profile) }
        return params
    }

    public func run() throws { printJSON(try rpc("aws-wait-cancel", params: params())) }
}

public struct AWSCheck: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "check",
        abstract: "Ask now whether an AWS profile is signed in to the expected account",
        discussion: """
        For just before a step that needs AWS. Go on only with signed_in: \
        true. Anything else: crow aws wait. It exits 0 either way.
        """
    )

    @Option(name: .long, help: "AWS profile name") var profile: String

    public init() {}

    public func validate() throws { try validateProfile(profile) }

    public func run() throws {
        printJSON(try rpc("aws-check", params: ["profile": .string(profile)], timeoutSeconds: 60))
    }
}

public struct AWSStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "List the AWS profiles Crow knows and the sessions that wait on one",
        discussion: "Reads what Crow has stored and last heard. It runs no AWS command."
    )

    public init() {}

    public func run() throws { printJSON(try rpc("get-aws-sign-in")) }
}
