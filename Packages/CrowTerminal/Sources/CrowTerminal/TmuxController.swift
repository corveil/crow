import CrowCore
import Foundation

/// Thin wrapper around the `tmux` CLI.
///
/// Owns the (binary, socket, session-name) tuple and exposes typed methods
/// for the subset of tmux commands the production code actually uses.
/// Every public method shells out via `Process` — there is no long-lived
/// connection here. For paste-buffer staging, `loadBufferFromStdin` writes
/// payload bytes through a pipe to avoid ARG_MAX-derived `command too long`
/// errors that bite `send-keys -l` for >10KB strings (Phase 3 §3 finding).
///
/// Each `run(...)` invocation has a configurable timeout. The default is
/// 2 seconds — enough for any normal tmux command (typical CLI overhead is
/// ~70ms p95, see spike Phase 2a §2). Exceeding the timeout SIGTERMs the
/// child and throws `.timedOut`; callers wire that into a watchdog flow
/// that offers the user "Restart tmux server" (spec §10.1).
///
/// All methods block the calling thread until the spawned tmux process exits
/// and its output is drained (both bounded — see `run`).
public struct TmuxController: Sendable {
    public let tmuxBinary: String
    public let socketPath: String
    public let sessionName: String

    /// Default per-call timeout. 2s is well above the p95 (~74ms in the
    /// spike) and matches the watchdog threshold in spec §10.1.
    public static let defaultTimeout: TimeInterval = 2.0

    /// Grace for the post-exit pipe drain.
    ///
    /// Deliberately **not** derived from `timeout`: that bounds the *child*,
    /// this bounds a drain whose child has already exited, so every remaining
    /// byte is already sitting in a ≤64 KB kernel pipe buffer. The only thing
    /// this budget must absorb is GCD worker bring-up under contention. Tying it
    /// to `timeout` would hand `capturePane` a pointless 10s stall — on the
    /// MainActor — for microseconds of actual work.
    public static let drainGrace: TimeInterval = 0.25

    public init(tmuxBinary: String, socketPath: String, sessionName: String) {
        self.tmuxBinary = tmuxBinary
        self.socketPath = socketPath
        self.sessionName = sessionName
    }

    // MARK: - Generic invocation

    /// Run `tmux -S <socket> <args...>`. Returns stdout on exit-0,
    /// throws on non-zero exit with stdout/stderr captured. Throws
    /// `TmuxError.timedOut` if the child doesn't exit within `timeout`.
    ///
    /// Stdout/stderr are drained on background threads **while** waiting for
    /// the child. Reading only after the child exits deadlocks once output
    /// exceeds the ~64 KB pipe buffer — `capture-pane -pe -S -N` for a rich
    /// TUI pane routinely does, which made CROW-606 web-terminal replay
    /// silently no-op (`try?` swallowed the timeout).
    ///
    /// Both waits are bounded. The drain in particular gets `drainGrace` rather
    /// than running unbounded: EOF needs *every* copy of the pipe's write end to
    /// close, and a process that inherited one at spawn time can hold it open
    /// long after the tmux child is reaped (CROW-874).
    @discardableResult
    public func run(_ args: [String], timeout: TimeInterval = TmuxController.defaultTimeout) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxBinary)
        p.arguments = ["-S", socketPath] + args
        let stdout = Pipe()
        let stderr = Pipe()
        p.standardOutput = stdout
        p.standardError = stderr
        // Arm the termination signal BEFORE run() (see makeTerminationSignal, #653).
        let done = makeTerminationSignal(for: p)
        try p.run()

        // Drain both pipes concurrently so a large capture can't fill the OS
        // pipe buffer and stall tmux before it exits.
        let stdoutBox = PipeBox()
        let stderrBox = PipeBox()
        let group = DispatchGroup()
        drain(stdout.fileHandleForReading, into: stdoutBox, group: group)
        drain(stderr.fileHandleForReading, into: stderrBox, group: group)
        let watchdog = ProcessWatchdog(p, done: done, timeout: timeout)
        done.wait()
        watchdog.cancel()
        let drainIncomplete = group.wait(timeout: .now() + Self.drainGrace) == .timedOut

        let outString = String(data: stdoutBox.snapshot(), encoding: .utf8) ?? ""
        let errString = String(data: stderrBox.snapshot(), encoding: .utf8) ?? ""

        if watchdog.didFire {
            throw TmuxError.timedOut(args: args, after: timeout)
        }
        if drainIncomplete {
            // NOT an error: `done.wait()` returned, so the child exited and
            // wrote everything it will ever write — and because the readers are
            // incremental, we already hold those bytes. Only the EOF notice is
            // missing. Throwing here would be actively harmful: `.timedOut`
            // drives TmuxBackend.onUnresponsive, which offers the user "Restart
            // tmux server" — destroying their terminals over our own fd hygiene.
            CrowLog.info(
                "[TmuxController] pipe drain hit \(Self.drainGrace)s without EOF for "
                    + "`tmux \(args.joined(separator: " "))` (status \(p.terminationStatus)); "
                    + "another process inherited the pipe. Continuing with the captured output.")
        }
        guard p.terminationStatus == 0 else {
            throw TmuxError.cliFailed(
                args: args,
                status: p.terminationStatus,
                stdout: outString,
                stderr: errString
            )
        }
        return outString
    }

    /// Discards stdout; captures stderr in a temp file so `cliFailed` still
    /// carries tmux's message. Used for `new-session -d` when a pipe reader
    /// would stay blocked for the tmux server's lifetime (CROW-645) — a file
    /// fd does not wait on EOF. The capture file is unlinked after exit while
    /// tmux may still hold the fd; the inode stays writable until the server
    /// closes it. Thrown errors have empty `stdout`; `stderr` is populated from
    /// the temp capture on non-zero exit.
    private func runDiscardingOutput(
        _ args: [String],
        timeout: TimeInterval = TmuxController.defaultTimeout
    ) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxBinary)
        p.arguments = ["-S", socketPath] + args
        guard let nullOut = FileHandle(forWritingAtPath: "/dev/null") else {
            throw TmuxError.cliFailed(args: args, status: -1, stdout: "", stderr: "cannot open /dev/null")
        }
        p.standardOutput = nullOut
        let errURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-tmux-\(UUID().uuidString).err")
        defer { try? FileManager.default.removeItem(at: errURL) }
        FileManager.default.createFile(
            atPath: errURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        guard let errFH = FileHandle(forWritingAtPath: errURL.path) else {
            throw TmuxError.cliFailed(args: args, status: -1, stdout: "", stderr: "cannot create stderr capture file")
        }
        p.standardError = errFH
        let done = makeTerminationSignal(for: p)
        try p.run()
        let watchdog = ProcessWatchdog(p, done: done, timeout: timeout)
        done.wait()
        watchdog.cancel()
        try? errFH.close()
        let errString = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
        if watchdog.didFire {
            throw TmuxError.timedOut(args: args, after: timeout)
        }
        guard p.terminationStatus == 0 else {
            throw TmuxError.cliFailed(args: args, status: p.terminationStatus, stdout: "", stderr: errString)
        }
    }

    // MARK: - Server / session lifecycle

    public func killServer() {
        _ = try? run(["kill-server"])
    }

    /// `tmux new-session -d -s <name>` with optional config file (`-f`)
    /// and per-session env overrides (`-e KEY=VAL`).
    public func newSessionDetached(
        configPath: String? = nil,
        env: [String: String] = [:],
        command: String? = nil
    ) throws {
        var args: [String] = []
        if let configPath { args.append(contentsOf: ["-f", configPath]) }
        // Note: -f is a SERVER option, not a new-session option, so it
        // must come before "new-session" via the run() prepend. We pass
        // it through args here; run() will assemble correctly because
        // run() prepends `-S socket` only.
        args.append(contentsOf: ["new-session", "-d", "-s", sessionName])
        for (k, v) in env { args.append(contentsOf: ["-e", "\(k)=\(v)"]) }
        if let command { args.append(contentsOf: ["--", command]) }
        try runDiscardingOutput(args)
    }

    public func hasSession() -> Bool {
        ((try? run(["has-session", "-t", sessionName])) != nil)
    }

    public func listWindowIndices() throws -> [Int] {
        let out = try run(["list-windows", "-t", sessionName, "-F", "#{window_index}"])
        return out.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// List each window's index and the command currently running in its
    /// active pane (`#{window_index}` + `#{pane_current_command}`). Used by the
    /// orphan-window reaper to distinguish a window running an agent from a
    /// bare login shell (#408).
    public func listWindowCommands() throws -> [(index: Int, command: String)] {
        let out = try run(["list-windows", "-t", sessionName,
                           "-F", "#{window_index}\t#{pane_current_command}"])
        return out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let idx = Int(parts[0].trimmingCharacters(in: .whitespaces)) else {
                return nil
            }
            return (idx, parts[1].trimmingCharacters(in: .whitespaces))
        }
    }

    /// Like `listWindowCommands` but also returns each window's (pinned) name, so
    /// the reconciler can positively identify agent windows and guard Managers by
    /// name without relying on the pane's foreground command (CROW-581).
    public func listWindows() throws -> [(index: Int, name: String, command: String)] {
        let out = try run(["list-windows", "-t", sessionName,
                           "-F", "#{window_index}\t#{window_name}\t#{pane_current_command}"])
        return out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let idx = Int(parts[0].trimmingCharacters(in: .whitespaces)) else {
                return nil
            }
            return (idx,
                    parts[1].trimmingCharacters(in: .whitespaces),
                    parts[2].trimmingCharacters(in: .whitespaces))
        }
    }

    /// Per-window scrollback health: each window's index plus the three facts
    /// that determine whether scroll-up can show the full transcript —
    /// `#{history_limit}` (the frozen-at-birth scrollback cap), `#{alternate_on}`
    /// (whether the active pane is CURRENTLY in the alternate buffer, which has
    /// NO scrollback), and `#{alternate-screen}` (whether this window is
    /// CONFIGURED to honor the alternate screen at all).
    ///
    /// Windows created before the current `crow-tmux.conf` are stuck at
    /// `history_limit=5000 alternate_on=1` and tmux cannot resize/undo either in
    /// place, so this is how Crow detects the degraded windows that need a
    /// recreate (CROW-804).
    ///
    /// The `alternate-screen` OPTION is what separates "degraded" from "working
    /// as designed" under the hybrid scroll model (ADR-0013): agent-TUI windows
    /// deliberately run with it `on`, so `alternate_on=1` there is expected
    /// rather than broken. It is a window OPTION, not a pane variable, but tmux
    /// resolves options in format strings, so one `list-windows` read serves
    /// both the health check and the agent-surface classification. (Verified on
    /// tmux 3.6a: a real option renders `0`/`1`, an unknown one renders empty.)
    ///
    /// `tag` is the window's `@crow_terminal_id` (empty when untagged), so a
    /// caller can map a window to the terminal that owns it from this same
    /// read (CROW-1539).
    public func listWindowScrollback() throws
        -> [(index: Int, historyLimit: Int, alternateOn: Bool, alternateScreenEnabled: Bool, tag: String)] {
        let out = try run(["list-windows", "-t", sessionName,
                           "-F", "#{window_index}\t#{history_limit}\t#{alternate_on}\t#{alternate-screen}\t#{\(Self.terminalTagOption)}"])
        return out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count >= 4,
                  let idx = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let limit = Int(parts[1].trimmingCharacters(in: .whitespaces)) else {
                return nil
            }
            // tmux renders boolean flags AND boolean options as "1"/"0".
            let alt = parts[2].trimmingCharacters(in: .whitespaces) == "1"
            let altOption = parts[3].trimmingCharacters(in: .whitespaces) == "1"
            let tag = parts.count > 4 ? parts[4].trimmingCharacters(in: .whitespaces) : ""
            return (idx, limit, alt, altOption, tag)
        }
    }

    // MARK: - Window identity (CROW-1539)

    /// Window user option every Crow terminal window is tagged with. Its value
    /// is the owning terminal's UUID. tmux reuses window *indices*, so an index
    /// says nothing about whose window it is; this tag does.
    public static let terminalTagOption = "@crow_terminal_id"

    /// Every cockpit window's index, stable `#{window_id}` (`@N`), owner tag
    /// (empty when untagged) and foreground command, from one `list-windows`.
    /// This is what `TmuxBackend`'s resolver checks a binding against.
    public func listWindowIdentities() throws -> [TmuxLiveWindow] {
        let out = try run(["list-windows", "-t", sessionName,
                           "-F", "#{window_index}\t#{window_id}\t#{\(Self.terminalTagOption)}\t#{pane_current_command}"])
        return Self.parseWindowIdentities(out)
    }

    /// Pure parser for `listWindowIdentities`, split out for unit tests.
    static func parseWindowIdentities(_ out: String) -> [TmuxLiveWindow] {
        out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count >= 2,
                  let idx = Int(parts[0].trimmingCharacters(in: .whitespaces)) else { return nil }
            let windowID = parts[1].trimmingCharacters(in: .whitespaces)
            guard windowID.hasPrefix("@") else { return nil }
            let tag = parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespaces) : ""
            let command = parts.count > 3 ? parts[3].trimmingCharacters(in: .whitespaces) : ""
            return TmuxLiveWindow(index: idx, windowID: windowID, tag: tag, command: command)
        }
    }

    /// Every cockpit window with the facts the pre-tag migration checks
    /// (CROW-1565): id, owner tag, the active pane's pid, start command, start
    /// directory and current path. `pane_start_path` (tmux ≥ 3.3, which Crow
    /// requires) is the `-c` directory the window was created in and never
    /// moves; `pane_current_path` follows whatever runs in the foreground and
    /// is read for the leftover log only. It goes last so a path containing a
    /// tab still parses.
    func listWindowOrigins() throws -> [TmuxWindowOrigin] {
        let format = "#{window_index}\t#{window_id}\t#{\(Self.terminalTagOption)}\t#{pane_pid}"
            + "\t#{pane_start_command}\t#{pane_start_path}\t#{pane_current_path}"
        return Self.parseWindowOrigins(try run(["list-windows", "-t", sessionName, "-F", format]))
    }

    /// Pure parser for `listWindowOrigins`, split out for unit tests.
    static func parseWindowOrigins(_ out: String) -> [TmuxWindowOrigin] {
        out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 6, omittingEmptySubsequences: false)
                .map(String.init)
            guard parts.count == 7,
                  let idx = Int(parts[0].trimmingCharacters(in: .whitespaces)) else { return nil }
            let windowID = parts[1].trimmingCharacters(in: .whitespaces)
            guard windowID.hasPrefix("@") else { return nil }
            return TmuxWindowOrigin(
                index: idx,
                windowID: windowID,
                tag: parts[2].trimmingCharacters(in: .whitespaces),
                panePID: Int32(parts[3].trimmingCharacters(in: .whitespaces)),
                startCommand: parts[4],
                startPath: parts[5],
                currentPath: parts[6])
        }
    }

    /// `<session>:@N`. A window id is global to the server, but qualifying it
    /// with the cockpit session keeps `select-window` from switching a
    /// browser's grouped `crowd-web-*` view instead of the cockpit.
    public func windowTarget(windowID: String) -> String {
        "\(sessionName):\(windowID)"
    }

    /// Tag `windowID` as owned by `terminalID` (`set-option -w @crow_terminal_id`).
    public func tagWindow(windowID: String, terminalID: UUID) throws {
        try run(["set-option", "-w", "-t", windowTarget(windowID: windowID),
                 Self.terminalTagOption, terminalID.uuidString])
    }

    // MARK: - Windows

    /// `timeout` defaults to the per-call default. Callers spawning a window
    /// while the app is under load (many concurrent hydrations, a contended
    /// main actor) can pass a longer budget so a slow `new-window` doesn't
    /// SIGTERM and leave the terminal window-less (issue #408).
    public func newWindow(
        name: String? = nil,
        cwd: String? = nil,
        env: [String: String] = [:],
        command: String? = nil,
        timeout: TimeInterval = TmuxController.defaultTimeout
    ) throws -> Int {
        try newWindowIdentified(name: name, cwd: cwd, env: env, command: command, timeout: timeout).index
    }

    /// `newWindow`, also returning the window's stable `#{window_id}` (`@N`)
    /// so callers can address it without going through its reusable index
    /// (CROW-1539).
    public func newWindowIdentified(
        name: String? = nil,
        cwd: String? = nil,
        env: [String: String] = [:],
        command: String? = nil,
        timeout: TimeInterval = TmuxController.defaultTimeout
    ) throws -> (index: Int, windowID: String) {
        var args = ["new-window", "-P", "-F", "#{window_index}\t#{window_id}", "-t", sessionName]
        if let name { args.append(contentsOf: ["-n", name]) }
        // -c sets the start-directory for the spawned shell. tmux otherwise
        // uses its OWN working directory (i.e., wherever Crow was launched
        // from) — which would make `claude --continue` in this window pick
        // up a session from the wrong project. Passing -c is mandatory for
        // multi-worktree usage.
        if let cwd, !cwd.isEmpty { args.append(contentsOf: ["-c", cwd]) }
        for (k, v) in env { args.append(contentsOf: ["-e", "\(k)=\(v)"]) }
        if let command { args.append(command) }
        let out = try run(args, timeout: timeout)
        let parts = out.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count == 2, let idx = Int(parts[0]), parts[1].hasPrefix("@") else {
            throw TmuxError.cliFailed(
                args: args,
                status: 0,
                stdout: out,
                stderr: "could not parse window index and id"
            )
        }
        return (idx, String(parts[1]))
    }

    /// Set a tmux WINDOW option on a single window, overriding the global
    /// default from `crow-tmux.conf` for that window only.
    ///
    /// Crow's terminal settings are otherwise all server-global (set once at
    /// startup via `tmux -f crow-tmux.conf`); this is the one place a window
    /// deviates. It exists for the per-surface hybrid scroll model (ADR-0013):
    /// agent-TUI windows get `alternate-screen on` so their full-frame repaints
    /// stay in the alt buffer instead of silting up the shared scrollback, while
    /// plain shell windows keep the global `off` and the unified 50k history.
    public func setWindowOption(index: Int, name: String, value: String) throws {
        try setWindowOption(target: "\(sessionName):\(index)", name: name, value: value)
    }

    /// `setWindowOption` against an explicit target (e.g. `windowTarget(windowID:)`).
    public func setWindowOption(target: String, name: String, value: String) throws {
        try run(["set-window-option", "-t", target, name, value])
    }

    /// Set a tmux SESSION option on this controller's session.
    ///
    /// Used to sandwich `new-window` with a temporary `history-limit` (the
    /// option is frozen at window birth — a subsequent `setw` does not change
    /// `#{history_limit}`). CROW-1008 used this to birth inline agents at 0;
    /// CROW-1010 retracted that clamp, but the primitive stays: the freeze is
    /// still load-bearing for CROW-804 degraded-window detection.
    public func setSessionOption(name: String, value: String) throws {
        try run(["set-option", "-t", sessionName, name, value])
    }

    public func selectWindow(index: Int) throws {
        try selectWindow(target: "\(sessionName):\(index)")
    }

    public func selectWindow(target: String) throws {
        try run(["select-window", "-t", target])
    }

    /// Kill by index. Only for a window the caller has *just* listed (the
    /// orphan reaper); a stored index must go through `TmuxBackend`'s
    /// resolver and `killWindow(target:)` instead (CROW-1539).
    public func killWindow(index: Int) {
        _ = try? run(["kill-window", "-t", "\(sessionName):\(index)"])
    }

    public func killWindow(target: String) {
        _ = try? run(["kill-window", "-t", target])
    }

    // MARK: - Input routing (paste buffer path; see spec §7)

    /// Stage `data` into a named tmux buffer via stdin. Avoids the
    /// ARG_MAX-derived `command too long` error that hits `send-keys -l`
    /// for large payloads (~10KB+ in our measurements).
    ///
    /// Same `timeout` semantics as `run()` — if the child hangs (server
    /// wedged, pipe never drained), the watchdog SIGTERMs it and this
    /// throws `TmuxError.timedOut` rather than blocking the caller. The
    /// payload write itself is covered too: if the watchdog has already
    /// terminated the process, the stdin write will throw EPIPE which
    /// we convert to `.timedOut` for the caller.
    public func loadBufferFromStdin(
        name: String,
        data: Data,
        timeout: TimeInterval = TmuxController.defaultTimeout
    ) throws {
        let args = ["load-buffer", "-b", name, "-"]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxBinary)
        p.arguments = ["-S", socketPath] + args
        let stdin = Pipe()
        let stderr = Pipe()
        p.standardInput = stdin
        p.standardError = stderr
        // Arm the termination signal BEFORE run() (see makeTerminationSignal, #653).
        let done = makeTerminationSignal(for: p)
        try p.run()

        // Drain stderr concurrently rather than lazily on the failure path: a
        // read that only happens after the child exits deadlocks once the output
        // exceeds the pipe buffer. `load-buffer` error text is short, so that
        // was latent rather than live — but it is the same bug as CROW-606.
        let stderrBox = PipeBox()
        let group = DispatchGroup()
        drain(stderr.fileHandleForReading, into: stderrBox, group: group)

        let watchdog = ProcessWatchdog(p, done: done, timeout: timeout)
        do {
            try stdin.fileHandleForWriting.write(contentsOf: data)
            try stdin.fileHandleForWriting.close()
        } catch {
            done.wait()
            watchdog.cancel()
            _ = group.wait(timeout: .now() + Self.drainGrace)
            if watchdog.didFire {
                throw TmuxError.timedOut(args: args, after: timeout)
            }
            throw error
        }

        done.wait()
        watchdog.cancel()
        _ = group.wait(timeout: .now() + Self.drainGrace)

        if watchdog.didFire {
            throw TmuxError.timedOut(args: args, after: timeout)
        }
        guard p.terminationStatus == 0 else {
            throw TmuxError.cliFailed(
                args: args,
                status: p.terminationStatus,
                stdout: "",
                stderr: String(data: stderrBox.snapshot(), encoding: .utf8) ?? ""
            )
        }
    }

    /// `tmux paste-buffer -p -b <name> -t <target>`.
    ///
    /// `-p` is what makes tmux wrap the paste in `\e[200~…\e[201~` — and only
    /// when the pane's application has turned bracketed-paste mode on
    /// (`\e[?2004h`). Agent TUIs (Claude Code, Cursor, Codex) do, so they
    /// receive a multi-line payload as one paste. Without `-p`, tmux sends no
    /// markers and turns every LF into a CR, so the TUI sees typing with
    /// Enter keystrokes in it: Claude Code submitted only the tail of a large
    /// multi-line Chat view message and dropped the rest (#1437). A plain
    /// shell that has bracketed paste on (zsh, bash ≥5.1) now takes a
    /// multi-line paste as one edit buffer instead of running it line by line.
    public func pasteBuffer(name: String, target: String) throws {
        try run(Self.pasteBufferArguments(name: name, target: target))
    }

    /// The argv `pasteBuffer` runs. Split out so a test can pin `-p` (#1437).
    static func pasteBufferArguments(name: String, target: String) -> [String] {
        ["paste-buffer", "-p", "-b", name, "-t", target]
    }

    /// `tmux send-keys -t <target> <keys...>`. Each entry in `keys` is passed
    /// as a separate argument (e.g. "Enter", "C-c"). Used by
    /// `TmuxBackend.sendText` to deliver an Enter *outside* the bracketed-paste
    /// bracket so prompts that end with `\n` are actually submitted (#264).
    public func sendKeys(target: String, keys: [String]) throws {
        try run(["send-keys", "-t", target] + keys)
    }

    /// `tmux send-keys -t <target> -l -- <text>`: types `text` literally, so a
    /// word like `Enter` or `C-c` is never read as a key name. For answering a
    /// TUI text field key by key, where a bracketed paste is not what the
    /// field expects (CROW-1512).
    public func sendLiteral(target: String, text: String) throws {
        try run(Self.sendLiteralArguments(target: target, text: text))
    }

    /// The argv `sendLiteral` runs. Split out so a test can pin `-l --`.
    static func sendLiteralArguments(target: String, text: String) -> [String] {
        ["send-keys", "-t", target, "-l", "--", text]
    }

    public func deleteBuffer(name: String) {
        _ = try? run(["delete-buffer", "-b", name])
    }

    /// `tmux if-shell -F -t <target> '#{pane_in_mode}' 'send-keys -t <target> -X cancel'`.
    ///
    /// `send-keys -X cancel` errors when the pane isn't in a mode, so the
    /// `if-shell` guard keeps this a no-op in the common case. Called before
    /// `paste-buffer` in `TmuxBackend.sendText` so programmatic sends land
    /// even when the user scrolled the pane into copy-mode (#486): tmux's
    /// default `WheelUpPane` enters copy-mode, and `paste-buffer` doesn't
    /// deliver content while the pane is in a mode.
    public func cancelCopyModeIfActive(target: String) throws {
        try run([
            "if-shell", "-F", "-t", target, "#{pane_in_mode}",
            "send-keys -t \(target) -X cancel",
        ])
    }

    // MARK: - Diagnostic

    /// `tmux capture-pane -p [-e] -t <target> -S -<linesBack>`. Returns the
    /// pane contents from `linesBack` lines of history through the current
    /// screen. Used by the readiness timeout diagnostics to show what state the
    /// shell got stuck in (issue #256), and — with `escapes: true` (`-e`, which
    /// keeps SGR/color sequences) — to replay a pane's scrollback into a
    /// reconnecting web terminal (CROW-606).
    public func capturePane(target: String, linesBack: Int = 200, escapes: Bool = false) throws -> String {
        var args = ["capture-pane", "-p"]
        if escapes { args.append("-e") }
        args.append(contentsOf: ["-t", target, "-S", "-\(linesBack)"])
        // Rich TUI panes (Claude/Cursor) with escapes can be hundreds of KB;
        // give the drain room beyond the default 2s CLI budget (CROW-606).
        return try run(args, timeout: max(TmuxController.defaultTimeout, 10.0))
    }

    /// Visible pane only (no `-S` history). A read-only capture that attaches
    /// no PTY, so it cannot SIGWINCH the shared agent window. The current
    /// frame is small, so the default CLI budget is enough.
    public func captureVisiblePane(target: String, escapes: Bool = true) throws -> String {
        var args = ["capture-pane", "-p"]
        if escapes { args.append("-e") }
        args.append(contentsOf: ["-t", target])
        return try run(args, timeout: TmuxController.defaultTimeout)
    }

    /// `tmux display-message -p -t <target> <format>`. Used by the readiness
    /// timeout diagnostics to read `#{pane_pid}` and `#{pane_current_command}`
    /// for the wedged window (issue #256).
    public func displayMessage(target: String, format: String) throws -> String {
        try run(["display-message", "-p", "-t", target, format])
    }

    public static func versionString(tmuxBinary: String) -> String? {
        // Reachable from `captureDiagnostics` on the MainActor, so it needs the
        // same two bounds as `run()`. It previously had neither: no watchdog at
        // all, and a `readDataToEndOfFile()` *after* the exit wait — the >64 KB
        // deadlock the doc on `run()` warns about (CROW-874).
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxBinary)
        p.arguments = ["-V"]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        // Arm the termination signal BEFORE run() (see makeTerminationSignal, #653).
        let done = makeTerminationSignal(for: p)
        guard (try? p.run()) != nil else { return nil }

        let outBox = PipeBox()
        let errBox = PipeBox()
        let group = DispatchGroup()
        drain(out.fileHandleForReading, into: outBox, group: group)
        drain(err.fileHandleForReading, into: errBox, group: group)

        let watchdog = ProcessWatchdog(p, done: done, timeout: defaultTimeout)
        done.wait()
        watchdog.cancel()
        _ = group.wait(timeout: .now() + drainGrace)

        guard !watchdog.didFire, p.terminationStatus == 0 else { return nil }
        return String(data: outBox.snapshot(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Read `handle` into `box` until EOF, on a background queue.
///
/// Uses raw `read(2)` rather than any `FileHandle` read method, and that is
/// load-bearing (CROW-874):
///
/// - `readDataToEndOfFile()` is all-or-nothing — it buffers internally and hands
///   back a `Data` only at EOF, so on a bounded-drain timeout the box would hold
///   **zero** bytes rather than the output the child already wrote.
/// - `read(upToCount:)` reads that many bytes, not *up to* that many: measured
///   on Darwin, it blocks until the full count or EOF, so with a 64 KB request
///   it behaves exactly like `readDataToEndOfFile()` for our purposes.
/// - `availableData` returns after one read, but raises an uncatchable
///   Objective-C exception on read error.
///
/// A single `read(2)` returns as soon as any bytes are available, so once the
/// child has exited every byte it wrote is in the box even when EOF never
/// arrives because some other process inherited the write end.
///
/// The closure retains `handle`, which owns the descriptor — the reader may
/// outlive the call that started it, and closing an fd under a blocked `read(2)`
/// is undefined behavior on Darwin.
private func drain(_ handle: FileHandle, into box: PipeBox, group: DispatchGroup) {
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let fd = handle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, 64 * 1024) }
            if n > 0 {
                box.append(Data(buffer[0..<n]))
                continue
            }
            if n < 0 && errno == EINTR { continue }
            break  // 0 = EOF; < 0 = a real error, nothing more to read.
        }
        group.leave()
    }
}

/// Lock-protected accumulator for a pipe drain.
/// Once the drain wait is bounded, the reader can still be running when the
/// caller snapshots — there is no way to interrupt a blocking read on a pipe fd,
/// and closing the fd out from under it is undefined behavior on Darwin and
/// invites fd-number reuse. So the accessor has to be race-free on its own
/// rather than relying on the wait having guaranteed the writers finished; that
/// guarantee is exactly what bounding the wait gives up.
private final class PipeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// `hasSession()` and `newSessionDetached(...)` already match the protocol
/// requirements — this conformance is what lets the real controller flow
/// through `TmuxBackend.ensureCockpitSession`.
extension TmuxController: CockpitSessionStarter {}

public enum TmuxError: Error, CustomStringConvertible {
    case cliFailed(args: [String], status: Int32, stdout: String, stderr: String)
    case timedOut(args: [String], after: TimeInterval)

    public var description: String {
        switch self {
        case let .cliFailed(args, status, stdout, stderr):
            let argString = args.joined(separator: " ")
            let trimmedErr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedOut = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return "tmux \(argString) → exit \(status); stderr=\(trimmedErr); stdout=\(trimmedOut)"
        case let .timedOut(args, after):
            return "tmux \(args.joined(separator: " ")) timed out after \(String(format: "%.1f", after))s"
        }
    }
}

/// Install a termination signal on `p` and return the semaphore to wait on.
/// **Must be called before `p.run()`** so the handler is armed before the child
/// can exit (no lost-wakeup race).
///
/// Waiting on the returned semaphore blocks the caller WITHOUT pumping its run
/// loop. `Process.waitUntilExit()` instead spins a *nested run loop*; on the
/// main thread that nested loop can service an in-flight CoreAnimation commit
/// and re-entrantly dealloc an `_NSWindowTransformAnimation` mid-window-open
/// animation → SIGSEGV (#653). Offloading `waitUntilExit()` to a background
/// thread does NOT help: `Process` delivers termination via the *launching*
/// thread's run loop, so a process launched on the main thread (e.g. from the
/// `@MainActor` `TmuxBackend`) is never observed as exited while the main run
/// loop is blocked here — a hard deadlock.
///
/// `terminationHandler` sidesteps both: Foundation invokes it on its own
/// background queue, independent of any thread's run loop, so it fires even
/// while the caller is blocked on the semaphore and never pumps. A
/// `ProcessWatchdog`'s `terminate()` still unblocks the wait — the killed
/// child's termination fires the handler. Same pattern as
/// `SessionService`'s `terminationHandler` continuation.
///
/// On Linux the handler also lets go of the process. Foundation there frees a
/// finished `Process` only in `waitUntilExit()`; without it the process and our
/// ends of its pipes stay for good, two open files for every `run()`. In the
/// handler the exit is already known, so the call returns at once and spins no
/// run loop, and a command that was stopped or ended late is let go of too.
/// macOS frees the process by itself, so it never makes the call (#653).
private func makeTerminationSignal(for p: Process) -> DispatchSemaphore {
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { ended in
        #if os(Linux)
        ended.waitUntilExit()
        #endif
        done.signal()
    }
    return done
}

/// One-shot SIGTERM watchdog for a child Process, escalating to SIGKILL.
/// Schedules a timer on a background queue at construction; if the timer
/// fires before `cancel()` is called, the wrapped process is sent
/// `terminate()` and `didFire` flips to true. Used by `run()` and
/// `loadBufferFromStdin` to keep the caller from wedging on a hung tmux
/// server (spec §10.1).
///
/// The timer repeats so a child that ignores or blocks SIGTERM gets SIGKILL on
/// the next tick. Without that, `done.wait()` is bounded only in theory: the
/// semaphore is signalled by `terminationHandler`, which needs the child to
/// actually die (CROW-874).
///
/// One tick after SIGKILL it signals `done` itself. Foundation on Linux reports
/// an exit only when everything the child started is gone too, and a tmux
/// server started by `new-session -d` outlives its client. The process
/// may still count as running then, so check `didFire` before reading
/// `terminationStatus`, which traps on a running process.
private final class ProcessWatchdog: @unchecked Sendable {
    private let timer: DispatchSourceTimer
    private let lock = NSLock()
    private var fired = false
    /// Read and written only by the timer's handler.
    private var killed = false

    init(_ p: Process, done: DispatchSemaphore, timeout: TimeInterval, killAfter: TimeInterval = 1.0) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout, repeating: killAfter)
        self.timer = timer
        timer.setEventHandler { [weak p, weak self] in
            guard let self else { return }
            guard let p, p.isRunning else { self.timer.cancel(); return }
            if self.killed {
                // Third tick: no exit was reported. Stop waiting for it.
                self.timer.cancel()
                done.signal()
            } else if self.didFire {
                // Second tick: SIGTERM was ignored or the child is wedged.
                self.killed = true
                kill(p.processIdentifier, SIGKILL)
            } else {
                self.fire()
                p.terminate()
            }
        }
        timer.resume()
    }

    private func fire() { lock.lock(); fired = true; lock.unlock() }
    var didFire: Bool { lock.lock(); defer { lock.unlock() }; return fired }
    func cancel() { timer.cancel() }
}
