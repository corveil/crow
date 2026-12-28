import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

/// The `crow release` verb family (crow#2015, ADR 0046): one record per
/// release, and a recipe for how each repo releases. `crowd` keeps both in
/// Application Support. No verb tags, approves or deploys: the operator does
/// that on the release's card (crow#2018).
public struct Release: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "release",
        abstract: "Plan releases, follow them, and record how each repo releases. Never tags, approves or deploys",
        subcommands: [
            ReleasePlan.self, ReleaseChanges.self, ReleaseHoldCommand.self, ReleaseAsk.self, ReleaseClear.self,
            ReleaseOrder.self, ReleaseAddRead.self, ReleaseNoteCommand.self, ReleaseRollbackCommand.self, ReleaseWatchCommand.self, ReleaseList.self,
            ReleaseShow.self, ReleaseURLs.self, ReleaseRecipeCommand.self,
        ]
    )

    public init() {}
}

/// A plan asks `origin` and GitHub, which can each take a minute.
private let planTimeoutSeconds = 300

/// `--release owner/name@version`, on every verb about one release.
struct ReleaseOption: ParsableArguments {
    @Option(name: .long, help: "The release: owner/name@version, e.g. acme/api@v0.6.0")
    var release: String

    func validate() throws {
        _ = try id()
    }

    func id() throws -> ReleaseID {
        do { return try ReleaseID(release) } catch let error as ReleaseError { throw ValidationError(error.description) }
    }
}

public struct ReleasePlan: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "plan",
        abstract: "Record a release: pin its commit and list the changes since the last tag",
        discussion: """
        Nothing is tagged. Run it again to list the changes again: the holds, \
        questions and order stay, and so does the pinned commit unless \
        --commit names another one and you pass --move. A start you chose with \
        --since stays until you pass another. A version origin already has a \
        tag for is refused. From then on Crow looks for the tag on GitHub and \
        follows what it starts: see `crow release show`.
        """
    )

    @OptionGroup var target: ReleaseOption
    @Option(name: .long, help: "What to ship: a SHA, or a tag or branch of origin (default: origin's default branch)")
    var commit: String?
    @Option(name: .long, help: "Where the changes start: a SHA, or a tag or branch of origin (default: the last tag)")
    var since: String?
    @Flag(name: .long, help: "Pin an existing plan to another commit")
    var move = false
    @Option(name: .long, help: "The session that works on it (default for a new plan: $CROW_SESSION_ID)")
    var session: String?
    @Option(name: .long, help: "The release's page on claude.ai")
    var page: String?
    @Option(name: .long, help: "A read-only check this release needs that isn't in the recipe, in words or as the command. Repeatable. Crow only lists it")
    var read: [String] = []
    @Option(name: .long, help: "Hours in which it must not be tagged, in this Mac's time: 22:00-06:00, or with days 'fri 16:00-24:00'. Repeatable. 'none' ends them")
    var noTag: [String] = []

    public init() {}

    public func validate() throws {
        for check in read { try validateReleaseText(check, flag: "--read") }
        if noTag != ["none"] {
            for hours in noTag {
                do { _ = try ReleaseNoTagHours.Window(hours) } catch let error as ReleaseError { throw ValidationError(error.description) }
            }
        }
        if let session { try validateUUID(session, label: "session") }
        if let page {
            do { _ = try PageRegistry.validatedURL(page) } catch let error as PageRegistryError {
                throw ValidationError(error.errorDescription ?? "invalid URL")
            }
        }
    }

    public func run() throws {
        let result = try rpc(
            "release-plan", params: params(environment: ProcessInfo.processInfo.environment),
            timeoutSeconds: planTimeoutSeconds)
        warnReleaseWarnings(result)
        printJSON(result)
    }

    func params(environment: [String: String]) -> [String: JSONValue] {
        var params = releaseParams(["release": target.release, "commit": commit, "since": since, "page": page],
                                   environment: environment)
        if let session { params["session"] = .string(session) }
        if move { params["move"] = .bool(true) }
        if !read.isEmpty { params["reads"] = .array(read.map(JSONValue.string)) }
        if !noTag.isEmpty { params["no_tag"] = .array(noTag.map(JSONValue.string)) }
        return params
    }
}

public struct ReleaseChanges: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "changes",
        abstract: "List what a release of a repo would ship, and record nothing",
        discussion: "The last tag is the nearest v* tag of origin before the commit. For other tag names, pass --since."
    )

    @Option(name: .long, help: "The repo: owner/name")
    var repo: String
    @Option(name: .long, help: "The end of the range: a SHA, or a tag or branch of origin (default: origin's default branch)")
    var commit: String?
    @Option(name: .long, help: "The start of the range: a SHA, or a tag or branch of origin (default: the last tag)")
    var since: String?

    public init() {}

    public func validate() throws { try validateReleaseRepo(repo) }

    public func run() throws {
        let result = try rpc(
            "release-changes", params: releaseParams(["repo": repo, "commit": commit, "since": since]),
            timeoutSeconds: planTimeoutSeconds)
        warnReleaseWarnings(result)
        printJSON(result)
    }
}

public struct ReleaseHoldCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "hold",
        abstract: "Say a release must not be tagged, and why",
        discussion: """
        A hold blocks the whole release, also when it names one change: a \
        pinned commit can't leave a change out. End it with `crow release clear`.
        """
    )

    @OptionGroup var target: ReleaseOption
    @Option(name: .long, help: "Why it must wait")
    var reason: String
    @Option(name: .long, help: "The change it is about: a pull request (123 or #123) or a commit in the list")
    var change: String?

    public init() {}

    public func validate() throws { try validateReleaseText(reason, flag: "--reason") }

    public func run() throws {
        printJSON(try rpc("release-hold", params: releaseParams(
            ["release": target.release, "reason": reason, "change": change],
            environment: ProcessInfo.processInfo.environment)))
    }
}

public struct ReleaseAsk: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "ask",
        abstract: "Record a question that blocks a release until it is answered",
        discussion: "Answer it with `crow release clear --id q1 --note \"<answer>\"`."
    )

    @OptionGroup var target: ReleaseOption
    @Option(name: .long, help: "The question")
    var question: String
    @Option(name: .long, help: "The change it is about: a pull request (123 or #123) or a commit in the list")
    var change: String?

    public init() {}

    public func validate() throws { try validateReleaseText(question, flag: "--question") }

    public func run() throws {
        printJSON(try rpc("release-ask", params: releaseParams(
            ["release": target.release, "question": question, "change": change],
            environment: ProcessInfo.processInfo.environment)))
    }
}

public struct ReleaseClear: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "End a hold, or answer a question",
        discussion: "It stays in the record, with when it ended and the note."
    )

    @OptionGroup var target: ReleaseOption
    @Option(name: .long, help: "The hold or question, e.g. h1 or q1, as `crow release show` lists them")
    var id: String
    @Option(name: .long, help: "Why the hold ended, or the answer. A question needs one")
    var note: String?

    public init() {}

    public func validate() throws {
        guard let kind = id.first, "hq".contains(kind), Int(id.dropFirst()) != nil else {
            throw ValidationError("--id must be a hold or a question, such as h1 or q1, not '\(id)'")
        }
        if let note { try validateReleaseText(note, flag: "--note") }
        if kind == "q", note == nil { throw ValidationError("\(id) is a question: pass its answer with --note") }
    }

    public func run() throws {
        printJSON(try rpc("release-clear", params: releaseParams(
            ["release": target.release, "id": id, "note": note], environment: ProcessInfo.processInfo.environment)))
    }
}

public struct ReleaseOrder: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "order",
        abstract: "Make a release wait until another one is live",
        discussion: "Both must be planned. A circle is refused."
    )

    @OptionGroup var target: ReleaseOption
    @Option(name: .long, help: "The release that must be live first: owner/name@version")
    var after: String
    @Flag(name: .long, help: "Stop waiting for it")
    var remove = false

    public init() {}

    public func validate() throws {
        let other: ReleaseID
        do { other = try ReleaseID(after) } catch let error as ReleaseError { throw ValidationError(error.description) }
        guard try other != target.id() else { throw ValidationError("a release can't wait for itself") }
    }

    public func run() throws {
        var params = releaseParams(["release": target.release, "after": after])
        if remove { params["remove"] = .bool(true) }
        printJSON(try rpc("release-order", params: params))
    }
}

public struct ReleaseAddRead: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "add-read",
        abstract: "Note a read-only check a planned release turned out to need",
        discussion: """
        Crow only lists it, marked as added after the plan. It runs none of \
        them. Checks known in time go in the plan: `crow release plan --read`.
        """
    )

    @OptionGroup var target: ReleaseOption
    @Option(name: .long, help: "The check, in words or as the command")
    var check: String

    public init() {}

    public func validate() throws { try validateReleaseText(check, flag: "--check") }

    public func run() throws {
        printJSON(try rpc("release-read-add", params: releaseParams(
            ["release": target.release, "check": check], environment: ProcessInfo.processInfo.environment)))
    }
}

public struct ReleaseNoteCommand: ParsableCommand {
    /// Each kind, and the results it takes. `crowd` checks them again.
    static let results: [String: [String]] = [
        "risk": [], "check": ["passed", "failed"], "baseline": ["taken", "missing"],
        "test": ["open", "passed", "failed", "skipped"], "finding": ["open", "filed"], "object": ["left", "cleaned"],
        "later": ["open", "passed", "failed", "skipped", "not_needed"],
    ]
    static let kinds = "risk, check, baseline, test, later, finding or object"
    static let effects = ["none", "writes", "spends", "reaches_people"]

    public static let configuration = CommandConfiguration(
        commandName: "note",
        abstract: "Note a risky change, a check, a baseline, a test, a check for later, a finding or a test object, for the release's card",
        discussion: """
        The card in the release's session shows them. Crow runs none of them, \
        and starts a session only for a later check. \
        The same kind and name again replaces the note. A check counts only for \
        the commit the release was pinned to when you noted it. A plan reads \
        Ready to tag once it has a passed check for its commit, none that \
        failed or is still to repeat from another commit, no missing baseline, and nothing that blocks it.

        risk      --name is a change (#123, 123 or a SHA), --note says why
        check     --result passed or failed
        baseline  --result taken or missing
        test      --result open, passed, failed or skipped
        later     --result open, passed, failed, skipped or not_needed: a check that waits for a date
        finding   --result open or filed: what the tests turned up
        object    --result left or cleaned: what a test made in production, with how to clean it up in --note

        While the trial release.approvals is on, say what a test does when you \
        list it, with --does and one --effect for each thing it does. \
        `--effect none` is for a test that only reads. The operator approves \
        those words, and changed words need a new approval. A result leaves both as they are.

        List a check that has to wait, such as "no new errors after a day", \
        as later: --when deploy+1d is one day after the version was live, \
        --test names the test whose approval covers it, and --note says what to \
        look at. With the trial on, Crow starts a session when it is due and \
        covered. With --by person it asks the operator. A result other than \
        passed needs a --note: the evidence, or why it isn't checked.

        Give a test that needs AWS the same name in `crow aws wait --step`, so \
        the card can tell it from the tests that can run without it.
        """
    )

    @OptionGroup var target: ReleaseOption
    @Option(name: .long, help: "What it is: risk, check, baseline, test, later, finding or object")
    var kind: String
    @Option(name: .long, help: "The change, or what was checked, measured, tested, found or left")
    var name: String
    @Option(name: .long, help: "How it went. What it can be depends on the kind")
    var result: String?
    @Option(name: .long, help: "Why the change is risky, or a few words more")
    var note: String?
    @Option(name: .long, help: "What a test does besides reading: writes, spends or reaches_people, or none. Repeatable")
    var effect: [String] = []
    @Option(name: .long, help: "What a test does, in words, for the operator to approve")
    var does: String?
    @Option(name: .long, help: "When a later check is due: deploy+1d to deploy+99d, days after the version is live")
    var when: String?
    @Option(name: .long, help: "The --name of the test a later check belongs to: its approval covers the check")
    var test: String?
    @Option(name: .long, help: "Who does a later check: session (the default) or person")
    var by: String?
    @Flag(name: .long, help: "Take the note away")
    var remove = false

    public init() {}

    public func validate() throws {
        guard let results = Self.results[kind] else { throw ValidationError("--kind must be \(Self.kinds)") }
        try validateReleaseText(name, flag: "--name")
        if let note { try validateReleaseText(note, flag: "--note") }
        if let does { try validateReleaseText(does, flag: "--does") }
        guard kind == "test" || (effect.isEmpty && does == nil) else { throw ValidationError("--effect and --does go with --kind test only") }
        guard effect.allSatisfy(Self.effects.contains), !effect.contains("none") || effect.count == 1 else {
            throw ValidationError("--effect must be writes, spends or reaches_people, or none alone")
        }
        let timed = when != nil || test != nil || by != nil
        guard !timed || (kind == "later" && (remove || result == "open")) else {
            throw ValidationError("--when, --test and --by go with --kind later --result open only")
        }
        if let when, when.wholeMatch(of: /deploy\+[1-9][0-9]?d/) == nil { throw ValidationError("--when must be deploy+1d to deploy+99d") }
        if let test { try validateReleaseText(test, flag: "--test") }
        if let by, !["session", "person"].contains(by) { throw ValidationError("--by must be session or person") }
        if remove {
            guard result == nil, note == nil, effect.isEmpty, does == nil, !timed else { throw ValidationError("--remove goes with --kind and --name only") }
            return
        }
        if results.isEmpty {
            guard result == nil else { throw ValidationError("a \(kind) has no --result") }
            guard note != nil else { throw ValidationError("say why it is risky with --note") }
        } else {
            guard let result, results.contains(result) else {
                throw ValidationError("--result of a \(kind) must be \(results.joined(separator: " or "))")
            }
            guard kind != "later" || ["open", "passed"].contains(result) || note != nil else {
                throw ValidationError("say \(result == "failed" ? "what shows that it failed" : "why it isn't checked") with --note")
            }
        }
    }

    public func run() throws {
        var params = releaseParams(
            ["release": target.release, "kind": kind, "name": name, "result": result, "note": note, "does": does,
             "when": when, "test": test, "by": by],
            environment: ProcessInfo.processInfo.environment)
        if !effect.isEmpty { params["effects"] = .array(effect.map(JSONValue.string)) }
        if remove { params["remove"] = .bool(true) }
        printJSON(try rpc("release-note", params: params))
    }
}

public struct ReleaseRollbackCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "rollback",
        abstract: "Write down the commands that roll a release back, or how running them went. Runs nothing",
        discussion: """
        The card shows the exact commands, and the operator approves those \
        words. Run them only once rollback.approval in `crow release show` \
        names an approval: those commands, in that order, once. Other commands \
        end the approval, and need a new one. Then say how it went with \
        --result. Until then no other release of the repo or its lane is tagged.

        It needs the trial release.approvals.
        """
    )

    @OptionGroup var target: ReleaseOption
    @Option(name: .long, help: "A command, as it will be run, on one line. Repeatable, in order")
    var command: [String] = []
    @Option(name: .long, help: "How running them went: done or failed")
    var result: String?
    @Option(name: .long, help: "What the commands do, or what happened")
    var note: String?
    @Flag(name: .long, help: "Take the commands away")
    var remove = false

    public init() {}

    public func validate() throws {
        guard [!command.isEmpty, result != nil, remove].count(where: { $0 }) == 1 else {
            throw ValidationError("pass --command, --result or --remove, and one of them alone")
        }
        for command in command { try validateReleaseText(command, flag: "--command") }
        if let note { try validateReleaseText(note, flag: "--note") }
        if let result, !["done", "failed"].contains(result) { throw ValidationError("--result must be done or failed") }
        if remove, note != nil { throw ValidationError("--remove takes no --note") }
    }

    public func run() throws {
        printJSON(try rpc("release-rollback", params: params(environment: ProcessInfo.processInfo.environment)))
    }

    func params(environment: [String: String]) -> [String: JSONValue] {
        var params = releaseParams(["release": target.release, "result": result, "note": note], environment: environment)
        if !command.isEmpty { params["commands"] = .array(command.map(JSONValue.string)) }
        if remove { params["remove"] = .bool(true) }
        return params
    }
}

public struct ReleaseWatchCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "watch",
        abstract: "Look at a release on GitHub now, and go on following it",
        discussion: """
        Crow follows a planned release by itself. Use this for an answer right \
        now, or to follow one again that Crow stopped looking at, such as a \
        failed run someone re-ran days later. It only reads.
        """
    )

    @OptionGroup var target: ReleaseOption

    public init() {}

    public func run() throws {
        let result = try rpc(
            "release-watch", params: releaseParams(["release": target.release]), timeoutSeconds: planTimeoutSeconds)
        warnReleaseWarnings(result)
        printJSON(result)
    }
}

public struct ReleaseURLs: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "urls",
        abstract: "List the version URLs in the recipes, and which of them Crow may read",
        discussion: "Only the operator allows one, in the web UI: Settings → Integrations → Releases."
    )

    @Option(name: .long, help: "Only this repo: owner/name")
    var repo: String?

    public init() {}

    public func validate() throws { if let repo { try validateReleaseRepo(repo) } }

    public func run() throws {
        printJSON(try rpc("release-urls", params: releaseParams(["repo": repo])))
    }
}

public struct ReleaseList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the releases, newest first",
        discussion: """
        blockers says what stands between each one and its tag. unreadable \
        lists the records and recipes whose file is damaged, and where it is.
        """
    )

    @Option(name: .long, help: "Only this repo: owner/name")
    var repo: String?

    public init() {}

    public func validate() throws { if let repo { try validateReleaseRepo(repo) } }

    public func run() throws {
        printJSON(try rpc("release-list", params: releaseParams(["repo": repo])))
    }
}

public struct ReleaseShow: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one release's whole record",
        discussion: """
        watch.state says where it is: planned, tagged_elsewhere, tagged, \
        running, failed_before_deploy, deploy_failed, live, \
        live_with_failed_check, published, published_with_failed_check, \
        publish_failed, nothing_to_deploy or cant_tell. watch.detail says it in \
        words, watch.history has each change with its time, and watch.red_jobs \
        lists the jobs that ended red. watching is false once Crow stopped looking.
        """
    )

    @OptionGroup var target: ReleaseOption

    public init() {}

    public func run() throws {
        printJSON(try rpc("release-get", params: releaseParams(["release": target.release])))
    }
}

// MARK: - Recipes

public struct ReleaseRecipeCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "recipe",
        abstract: "Read and write how a repo releases",
        subcommands: [ReleaseRecipeSet.self, ReleaseRecipeShow.self]
    )

    public init() {}
}

public struct ReleaseRecipeSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Save a repo's recipe as a draft",
        discussion: """
        The format is in docs/releases.md. A recipe holds three kinds of check: \
        github_job, version_url and release_files. Anything else is refused \
        with a reason, a shell command included. A changed recipe is a new \
        version and a draft until the operator approves it. The same recipe \
        again changes nothing.
        """
    )

    @Option(name: .long, help: "The repo: owner/name")
    var repo: String
    @Option(name: .long, help: "The recipe, a JSON file, or - for stdin")
    var file: String

    public init() {}

    public func validate() throws {
        try validateReleaseRepo(repo)
        if file != "-" { _ = try resolvedReadableFilePath(file) }
    }

    public func run() throws {
        let data = file == "-"
            ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: try resolvedReadableFilePath(file)))
        var params = releaseParams(["repo": repo], environment: ProcessInfo.processInfo.environment)
        params["recipe"] = try Self.recipe(data)
        let result = try rpc("release-recipe-set", params: params)
        warnReleaseWarnings(result)
        printJSON(result)
    }

    static func recipe(_ data: Data) throws -> JSONValue {
        do {
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw ValidationError("the recipe isn't valid JSON")
        }
    }
}

public struct ReleaseRecipeShow: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show a repo's recipe, and whether it is a draft",
        discussion: "lane_shared_with lists the other repos whose recipe names the same lane."
    )

    @Option(name: .long, help: "The repo: owner/name")
    var repo: String
    @Option(name: .long, help: "An earlier version, by number (default: the newest)")
    var recipeVersion: Int?

    public init() {}

    public func validate() throws { try validateReleaseRepo(repo) }

    public func run() throws {
        var params = releaseParams(["repo": repo])
        if let recipeVersion { params["recipe_version"] = .int(recipeVersion) }
        printJSON(try rpc("release-recipe-get", params: params))
    }
}

// MARK: - Helpers

/// The values that are set, plus the session the command runs in as
/// `from_session`, for a write that records it.
func releaseParams(_ values: [String: String?], environment: [String: String] = [:]) -> [String: JSONValue] {
    var params = values.compactMapValues { $0.map(JSONValue.string) }
    if let session = environment["CROW_SESSION_ID"], UUID(uuidString: session) != nil {
        params["from_session"] = .string(session)
    }
    return params
}

private func warnReleaseWarnings(_ result: [String: JSONValue]) {
    for warning in result["warnings"]?.arrayValue?.compactMap(\.stringValue) ?? [] { warn(warning) }
}

private func validateReleaseRepo(_ repo: String) throws {
    do { _ = try ReleaseID.validatedRepo(repo) } catch let error as ReleaseError {
        throw ValidationError(error.description)
    }
}

private func validateReleaseText(_ text: String, flag: String) throws {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ValidationError("\(flag) must not be blank")
    }
}
