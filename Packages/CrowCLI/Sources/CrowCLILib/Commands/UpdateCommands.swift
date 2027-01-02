import ArgumentParser
import CrowIPC
import CrowUpdate
import Foundation

// MARK: - crow update

/// `crow update` — a newer Crow with a trial start, and the way back (ADR 0056).
public struct Update: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Update this machine's Crow with a trial start, or go back to the build before",
        discussion: """
        crowd builds the new version while it keeps working, copies its state, \
        and starts the new build on trial. A build that doesn't start, can't \
        read the state or doesn't answer is taken back by itself, with the \
        state as it was. Sessions keep running through all of it. \
        crow machines builds shows your other machines.
        """,
        subcommands: [UpdateStatus.self, UpdateStart.self, UpdateRollback.self]
    )

    public init() {}
}

public struct UpdateStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the running build, the one before it, and the last update",
        discussion: """
        Prints {running, can_update, cannot_update_reason, can_roll_back, \
        cannot_roll_back_reason, previous, last, log, log_line}. last is the \
        last update or rollback: {id, kind, automatic, phase, from, to, reason, \
        notes, started_at, updated_at}, or null. Its phase goes through \
        building, stopping, snapshotting, preparing (a rollback), trial and \
        watching (passed; a crash or a hang in the next 10 minutes still goes \
        back by itself), to done, failed (nothing was changed) or rolled_back. \
        automatic means that Crow went back by itself after the trial. notes \
        says what a rollback couldn't keep. log_line is the build's last line \
        of output while it builds.
        """
    )

    public init() {}

    public func run() throws { printJSON(try rpc("update-get")) }
}

public struct UpdateStart: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Build the newest Crow here, try it, and keep it if it works",
        discussion: """
        Builds the newest main in a clone of Crow's own, which takes minutes, \
        so this returns at once with crow update status's answer and the \
        update's id. --wait follows it to the end and exits 1 when Crow didn't \
        end up on the new build. The clone you built Crow from isn't touched, \
        and building there again by hand puts that build back in charge.

        --commit takes another commit of main, not one older than this Crow: \
        for that there is crow update rollback. --build tries a build you made \
        yourself: the folder with crowd, crow and their bundles, such as \
        .build/debug. A Crow app from a release can't be updated this way.

        Only for this machine, and only from it.
        """
    )

    @Option(name: .long, help: "A commit of main to update to, by its hash (default: the newest)")
    var commit: String?

    @Option(name: .long, help: "A folder with a finished build to try, instead of building")
    var build: String?

    @Flag(name: .long, help: "Wait until the new build is kept or taken back")
    var wait = false

    public init() {}

    public func validate() throws {
        if commit != nil, build != nil { throw ValidationError("Give --commit or --build, not both.") }
    }

    func params(in directory: String = FileManager.default.currentDirectoryPath) -> [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if let commit { params["commit"] = .string(commit) }
        if let build {
            let path = (build as NSString).expandingTildeInPath
            params["build"] = .string(URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
                .standardizedFileURL.path)
        }
        return params
    }

    public func run() throws {
        try UpdateFollower.finish(try rpc("update-start", params: params()), wait: wait)
    }
}

public struct UpdateRollback: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "rollback",
        abstract: "Go back to the build before the last update",
        discussion: """
        Needs no network and no build. What happened since the update is kept: \
        only what the newer build changed in Crow's files so that it could read \
        them is taken back. Where the older build can't read a file that way, \
        it gets the copy from the update plus the sessions, workspaces and jobs \
        added since, and notes in crow update status says so. The older build \
        gets a trial too, and the newer one comes back if it fails.

        It works with crowd down: Crow then goes back when you next start it. \
        One build is kept to go back to, so after a rollback there is none.
        """
    )

    @Flag(name: .long, help: "Wait until the older build runs")
    var wait = false

    public init() {}

    public func run() throws {
        do {
            let result = try rpcTellingNoAnswer(
                socketSend: { try SocketClient().send(method: "update-rollback") },
                httpSend: { try HTTPJSONRPCClient().send(method: "update-rollback") },
                shouldFallback: { HTTPJSONRPCClient.shouldFallback() })
            try UpdateFollower.finish(result, wait: wait)
        } catch is RPCNoAnswerError {
            let sha = try Self.leaveForNextStart(in: .live)
            warn("crowd doesn't answer. Crow goes back to \(sha) when it starts: start it now (restart it if it hangs).")
        }
    }

    /// Writes the rollback down for the next start. Returns where it goes.
    static func leaveForNextStart(in folder: UpdateFolder) throws -> String {
        do {
            if let record = folder.record(), !record.phase.isFinal, record.phase != .watching {
                throw UpdateError("An update is under way (\(record.phase.rawValue)). Crow finishes it, or takes it back, when it starts.")
            }
            let record = try folder.rollbackRecord()
            try folder.save(record)
            return record.to?.sha ?? "the build before"
        } catch let error as UpdateError {
            throw ValidationError(error.message)
        }
    }
}

/// Follows an update while crowd goes down and comes back.
enum UpdateFollower {
    enum Step: Equatable {
        case going(String)
        case succeeded
        case failed(String)
    }

    /// What `update-get` says about the update `id`.
    static func step(_ status: [String: JSONValue], id: String) -> Step {
        guard let last = status["last"]?.objectValue, let phase = last["phase"]?.stringValue else {
            return .failed("The update's record is gone.")
        }
        let reason = last["reason"]?.stringValue ?? "Crow didn't say why."
        // Crow went back by itself, in an update of its own.
        guard last["id"]?.stringValue == id else { return .failed(reason) }
        switch phase {
        case "watching", "done": return .succeeded
        case "failed", "rolled_back": return .failed(reason)
        default: return .going(phase)
        }
    }

    static func finish(
        _ started: [String: JSONValue], wait: Bool, silence: TimeInterval = 900, interval: TimeInterval = 2,
        ask: () throws -> [String: JSONValue] = { try rpc("update-get") }
    ) throws {
        guard wait, let id = started["id"]?.stringValue else { return printJSON(started) }
        var last = started, shown = "", heard = Date()
        while true {
            switch step(last, id: id) {
            case .going(let phase):
                if phase != shown { warn(phase) }
                shown = phase
            case .succeeded:
                return printJSON(last)
            case .failed(let reason):
                printJSON(last)
                warn(reason)
                throw ExitCode(1)
            }
            Thread.sleep(forTimeInterval: interval)
            // No answer is what a handover looks like.
            if let answer = try? ask() {
                (last, heard) = (answer, Date())
            } else if Date().timeIntervalSince(heard) > silence {
                throw ValidationError("crowd hasn't answered for \(Int(silence / 60)) minutes.")
            }
        }
    }
}
