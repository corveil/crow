import CrowClaude
import CrowCore
import CrowPersistence
import Foundation
import Testing
@testable import CrowEngine

/// crow#2089: the commits a Manager makes name it in a `Crow-Session` trailer,
/// in any repo, so Crow's authorship check knows its PR. Real `git` in a temp
/// folder, with no user or system config (ADR 0012).
@Suite("A Manager's commits carry its Crow-Session trailer (crow#2089)")
final class ManagerCommitTrailerTests {
    let root: String
    let session = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode)

    init() throws {
        // A space and an apostrophe: the script's path goes through two quotings.
        root = StartWorkCloneScan.realPath(FileManager.default.temporaryDirectory.path)
            + "/crow-2089 o'brien \(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    var script: String { "\(root)/store/\(ManagerCommitTrailer.fileName)" }

    /// Config-based hooks came with git 2.54.
    static let gitRunsConfigHooks: Bool = {
        let version = (try? run(["git", "--version"], cwd: "/", env: [:]).out) ?? ""
        let parts = version.split(separator: " ").dropFirst(2).first?.split(separator: ".").compactMap { Int($0) } ?? []
        guard parts.count >= 2 else { return false }
        return (parts[0], parts[1]) >= (2, 54)
    }()

    @discardableResult
    static func run(_ args: [String], cwd: String, env: [String: String]) throws -> (status: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": cwd,
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Crow Test", "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Crow Test", "GIT_COMMITTER_EMAIL": "test@example.com",
        ].merging(env) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// What the Manager's agent process has.
    func environment(base: [String: String] = [:]) -> [String: String] {
        ManagerCommitTrailer.environment(for: session, enabled: true, scriptPath: script, base: base)
            .merging(["CROW_SESSION_ID": session.id.uuidString]) { mine, _ in mine }
    }

    func repo(_ name: String = "repo") throws -> String {
        let path = "\(root)/\(name)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        #expect(try Self.run(["git", "init", "-q", "-b", "main"], cwd: path, env: [:]).status == 0)
        return path
    }

    /// Commit in `cwd` and return the whole message.
    func commit(_ message: String = "Add x", in cwd: String, env: [String: String]) throws -> String {
        let made = try Self.run(["git", "commit", "-q", "--allow-empty", "-m", message], cwd: cwd, env: env)
        #expect(made.status == 0, "\(made.out)")
        return try Self.run(["git", "log", "-1", "--format=%B"], cwd: cwd, env: [:]).out
    }

    var trailer: String { "Crow-Session: \(session.id.uuidString)" }
    func trailers(in message: String) -> Int { message.components(separatedBy: "Crow-Session: ").count - 1 }

    // MARK: - git

    /// Also in a worktree Crow has never seen, and beside the repo's own hook.
    @Test(.enabled(if: gitRunsConfigHooks)) func aCommitInAnyRepoOrWorktreeCarriesIt() throws {
        let env = environment()
        let main = try repo()
        #expect(try commit(in: main, env: env).contains(trailer))

        let hook = "\(main)/.git/hooks/prepare-commit-msg"
        try FileManager.default.createDirectory(atPath: "\(main)/.git/hooks", withIntermediateDirectories: true)
        try "#!/bin/sh\necho 'From-The-Repo: yes' >> \"$1\"\n".write(toFile: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        let worktree = "\(root)/plain worktree"
        #expect(try Self.run(["git", "worktree", "add", "-q", worktree, "-b", "fix"], cwd: main, env: env).status == 0)
        let message = try commit(in: worktree, env: env)
        #expect(message.contains(trailer))
        #expect(message.contains("From-The-Repo: yes"))
        // The very check the merge makes.
        #expect(IssueTracker.extractCrowSessionUUIDs(from: message).contains(session.id))
        // An operator's shell has no such environment, so no trailer.
        #expect(try trailers(in: commit("By hand", in: main, env: [:])) == 0)
    }

    @Test(.enabled(if: gitRunsConfigHooks)) func itIsAddedOnceAndAWrittenOneStays() throws {
        let main = try repo()
        let env = environment()
        let other = UUID().uuidString
        let written = try commit("Add x\n\nCrow-Session: \(other)", in: main, env: env)
        #expect(trailers(in: written) == 1 && written.contains(other))
        _ = try commit(in: main, env: env)
        let amended = try Self.run(["git", "commit", "-q", "--amend", "--no-edit", "--allow-empty"], cwd: main, env: env)
        #expect(amended.status == 0)
        #expect(try trailers(in: Self.run(["git", "log", "-1", "--format=%B"], cwd: main, env: [:]).out) == 1)
    }

    enum Replay: String, CaseIterable, Sendable {
        case rebase, rebaseApply, rebaseConflict, reword, cherryPick, cherryPickRange, cherryPickConflict
        case cherryPickConflictCommit, reuseMessage
    }

    /// Commits someone else wrote stay theirs when the Manager moves them, so a
    /// PR they wrote doesn't become Crow's to merge. In both ref formats:
    /// `CHERRY_PICK_HEAD` is a file in one of them only.
    @Test(.enabled(if: gitRunsConfigHooks), arguments: Replay.allCases, ["files", "reftable"])
    func aReplayedCommitKeepsItsMessage(replay: Replay, refs: String) throws {
        let main = "\(root)/repo"
        try FileManager.default.createDirectory(atPath: main, withIntermediateDirectories: true)
        let env = environment().merging(["GIT_EDITOR": "true"]) { _, new in new }
        @discardableResult
        func git(_ args: [String], as env: [String: String], fails: Bool = false) throws -> String {
            let done = try Self.run(["git"] + args, cwd: main, env: env)
            #expect((done.status != 0) == fails, "git \(args.joined(separator: " ")): \(done.out)")
            return done.out
        }
        func write(_ text: String, _ file: String) throws {
            try text.write(toFile: "\(main)/\(file)", atomically: true, encoding: .utf8)
        }
        func human(_ message: String, _ file: String) throws {
            try write(message, file)
            try git(["add", "."], as: [:])
            try git(["commit", "-q", "-m", message], as: ["GIT_AUTHOR_NAME": "Human"])
        }
        try git(["init", "-q", "--ref-format=\(refs)", "-b", "main"], as: [:])
        try human("Base", "shared")
        try git(["checkout", "-q", "-b", "theirs"], as: [:])
        try human("Theirs 1", "one")
        try human("Theirs 2", "shared")
        try git(["checkout", "-q", "main"], as: [:])
        try human("Main moves", "other")
        let conflicts: [Replay] = [.rebaseConflict, .cherryPickConflict, .cherryPickConflictCommit]
        if conflicts.contains(replay) { try human("Main conflicts", "shared") }
        func resolve() throws {
            try write("resolved", "shared")
            try git(["add", "shared"], as: env)
        }

        switch replay {
        case .rebase: try git(["rebase", "-q", "main", "theirs"], as: env)
        case .rebaseApply: try git(["rebase", "-q", "--apply", "main", "theirs"], as: env)
        case .rebaseConflict:
            try git(["rebase", "main", "theirs"], as: env, fails: true)
            try resolve()
            try git(["rebase", "--continue"], as: env)
        case .reword:
            try git(["checkout", "-q", "theirs"], as: env)
            try git(
                ["rebase", "-q", "-i", "main"],
                as: env.merging(["GIT_SEQUENCE_EDITOR": "sed -i.bak s/^pick/reword/"]) { _, new in new })
        case .cherryPick: try git(["cherry-pick", "theirs~1"], as: env)
        case .cherryPickRange: try git(["cherry-pick", "main~1..theirs"], as: env)
        case .cherryPickConflict:
            try git(["cherry-pick", "theirs"], as: env, fails: true)
            try resolve()
            try git(["cherry-pick", "--continue"], as: env)
        case .cherryPickConflictCommit:
            try git(["cherry-pick", "theirs"], as: env, fails: true)
            try resolve()
            try git(["commit", "-q", "--no-edit"], as: env)
        case .reuseMessage:
            try resolve()
            try git(["commit", "-q", "-C", "theirs"], as: env)
        }
        let log = try git(["log", "--format=%an: %B"], as: [:])
        #expect(log.contains("Human: Theirs"), "it was replayed")
        #expect(!log.contains("Crow-Session") && !log.contains("Co-Authored-By"), "\(log)")
        #expect(IssueTracker.extractCrowSessionUUIDs(from: log).isEmpty)

        // What the Manager writes itself next has the trailer again.
        #expect(try commit("Mine", in: main, env: env).contains(trailer))
        try git(["revert", "--no-edit", "HEAD~1"], as: env)
        #expect(try trailers(in: git(["log", "-1", "--format=%B"], as: [:])) == 1, "a revert is a new commit")
        // And keeps it, once, when its own commits are replayed.
        try git(["rebase", "-q", "--force-rebase", "HEAD~2"], as: env)
        #expect(try trailers(in: git(["log", "-2", "--format=%B"], as: [:])) == 2)
    }

    /// A worktree that belongs to a session is that session's.
    @Test(.enabled(if: gitRunsConfigHooks)) func aSessionsOwnWorktreeIsLeftToItsHook() throws {
        let main = try repo()
        try UUID().uuidString.write(toFile: "\(main)/.git/CROW_SESSION_ID", atomically: true, encoding: .utf8)
        #expect(try trailers(in: commit(in: main, env: environment())) == 0)
    }

    /// A script that is gone, or that fails, never stops a commit.
    @Test(.enabled(if: gitRunsConfigHooks)) func aBrokenScriptNeverBlocksACommit() throws {
        let main = try repo()
        let env = environment()
        try "exit 1\n".write(toFile: script, atomically: true, encoding: .utf8)
        #expect(try trailers(in: commit(in: main, env: env)) == 0)
        try FileManager.default.removeItem(atPath: script)
        #expect(try trailers(in: commit(in: main, env: env)) == 0)
    }

    /// Settings already passed to git this way stay in force.
    @Test func whatIsAlreadyPassedToGitIsKept() throws {
        let key = ManagerCommitTrailer.environmentKey
        let env = environment(base: [key: "'user.name=Kept'"])
        let main = try repo()
        #expect(try Self.run(["git", "config", "user.name"], cwd: main, env: env).out == "Kept\n")
        let command = try Self.run(["git", "config", "hook.\(ManagerCommitTrailer.hookName).command"], cwd: main, env: env)
        #expect(command.status == 0 && command.out.contains(ManagerCommitTrailer.fileName))
        // Not twice, when crowd itself was started from a Manager.
        #expect(ManagerCommitTrailer.environment(for: session, enabled: true, scriptPath: script, base: env) == [:])
    }

    // MARK: - The script

    /// It is the worktree hook with two passages replaced. If that hook is
    /// reworded, a replacement that no longer matches fails here.
    @Test func theScriptIsTheWorktreeHookWithTheManagersLookup() throws {
        let script = ManagerCommitTrailer.script
        #expect(WorktreeSessionSettings.commitHookBody.contains(ManagerCommitTrailer.worktreeSessionLookup))
        #expect(script.contains(ManagerCommitTrailer.managerSessionLookup))
        #expect(!script.contains(ManagerCommitTrailer.worktreeSessionLookup))
        #expect(script.contains("Written by Crow. Do not edit"))
        #expect(!script.contains("sibling worktrees"))
        #expect(script.hasPrefix("#!/bin/sh\n"))
    }

    /// The same on a git that has no config-based hooks: run as git would.
    @Test func theScriptRunByHand() throws {
        #expect(ManagerCommitTrailer.ensureScript(at: script))
        let main = try repo()
        func message(_ text: String, _ args: [String] = [], env: [String: String]) throws -> String {
            let file = "\(root)/MSG"
            try text.write(toFile: file, atomically: true, encoding: .utf8)
            #expect(try Self.run(["sh", script, file] + args, cwd: main, env: env).status == 0)
            return try String(contentsOfFile: file, encoding: .utf8)
        }
        let env = ["CROW_SESSION_ID": session.id.uuidString]
        #expect(try message("Add x\n", env: env).contains(trailer))
        #expect(try message("Add x\n", env: [:]) == "Add x\n", "no session, no trailer")
        #expect(try message("Add x\n", env: ["CROW_SESSION_ID": "  "]) == "Add x\n")
        #expect(try message("# only a template\n", env: env) == "# only a template\n")
        #expect(try message("Merge\n", ["merge"], env: env) == "Merge\n")
        #expect(try message("Theirs\n", ["commit", "abc1234"], env: env) == "Theirs\n")
        #expect(try message("Amended\n", ["commit", "HEAD"], env: env).contains(trailer))
    }

    // MARK: - Who gets it

    @Test func onlyAManagerAndOnlyWhileTrailersAreOn() {
        for kind in [SessionKind.work, .review, .job] {
            #expect(ManagerCommitTrailer.environment(
                for: Session(name: "s", kind: kind), enabled: true, scriptPath: script, base: [:]) == [:])
        }
        #expect(ManagerCommitTrailer.environment(for: session, enabled: false, scriptPath: script, base: [:]) == [:])
        #expect(ManagerCommitTrailer.environment(for: nil, enabled: true, scriptPath: script, base: [:]) == [:])
        #expect(!FileManager.default.fileExists(atPath: script), "nothing written for nobody")
        // Where the script can't be written, git is told nothing.
        #expect(ManagerCommitTrailer.environment(
            for: session, enabled: true, scriptPath: "/dev/null/x/\(ManagerCommitTrailer.fileName)", base: [:]) == [:])
    }

    /// The agent's pane has it, on tmux and on the SDK runtime; the operator's
    /// Shell tab doesn't. The switch is read at each launch.
    @Test @MainActor func bothRuntimesPassItToTheAgentOnly() throws {
        let devRoot = "\(root)/dev"
        try ConfigStore.saveConfig(AppConfig(workspaces: []), devRoot: devRoot)
        let state = AppState()
        let work = Session(name: "w", kind: .work, agentKind: .claudeCode)
        state.sessions = [session, work]
        let service = SessionService(
            store: JSONStore(directory: URL(fileURLWithPath: "\(root)/store")), appState: state)
        service.managerDevRoot = { devRoot }
        let key = ManagerCommitTrailer.environmentKey
        let agent = SessionTerminal(sessionID: session.id, name: "Manager 2", cwd: root, command: "claude")
        let shell = SessionTerminal(sessionID: session.id, name: "Shell", cwd: root)
        let worker = SessionTerminal(sessionID: work.id, name: "Claude", cwd: root, isManaged: true)
        func sdk(_ session: Session) -> String? {
            AgentRuntimeEnvironment.build(
                session: session, sessionService: service, telemetryPort: nil, base: [:],
                home: root, readFile: { _ in nil })[key]
        }
        let pane = service.terminalEnv(agent, session: session)
        #expect(pane[key]?.contains(ManagerCommitTrailer.hookName) == true)
        #expect(pane["CROW_SESSION_ID"] == session.id.uuidString, "the hook reads it")
        #expect(service.terminalEnv(shell, session: session)[key] == nil)
        #expect(service.terminalEnv(worker, session: work)[key] == nil)
        #expect(sdk(session)?.contains(ManagerCommitTrailer.hookName) == true)
        #expect(sdk(work) == nil)
        #expect(FileManager.default.fileExists(atPath: script))

        var off = AppConfig(workspaces: [])
        off.attributionTrailers = false
        try ConfigStore.saveConfig(off, devRoot: devRoot)
        #expect(service.terminalEnv(agent, session: session)[key] == nil)
        #expect(sdk(session) == nil)
    }

    // MARK: - Claude's settings file

    private var settingsPath: String { "\(root)/.claude/settings.local.json" }

    private func settings() throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(atPath: "\(root)/.claude", withIntermediateDirectories: true)
        try text.write(toFile: settingsPath, atomically: true, encoding: .utf8)
    }

    private func commitAttribution() throws -> String? {
        (try settings()["attribution"] as? [String: Any])?["commit"] as? String
    }

    @Test func aClaudeManagersSettingsCarryItAndLoseItWhenTurnedOff() throws {
        try write(#"{"permissions":{"allow":["Bash(ls:*)"]},"attribution":{"pr":"mine"}}"#)
        ManagerCommitTrailer.writeSettings(for: session, dirPath: root, enabled: true)
        #expect(try commitAttribution()?.contains(trailer) == true)
        #expect(try settings()["permissions"] != nil)
        let mode = try FileManager.default.attributesOfItem(atPath: settingsPath)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let before = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
        ManagerCommitTrailer.writeSettings(for: session, dirPath: root, enabled: true)
        #expect(try Data(contentsOf: URL(fileURLWithPath: settingsPath)) == before)

        ManagerCommitTrailer.writeSettings(for: session, dirPath: root, enabled: false)
        #expect(try commitAttribution() == nil)
        #expect((try settings()["attribution"] as? [String: Any])?["pr"] as? String == "mine")
    }

    @Test func whatTheOperatorWroteAndWhatCantBeReadStay() throws {
        for text in [
            #"{"attribution":{"commit":"By me"}}"#, #"{"attribution":{"commit":""}}"#, #"{"attribution":"odd"}"#,
            "{ not json", "[1]",
        ] {
            for enabled in [true, false] {
                try write(text)
                ManagerCommitTrailer.writeSettings(for: session, dirPath: root, enabled: enabled)
                #expect(try String(contentsOfFile: settingsPath, encoding: .utf8) == text)
            }
        }
    }

    /// Another agent reads no `attribution`, and takes back its own from when it
    /// ran Claude, not another Manager's in the same folder.
    @Test func aManagerOnAnotherAgentWritesNone() throws {
        var codex = session
        codex.agentKind = .codex
        ManagerCommitTrailer.writeSettings(for: codex, dirPath: root, enabled: true)
        #expect(!FileManager.default.fileExists(atPath: settingsPath))
        ManagerCommitTrailer.writeSettings(for: session, dirPath: root, enabled: true)
        let other = Session(name: "Manager 3", kind: .manager, agentKind: .codex)
        ManagerCommitTrailer.writeSettings(for: other, dirPath: root, enabled: true)
        #expect(try commitAttribution()?.contains(trailer) == true)
        ManagerCommitTrailer.writeSettings(for: codex, dirPath: root, enabled: true)
        #expect(try commitAttribution() == nil)
    }
}
