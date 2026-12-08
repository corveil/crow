import ArgumentParser
import CrowIPC
import Foundation

/// Parent command for scheduled-job management: `crow job <subcommand>`.
///
/// Jobs are timed prompt-sets scoped to a repo (the Jobs sidebar feature).
/// Every subcommand goes through the running app's RPC socket so mutations hit
/// the app's live in-memory config — the scheduler and the Settings UI pick
/// them up immediately, with no app restart.
public struct Job: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "job",
        abstract: "Manage scheduled jobs",
        subcommands: [
            JobList.self,
            JobGet.self,
            JobAdd.self,
            JobEdit.self,
            JobEnable.self,
            JobDisable.self,
            JobRun.self,
            JobDelete.self,
            JobDuplicate.self,
            JobShare.self,
            JobUnshare.self,
            JobSharedRepo.self,
        ]
    )

    public init() {}
}

public struct JobList: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List all jobs")

    public init() {}

    public func run() throws {
        let result = try rpc("job-list")
        printJSON(result)
    }
}

public struct JobGet: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "get", abstract: "Show one job's full details")

    @Option(name: .long, help: "Job UUID") var id: String

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
    }

    public func run() throws {
        let result = try rpc("job-get", params: ["job_id": .string(id)])
        printJSON(result)
    }
}

public struct JobAdd: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Create a job",
        discussion: """
        Prompts are sent in order: every --prompt first, then the contents of \
        every --prompt-file. Exactly one schedule is required: --interval-seconds \
        or --daily-at HH:MM (optionally restricted with --weekdays). --shared \
        publishes the job to the shared jobs repo (`crow job shared-repo set`) \
        instead of this machine's config: every machine that uses the repo sees \
        it, and one of them fires it per period.
        """
    )

    @Option(name: .long, help: "Job name (must be unique)") var name: String
    @Option(name: .long, help: "Workspace name (folder under the dev root)") var workspace: String
    @Option(name: .long, help: "Repository slug (owner/repo)") var repo: String
    @Option(name: .long, parsing: .singleValue, help: "Prompt text (repeatable; sent in order)")
    var prompt: [String] = []
    @Option(name: .customLong("prompt-file"), parsing: .singleValue,
            help: "Read a prompt from a file; '-' reads stdin (repeatable)")
    var promptFile: [String] = []
    @Option(name: .customLong("interval-seconds"), help: "Run every N seconds")
    var intervalSeconds: Int?
    @Option(name: .customLong("daily-at"), help: "Run daily at HH:MM (24-hour, local time)")
    var dailyAt: String?
    @Option(name: .long, help: "Comma-separated weekdays for --daily-at (sun,mon,… or 1-7); omit for every day")
    var weekdays: String?
    @Flag(name: .long, help: "Create the job disabled") var disabled: Bool = false
    @Flag(name: .long, help: "Publish to the shared jobs repo; one machine fires it per period")
    var shared: Bool = false
    @Option(name: .customLong("time-zone"),
            help: "IANA time zone for --daily-at, e.g. America/New_York (shared jobs default to this machine's)")
    var timeZone: String?

    public init() {}

    public func validate() throws {
        try validateJobName(name)
        if let timeZone { try validateTimeZone(timeZone) }
        try validateRepoSlug(repo)
        guard try JobScheduleArgs.scheduleJSON(
            intervalSeconds: intervalSeconds, dailyAt: dailyAt, weekdays: weekdays
        ) != nil else {
            throw ValidationError("A schedule is required: --interval-seconds or --daily-at.")
        }
        guard !prompt.isEmpty || !promptFile.isEmpty else {
            throw ValidationError("At least one --prompt or --prompt-file is required.")
        }
        guard promptFile.filter({ $0 == "-" }).count <= 1 else {
            throw ValidationError("At most one --prompt-file may read from stdin ('-').")
        }
    }

    public func run() throws {
        let schedule = try JobScheduleArgs.scheduleJSON(
            intervalSeconds: intervalSeconds, dailyAt: dailyAt, weekdays: weekdays
        )!
        let prompts = try prompt + promptFile.map(JobScheduleArgs.readPromptText)
        let result = try rpc("job-add", params: [
            "name": .string(name),
            "workspace": .string(workspace),
            "repo": .string(repo),
            "prompts": .array(prompts.map { .string($0) }),
            "schedule": schedule,
            "enabled": .bool(!disabled),
        ].merging(sharedParams) { $1 }, timeoutSeconds: 90)
        printJSON(result)
    }

    private var sharedParams: [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if shared { params["shared"] = .bool(true) }
        if let timeZone { params["time_zone"] = .string(timeZone) }
        return params
    }
}

public struct JobEdit: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "edit",
        abstract: "Update fields on an existing job",
        discussion: """
        Only the provided flags change; everything else keeps its value. Any \
        --prompt/--prompt-file replaces the job's whole prompt list, and any \
        schedule flag replaces the whole schedule — so changing --weekdays \
        requires restating --daily-at. Use enable/disable to toggle the \
        enabled flag. Editing a shared job publishes the change for every \
        machine; use share/unshare to move a job in or out of the shared repo.
        """
    )

    @Option(name: .long, help: "Job UUID") var id: String
    @Option(name: .long, help: "New job name (must be unique)") var name: String?
    @Option(name: .long, help: "New workspace name") var workspace: String?
    @Option(name: .long, help: "New repository slug (owner/repo)") var repo: String?
    @Option(name: .long, parsing: .singleValue, help: "Replacement prompt text (repeatable; replaces all prompts)")
    var prompt: [String] = []
    @Option(name: .customLong("prompt-file"), parsing: .singleValue,
            help: "Read a replacement prompt from a file; '-' reads stdin (repeatable)")
    var promptFile: [String] = []
    @Option(name: .customLong("interval-seconds"), help: "Run every N seconds")
    var intervalSeconds: Int?
    @Option(name: .customLong("daily-at"), help: "Run daily at HH:MM (24-hour, local time)")
    var dailyAt: String?
    @Option(name: .long, help: "Comma-separated weekdays for --daily-at (sun,mon,… or 1-7); omit for every day")
    var weekdays: String?
    @Option(name: .customLong("time-zone"), help: "IANA time zone the schedule is read in, e.g. America/New_York")
    var timeZone: String?

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
        if let name { try validateJobName(name) }
        if let timeZone { try validateTimeZone(timeZone) }
        if let repo { try validateRepoSlug(repo) }
        _ = try JobScheduleArgs.scheduleJSON(
            intervalSeconds: intervalSeconds, dailyAt: dailyAt, weekdays: weekdays
        )
        guard name != nil || workspace != nil || repo != nil
            || !prompt.isEmpty || !promptFile.isEmpty
            || intervalSeconds != nil || dailyAt != nil || timeZone != nil else {
            throw ValidationError("Nothing to edit — provide at least one field flag.")
        }
        guard promptFile.filter({ $0 == "-" }).count <= 1 else {
            throw ValidationError("At most one --prompt-file may read from stdin ('-').")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["job_id": .string(id)]
        if let name { params["name"] = .string(name) }
        if let workspace { params["workspace"] = .string(workspace) }
        if let repo { params["repo"] = .string(repo) }
        if !prompt.isEmpty || !promptFile.isEmpty {
            let prompts = try prompt + promptFile.map(JobScheduleArgs.readPromptText)
            params["prompts"] = .array(prompts.map { .string($0) })
        }
        if let schedule = try JobScheduleArgs.scheduleJSON(
            intervalSeconds: intervalSeconds, dailyAt: dailyAt, weekdays: weekdays
        ) {
            params["schedule"] = schedule
        }
        if let timeZone { params["time_zone"] = .string(timeZone) }
        let result = try rpc("job-edit", params: params, timeoutSeconds: 90)
        printJSON(result)
    }
}

public struct JobEnable: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "enable", abstract: "Enable a job")

    @Option(name: .long, help: "Job UUID") var id: String

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
    }

    public func run() throws {
        let result = try rpc("job-enable", params: ["job_id": .string(id)], timeoutSeconds: 90)
        printJSON(result)
    }
}

public struct JobDisable: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "disable", abstract: "Disable a job")

    @Option(name: .long, help: "Job UUID") var id: String

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
    }

    public func run() throws {
        let result = try rpc("job-disable", params: ["job_id": .string(id)], timeoutSeconds: 90)
        printJSON(result)
    }
}

public struct JobRun: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run a job now, regardless of its schedule or enabled flag",
        discussion: """
        Returns the launched session and terminal ids. The run continues in the \
        app even if the CLI times out waiting (e.g. while a repo is cloned on \
        demand).
        """
    )

    @Option(name: .long, help: "Job UUID") var id: String

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
    }

    public func run() throws {
        // Launching can clone a repo on demand — allow well past the default 30s.
        let result = try rpc("job-run", params: ["job_id": .string(id)], timeoutSeconds: 120)
        printJSON(result)
    }
}

public struct JobDelete: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a job")

    @Option(name: .long, help: "Job UUID") var id: String

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
    }

    public func run() throws {
        let result = try rpc("job-delete", params: ["job_id": .string(id)], timeoutSeconds: 90)
        printJSON(result)
    }
}

public struct JobDuplicate: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "duplicate",
        abstract: "Duplicate a job (the copy starts disabled with a unique name)"
    )

    @Option(name: .long, help: "Job UUID") var id: String

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
    }

    public func run() throws {
        let result = try rpc("job-duplicate", params: ["job_id": .string(id)], timeoutSeconds: 90)
        printJSON(result)
    }
}

// MARK: - Shared jobs (CROW-1607, ADR 0036)

public struct JobShare: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "share",
        abstract: "Move a local job into the shared jobs repo",
        discussion: """
        The job leaves this machine's config and is published to the shared \
        jobs repo, so every machine that uses the repo sees it and one of them \
        fires it per period. Its schedule is read in --time-zone, else its own \
        zone, else this machine's. If it already ran here in the current period, \
        that period counts as run.
        """
    )

    @Option(name: .long, help: "Job UUID") var id: String
    @Option(name: .customLong("time-zone"), help: "IANA time zone for the schedule, e.g. America/New_York")
    var timeZone: String?

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
        if let timeZone { try validateTimeZone(timeZone) }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["job_id": .string(id)]
        if let timeZone { params["time_zone"] = .string(timeZone) }
        let result = try rpc("job-share", params: params, timeoutSeconds: 90)
        printJSON(result)
    }
}

public struct JobUnshare: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "unshare",
        abstract: "Take a shared job out of the shared jobs repo and keep it on this machine",
        discussion: """
        Every other machine stops seeing the job on its next refresh. Here it \
        becomes a local job again, and its last shared run counts as its last run.
        """
    )

    @Option(name: .long, help: "Job UUID") var id: String

    public init() {}

    public func validate() throws {
        try validateUUID(id, label: "job UUID")
    }

    public func run() throws {
        let result = try rpc("job-unshare", params: ["job_id": .string(id)], timeoutSeconds: 90)
        printJSON(result)
    }
}

public struct JobSharedRepo: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "shared-repo",
        abstract: "Show or set the repo that holds shared jobs",
        subcommands: [JobSharedRepoGet.self, JobSharedRepoSet.self, JobSharedRepoClear.self]
    )

    public init() {}
}

public struct JobSharedRepoGet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Show the shared jobs repo, where it's cloned, and the last fetch"
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("job-shared-repo-get"))
    }
}

public struct JobSharedRepoSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Use a repo for shared jobs",
        discussion: """
        Every operator sets the same repo. Crow keeps shared jobs in its \
        refs/crow/* refs, never in a branch, and pushes with this machine's git \
        credentials, so each operator needs push access. The repo must be \
        cloned at {devRoot}/<workspace>/<repo name>.
        """
    )

    @Option(name: .long, help: "Workspace whose folder holds the clone") var workspace: String
    @Option(name: .long, help: "Repository slug (owner/repo)") var repo: String

    public init() {}

    public func validate() throws {
        try validateRepoSlug(repo)
    }

    public func run() throws {
        let result = try rpc("job-shared-repo-set", params: [
            "workspace": .string(workspace),
            "repo": .string(repo),
        ], timeoutSeconds: 90)
        printJSON(result)
    }
}

public struct JobSharedRepoClear: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Stop taking part in shared jobs on this machine",
        discussion: """
        Shared jobs stop showing and firing here. Nothing in the shared repo \
        changes, so other machines keep running them.
        """
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("job-shared-repo-set", params: ["clear": .bool(true)]))
    }
}

func validateTimeZone(_ identifier: String) throws {
    guard TimeZone(identifier: identifier) != nil else {
        throw ValidationError("Unknown time zone '\(identifier)'. Use an IANA name such as America/New_York.")
    }
}
