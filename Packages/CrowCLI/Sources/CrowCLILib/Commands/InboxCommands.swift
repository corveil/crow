import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// MARK: - crow inbox

extension InboxDismissKind: @retroactive ExpressibleByArgument {}

public struct InboxCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "inbox",
        abstract: "Put away Inbox cards that have nothing to answer",
        discussion: """
        The Inbox lists every session that needs you, and a few things that \
        are no session. This is for those. Set a session aside with crow \
        snooze-session, and decline a second PR with crow pr-offer dismiss.
        """,
        subcommands: [InboxDismiss.self]
    )

    public init() {}
}

public struct InboxDismiss: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "dismiss",
        abstract: "Dismiss a merge alert, a failing job or an unreadable release from the Inbox",
        discussion: """
        Hides what the card says now, in every browser. It comes back only for \
        something new: another alert on the repo, a job that succeeded and then \
        kept failing again, or another reason the record can't be read. \
        Dismissing fixes nothing: the Scorecard still shows the alert and the \
        job still runs. dismissed is false when there is no such card.
        """
    )

    @Option(name: .long, help: "What the card is about: merge_alert, failing_job or release") var kind: InboxDismissKind
    @Option(name: .long, help: "Which one: the repo (owner/name), the job's UUID or the release's id") var id: String

    public init() {}

    public func validate() throws {
        if kind == .failingJob { try validateUUID(id, label: "job UUID") }
        if id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ValidationError("--id must not be empty.") }
    }

    func params() -> [String: JSONValue] {
        ["kind": .string(kind.rawValue), "id": .string(id.trimmingCharacters(in: .whitespacesAndNewlines))]
    }

    public func run() throws { printJSON(try rpc("inbox-dismiss", params: params())) }
}
