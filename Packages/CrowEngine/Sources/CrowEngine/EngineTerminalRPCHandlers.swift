import CrowClaude
import CrowCore
import CrowIPC
import CrowPersistence
import CrowTerminal
import Foundation

/// Terminal lifecycle and `send`.
///
/// Extracted from `makeEngineRouter`'s dictionary literal (CROW-1174). These
/// methods have no daemon registration — `crowd` answers them only via
/// `fallback: makeEngineRouter(ctx)`. `rename-terminal` is daemon-owned and
/// is not registered here.
@MainActor
func makeEngineTerminalHandlers(
    appState: AppState,
    store: JSONStore,
    sessionService: SessionService,
    telemetryPort: UInt16?,
    devRoot: String,
    // How `send` hands text to a pane. A seam for tests, which have no tmux
    // server; production always goes through `TerminalRouter.deliver`.
    deliverText: @escaping @MainActor @Sendable (SessionTerminal, String) throws -> Void = {
        try TerminalRouter.deliver($0, text: $1)
    },
    // `send_prompt`'s agent-pane check (CROW-1562) reads each pane's
    // foreground command; tests stub it, as they stub delivery.
    paneCommands: @escaping @MainActor @Sendable () -> [UUID: String]? = { TerminalRouter.paneCurrentCommands() },
    mcpRateLimiter: MCPRateLimiter = .shared,
    // crow#1623: how `send` reaches an SDK session's agent, which has no
    // terminal. Nil builds one with no runtime (the app, tests of tmux sends).
    inputRouter: AgentInputRouter? = nil
) -> [String: CommandRouter.Handler] {
    let router = inputRouter ?? AgentInputRouter(appState: appState, runtime: nil)
    let capturedAppState = appState
    let capturedStore = store
    let capturedService = sessionService
    let capturedTelemetryPort = telemetryPort
    // The explicit annotation is load-bearing, not decoration: a large
    // dictionary of closures without a contextual type blows Swift's
    // type-checker solver budget (CROW-1134 / CROW-1174).
    let handlers: [String: CommandRouter.Handler] = [
        "new-terminal": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            // A managed terminal is where the terminal runtime runs the agent;
            // an SDK session's runs in its runner (crow#1624). Shells are fine.
            if params["managed"]?.boolValue == true {
                try await MainActor.run {
                    guard let session = capturedAppState.sessions.first(where: { $0.id == sessionID }) else { return }
                    try capturedService.refuseTerminalAgentOnSDKRuntime(session)
                }
            }
            // cwd is optional (#639): the web UI's "+" add-terminal button
            // sends only session_id — it can't reliably know the worktree
            // path. Default to the session's primary worktree — mirroring
            // SessionService.addTerminal — then devRoot, so the derived
            // path always satisfies the traversal guard below.
            let cwd: String
            if let explicit = params["cwd"]?.stringValue, !explicit.isEmpty {
                cwd = explicit
            } else {
                cwd = await MainActor.run {
                    capturedAppState.primaryWorktree(for: sessionID)?.worktreePath ?? devRoot
                }
            }
            // Validate cwd is within devRoot to prevent path traversal
            guard Validation.isPathWithinRoot(cwd, root: devRoot) else {
                throw RPCError.invalidParams("Terminal cwd must be within the configured devRoot")
            }
            let rawCommand = params["command"]?.stringValue
            let isManaged = params["managed"]?.boolValue ?? false
            let result: [String: JSONValue] = await MainActor.run {
                // Resolve claude binary path if command references claude; also
                // inject --rc --name when remote control is enabled so the session
                // appears in claude.ai's Remote Control panel under the Crow
                // session name.
                var command = rawCommand
                var rcInjected = false
                let session = capturedAppState.sessions.first(where: { $0.id == sessionID })
                let sessionName = session?.name
                // The default managed-terminal name is the configured agent's
                // displayName (CROW-427) — Cursor sessions read "Cursor",
                // Codex sessions read "OpenAI Codex", etc. When the session
                // can't be found yet, fall back to the AppState default kind.
                let agentKind = session?.agentKind ?? capturedAppState.defaultAgentKind
                let defaultName = isManaged ? agentKind.displayName : "Shell"
                let terminalName = params["name"]?.stringValue ?? defaultName
                if let cmd = rawCommand, cmd.contains("claude") {
                    let rcEnabled = capturedAppState.remoteControlEnabled
                    command = EngineHelpers.resolveClaudeInCommand(
                        cmd,
                        remoteControl: rcEnabled,
                        sessionName: sessionName
                    )
                    rcInjected = rcEnabled
                        && !cmd.contains("--rc")
                        && !cmd.contains("--remote-control")
                }
                let trackReadiness = isManaged
                // Brand-new managed terminals DEFER their agent launch until
                // the shell signals readiness (issue #408). Pasting the launch
                // command immediately races the shell's line editor (zle): if
                // the prompt isn't live yet the keystrokes are dropped and the
                // window is left at a bare zsh with no agent. Instead hold the
                // command in `pendingLaunchCommands` and register the window
                // with `command: nil`, so the deferred paste happens in
                // `SessionService.wireTerminalReadiness` on `.shellReady`.
                let hasCommand = !(command?.isEmpty ?? true)
                let deferLaunch = trackReadiness && hasCommand
                let registerCommand = deferLaunch ? nil : command
                // Every session, including the Manager (#314), runs on
                // tmux (#303). Register the tmux window now — its shell
                // starts immediately, so there's no offscreen pre-init.
                //
                // Persist `registerCommand` (nil for a deferred launch), NOT
                // the raw launch command: the launch lives in
                // `pendingLaunchCommands` (in-memory) and the persisted row
                // must not carry it, or the hydrate-fresh fallback would
                // blind-paste it into a not-yet-ready shell on the recovery
                // path — the very race this fixes (#408). A restored managed
                // terminal relaunches via the autoLaunch/launchAgent path.
                var terminal = SessionTerminal(
                    sessionID: sessionID,
                    name: terminalName,
                    cwd: cwd,
                    command: registerCommand,
                    isManaged: isManaged,
                    backend: .tmux
                )
                // Seed readiness + pending-launch state BEFORE registering so
                // the sentinel's `.shellReady` (which can only fire on a later
                // main-actor turn) always finds the pending command and the
                // autoLaunch membership populated.
                if trackReadiness {
                    capturedAppState.terminalReadiness[terminal.id] = .uninitialized
                }
                if deferLaunch, let command {
                    capturedAppState.pendingLaunchCommands[terminal.id] = command
                    // Membership lets the existing `.timedOut` re-arm machinery
                    // (`reArmStuckReadinessWatches`) recover a slow launch.
                    capturedAppState.autoLaunchTerminals.insert(terminal.id)
                }
                var launchFailed = false
                do {
                    // Bounded retry with a modestly-longer per-call `new-window`
                    // budget: under load the tmux subprocess can exceed the 2s
                    // default and get SIGTERM'd, leaving a window-less terminal
                    // (#408). This runs inside `MainActor.run`, so the budget is
                    // kept tight (2 attempts × 3s) to cap worst-case main-actor
                    // stall at ~6s rather than beachballing concurrent RPCs.
                    let binding = try EngineHelpers.registerWithRetry(attempts: 2) { _ in
                        try TmuxBackend.shared.registerTerminal(
                            id: terminal.id,
                            name: terminalName,
                            cwd: cwd,
                            command: registerCommand,
                            trackReadiness: trackReadiness,
                            agentKind: agentKind,
                            // Agent TUIs get the alt-buffer scroll model;
                            // plain shells keep the unified scrollback
                            // (ADR-0013). `agentKind` can't discriminate —
                            // it always resolves to a default.
                            agentSurface: terminal.isAgentSurface(session: session),
                            usesAlternateScreen: AgentRegistry.shared.usesAlternateScreen(for: session?.agentKind),
                            newWindowTimeout: 3.0
                        )
                    }
                    terminal.tmuxBinding = binding
                } catch {
                    // The tmux window never materialized. Don't pretend the
                    // launch succeeded (#408): surface it so the UI shows a
                    // Retry affordance and the CLI caller reports honestly
                    // instead of leaving a silent window-less terminal.
                    CrowLog.info("[Crow] tmux registerTerminal failed after retries (\(error)); surfacing launch failure")
                    launchFailed = true
                    if trackReadiness {
                        capturedAppState.terminalReadiness[terminal.id] = .failed
                    }
                    capturedAppState.pendingLaunchCommands.removeValue(forKey: terminal.id)
                    capturedAppState.autoLaunchTerminals.remove(terminal.id)
                }
                capturedAppState.terminals[sessionID, default: []].append(terminal)
                capturedStore.mutate { $0.terminals.append(terminal) }
                if trackReadiness {
                    TerminalRouter.trackReadiness(for: terminal)
                }
                if rcInjected {
                    capturedAppState.remoteControlActiveTerminals.insert(terminal.id)
                }
                var result: [String: JSONValue] = [
                    "terminal_id": .string(terminal.id.uuidString),
                    "session_id": .string(idStr),
                ]
                if launchFailed { result["launch_failed"] = .bool(true) }
                return result
            }
            // CROW-1219: if this is a managed agent terminal and the session
            // still has no worktree row, the cwd we just persisted is enough
            // to reconstruct one. Poll recovery covers already-running
            // sessions; this catches the bootstrap race at create time. It is
            // outside the `MainActor.run` above because inference shells out
            // to `git` off-actor (CROW-1346).
            if isManaged {
                _ = await MissingWorktreeRecovery.recoverIfNeeded(
                    sessionID: sessionID,
                    appState: capturedAppState,
                    store: capturedStore,
                    devRoot: devRoot
                )
            }
            return result
        },

        // CROW-1295: a session whose tmux window was pruned has no terminal to
        // attach, so the web pane was left on the previous session. This opens
        // one managed terminal and arms `launchAgent` (resume / `--continue`).
        "relaunch-agent": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            let terminalID = try await MainActor.run {
                try capturedService.relaunchSessionAgent(sessionID: sessionID, devRoot: devRoot)
            }
            return [
                "terminal_id": .string(terminalID.uuidString),
                "session_id": .string(idStr),
            ]
        },

        "list-terminals": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let id = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required")
            }
            let terms = await MainActor.run { capturedAppState.terminals(for: id) }
            let readiness = await MainActor.run { capturedAppState.terminalReadiness }
            // Windows stuck in the alternate-screen buffer or capped at the
            // old 5000-line history-limit can't show full scroll-up history
            // and can only be healed by recreation (CROW-804). Read the live
            // set once so the web UI can badge the affected tabs.
            // Paired with which windows run the agent-TUI scroll model
            // (ADR-0013) — read from tmux (`alternate-screen` per window)
            // rather than inferred client-side, so `app.js` routes the wheel
            // on the SAME ground truth the daemon actually applied. One
            // combined read so this RPC forks a single `tmux` subprocess.
            // `nil` means the read FAILED (tmux down / timed out), which is
            // not the same as "no such windows" — see the agent_surface
            // fallback below.
            let classification = await MainActor.run {
                TmuxBackend.shared.windowScrollbackClassification()
            }
            let degraded = classification?.degraded ?? []
            // For the fallback below, when tmux couldn't answer.
            let session = await MainActor.run {
                capturedAppState.sessions.first(where: { $0.id == id })
            }
            // CROW-1539: each terminal's window is the live one tagged with its
            // id, from the same tmux read. Never the persisted index alone: the
            // browser `select-window`s whatever we report here, and a human then
            // types into it. A terminal with no tagged window reports `null`
            // (and no badges). Only when tmux could not answer do we fall back to
            // the persisted index, as before.
            func liveIndex(_ t: SessionTerminal) -> Int? {
                guard let c = classification else { return t.tmuxBinding?.windowIndex }
                return c.terminalWindows[t.id]
            }
            let items: [JSONValue] = terms.map { (t: SessionTerminal) -> JSONValue in
                let window: Int? = liveIndex(t)
                let windowJSON: JSONValue = window.map { JSONValue.int($0) } ?? .null
                let isDegraded: Bool = window.map { degraded.contains($0) } ?? false
                let agentSurfaceLive: Bool? = classification.flatMap { c in
                    window.map { c.agentSurfaces.contains($0) }
                }
                let altBufferLive: Bool? = classification.flatMap { c in
                    window.map { c.altBuffer.contains($0) }
                }
                // `readiness` lets CLI callers (setup.sh) verify the agent
                // actually started rather than assuming a launch succeeded
                // (#408). Defaults to `uninitialized` for un-tracked shells.
                return .object([
                    "id": .string(t.id.uuidString),
                    "name": .string(t.name),
                    "session_id": .string(t.sessionID.uuidString),
                    "managed": .bool(t.isManaged),
                    // `window` is the tmux window index the web `/terminal` WS
                    // selects to stream this terminal. The web UI shows a blank
                    // pane without it (the retired curated daemon handler used
                    // to provide it — CROW-593 review regression).
                    "window": windowJSON,
                    "readiness": .string((readiness[t.id] ?? .uninitialized).rawValue),
                    // True when this terminal's window has degraded scrollback
                    // and needs a recreate (CROW-804). Never degraded when
                    // there's no window binding yet.
                    "scrollback_degraded": .bool(isDegraded),
                    // True when this terminal is an agent-TUI surface that
                    // owns its own viewport + scrollback (ADR-0013). The web
                    // client routes the wheel and the mouse-mode swallow on
                    // this.
                    //
                    // tmux is authoritative when it ANSWERED and this
                    // terminal has a window. Otherwise — no binding yet, or
                    // the read failed — fall back to the SAME predicate the
                    // daemon registers the window with, so the two agree
                    // (including for the Manager, whose terminal carries no
                    // `isManaged` flag). Failing to `false` instead would
                    // tell the client to swallow mouse modes and scroll
                    // locally while tmux has that window in the alt buffer,
                    // where there is no scrollback to scroll.
                    "agent_surface": .bool(agentSurfaceLive ?? t.isAgentSurface(session: session)),
                    // Sibling of `agent_surface` (CROW-1010, redefined
                    // CROW-1023). True only for a window that has actually
                    // entered the alt buffer. The client caps xterm
                    // scrollback to 0 on THIS — not on `agent_surface` alone
                    // — so an inline agent (Cursor, AND an inline-rendering
                    // Claude Code build) keeps the unified 50k, and the #850
                    // local wheel + the CROW-1020 scrollbar have something to
                    // scroll.
                    //
                    // CROW-1023: detected per-window from the runtime
                    // `#{alternate_on}` read as of this call
                    // (`observedAltBufferWindows`, not sticky since
                    // CROW-1403) — NOT the static per-kind
                    // capability. Two Claude Code builds diverge: one enters
                    // the alt buffer (`alt_on=1`), one renders inline
                    // (`alt_on=0`), and only a runtime read separates them.
                    // The `AgentRegistry` capability survives as the
                    // pre-window / read-failure prior (no window observed
                    // yet), mirroring the `agent_surface` fallback above.
                    "uses_alternate_screen": .bool(
                        altBufferLive ?? AgentRegistry.shared.usesAlternateScreen(for: session?.agentKind)),
                ])
            }
            return ["terminals": .array(items)]
        },

        "close-terminal": { @Sendable params in
            guard let sessionIDStr = params["session_id"]?.stringValue,
                  let sessionID = UUID(uuidString: sessionIDStr),
                  let terminalIDStr = params["terminal_id"]?.stringValue,
                  let terminalID = UUID(uuidString: terminalIDStr) else {
                throw RPCError.invalidParams("session_id and terminal_id required")
            }
            return try await MainActor.run {
                guard let terminals = capturedAppState.terminals[sessionID],
                      let terminal = terminals.first(where: { $0.id == terminalID }) else {
                    throw RPCError.applicationError("Terminal not found")
                }
                guard !terminal.isManaged else {
                    throw RPCError.applicationError("Cannot close managed terminal")
                }
                TerminalRouter.destroy(terminal)
                capturedAppState.terminals[sessionID]?.removeAll { $0.id == terminalID }
                capturedAppState.terminalReadiness.removeValue(forKey: terminalID)
                capturedAppState.autoLaunchTerminals.remove(terminalID)
                capturedAppState.pendingLaunchCommands.removeValue(forKey: terminalID)
                if capturedAppState.activeTerminalID[sessionID] == terminalID {
                    capturedAppState.activeTerminalID[sessionID] = capturedAppState.terminals[sessionID]?.first?.id
                }
                capturedStore.mutate { data in data.terminals.removeAll { $0.id == terminalID } }
                return ["deleted": .bool(true)]
            }
        },

        // Heal a terminal whose tmux window has degraded scrollback — stuck
        // in the alternate-screen buffer and/or capped at the old 5000-line
        // history-limit, which tmux can't fix in place (CROW-804). Kills the
        // window and rebuilds a fresh, correctly-configured one, relaunching
        // the agent (`claude --continue`). Destructive to the running agent,
        // so the web UI confirms before calling this.
        "recreate-terminal": { @Sendable params in
            guard let sessionIDStr = params["session_id"]?.stringValue,
                  let sessionID = UUID(uuidString: sessionIDStr),
                  let terminalIDStr = params["terminal_id"]?.stringValue,
                  let terminalID = UUID(uuidString: terminalIDStr) else {
                throw RPCError.invalidParams("session_id and terminal_id required")
            }
            // crow#1805: the primary's recreate is a Manager restart, which
            // would stop its agent while deterministic dispatch locks it.
            try PrimaryManagerLock.refuse(
                "Recreating the primary Manager's terminal", sessionID: sessionID, devRoot: devRoot)
            return try await MainActor.run {
                guard capturedService.recreateTerminalSurface(
                    sessionID: sessionID, terminalID: terminalID, devRoot: devRoot) else {
                    // False = terminal not found OR the fresh tmux window
                    // failed to register (the old window was killed, so the
                    // terminal is now unbound). Surface it either way (CROW-804).
                    throw RPCError.applicationError("Could not recreate terminal (not found or tmux window failed to register)")
                }
                return ["recreated": .bool(true)]
            }
        },

        "send": { @Sendable params in
            // MCP `send_prompt` (CROW-1562): a different delivery path, with
            // every ADR 0019 CROW-1561 guard. See `EngineMCPGuard.sendPrompt`.
            let origin: MCPWriteOrigin?
            do { origin = try MCPWriteOrigin.from(params: params) } catch {
                throw RPCError.invalidParams(error.localizedDescription)
            }
            if let origin {
                // crow#1805: the primary is refused either way (3e); with the
                // lock on, the refusal names the flag.
                let primaryLocked = PrimaryManagerLock.applies(
                    to: (params["session_id"]?.stringValue).flatMap(UUID.init(uuidString:)), devRoot: devRoot)
                return try await EngineMCPGuard.sendPrompt(
                    origin: origin, params: params, appState: capturedAppState,
                    limiter: mcpRateLimiter, paneCommands: paneCommands,
                    deliverText: deliverText, router: router, primaryLocked: primaryLocked)
            }
            guard let sessionIDStr = params["session_id"]?.stringValue,
                  let sessionID = UUID(uuidString: sessionIDStr),
                  var text = params["text"]?.stringValue else {
                throw RPCError.invalidParams("session_id and text required")
            }
            // crow#1805: while deterministic dispatch is on, nothing types
            // into the primary Manager. Its agent keeps running untouched.
            try PrimaryManagerLock.refuse("crow send to the primary Manager", sessionID: sessionID, devRoot: devRoot)
            // crow#1623: `terminal_id` is optional. Without it the text goes to
            // the session's agent, wherever that runs.
            var requestedTerminal: UUID?
            if let raw = params["terminal_id"], raw != .null {
                guard let idStr = raw.stringValue, let id = UUID(uuidString: idStr) else {
                    throw RPCError.invalidParams("terminal_id must be a terminal UUID")
                }
                requestedTerminal = id
            }
            // crow#1812: `crow send` run inside a Crow session passes its
            // `$CROW_SESSION_ID` as `from_session`. That send is another
            // session's (a Manager driving a coder), not the operator's: it
            // goes in the same way, and the attention record tallies it as
            // `session`, never as a touch.
            let sender: AgentInputOrigin
            switch params["from_session"] {
            case nil, .null?:
                sender = .operatorSend
            case let value?:
                guard let raw = value.stringValue, UUID(uuidString: raw) != nil else {
                    throw RPCError.invalidParams("from_session must be a session UUID")
                }
                sender = .session
            }
            // How an SDK session takes a message that arrives mid-turn.
            var mode = AgentInputMode.steer
            if let raw = params["mode"], raw != .null {
                guard let name = raw.stringValue, let parsed = AgentInputMode(rawValue: name) else {
                    throw RPCError.invalidParams("mode must be steer or queue")
                }
                mode = parsed
            }
            // `crow send` turns a literal `\n` / `\t` into a real newline / tab,
            // so `crow send … "yes\n"` submits from any shell. `raw: true` skips
            // that: the web Chat view sends what the operator typed, and a
            // pasted `print("a\nb")` must reach the agent unchanged (#1437).
            if params["raw"]?.boolValue != true {
                text = text.replacingOccurrences(of: "\\n", with: "\n")
                text = text.replacingOccurrences(of: "\\t", with: "\t")
            }
            // CROW-1540: typing into a managed terminal whose pane is at a
            // shell is refused unless the caller says it means it.
            let allowShell = params["allow_shell"]?.boolValue == true
            CrowLog.info("crow send: text length=\(text.count), ends_with_newline=\(text.hasSuffix("\n")), ends_with_cr=\(text.hasSuffix("\r"))")
            let target = try await MainActor.run {
                try sendTarget(
                    sessionID: sessionID, terminalID: requestedTerminal, appState: capturedAppState, router: router)
            }
            // crow#1631: uploads in the session's artifact folder, by name,
            // and the caller's id for this send (a repeat is applied once).
            let attachmentNames = try parseAgentAttachmentNames(params["attachments"])
            let commandID = try parseAgentCommandID(params["command_id"])
            let terminalID: UUID
            switch target {
            case .runtime:
                // Queued: crowd's queue for the session holds it, and sends it
                // as the next turn (crow#1631).
                if mode == .queue, let queue = await MainActor.run(body: { capturedService.agentQueue }) {
                    return try await enqueueAgentMessage(
                        queue: queue, sessionID: sessionID, text: text, attachments: attachmentNames,
                        id: commandID ?? UUID(), origin: sender)
                    .merging(["origin": .string(sender.rawValue)]) { first, _ in first }
                }
                // One user message, in `mode`. Refused while a request is open.
                let receipt: AgentInputReceipt
                do {
                    let files = try AgentAttachments.resolve(sessionID: sessionID, names: attachmentNames)
                    receipt = try await router.deliver(
                        sessionID: sessionID, text: text, mode: mode, origin: sender, commandID: commandID,
                        attachments: files)
                } catch let error as AgentAttachments.Problem {
                    throw RPCError.invalidParams(error.localizedDescription)
                } catch let error as AgentInputError {
                    throw RPCError.applicationError(error.localizedDescription)
                }
                // The operator sent: a queue held by a Stop goes on after it.
                await MainActor.run { capturedService.agentQueue?.resume(sessionID: sessionID) }
                return ["sent": .bool(true), "origin": .string(sender.rawValue)].merging(receipt.json) { first, _ in first }
            case .terminal(let id):
                guard attachmentNames.isEmpty else {
                    throw RPCError.invalidParams("attachments go to SDK sessions only")
                }
                terminalID = id
            }
            // Resolved OFF the MainActor: `resolveCrowBinary` stats and may
            // create the `.claude/bin/crow` symlink, and blocking I/O on the
            // MainActor is what wedged the daemon's RPC surface in #892.
            // It only needs `devRoot`, so hoisting costs nothing.
            let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: devRoot)
            try await MainActor.run {
                let routedTerminal = capturedAppState.terminals[sessionID]?.first(where: { $0.id == terminalID })
                // tmux-backed terminals already have their window from
                // registerTerminal — no surface recovery needed before send.

                // For managed terminals receiving an agent-launching
                // command, write hook config (and inject OTEL env vars
                // for Claude) before forwarding so the agent picks up
                // hooks on startup. The agent is the one the text launches
                // (its `binaryTokens`, e.g. "claude", "codex"): the session's
                // kind first, then the terminal's last launched kind, then any
                // registered agent, so `claude --continue` typed into a
                // Codex-kind session prepares Claude (CROW-1540).
                // An agent launch typed through `send` (the documented pane-
                // recovery path, `crow send … "claude --continue"`) is a launch
                // like any other, so it updates the launch record (CROW-1423).
                var launch: (kind: AgentKind, command: String, cwd: String)?
                if let terminal = routedTerminal, terminal.isManaged,
                   let session = capturedAppState.sessions.first(where: { $0.id == sessionID }),
                   // CROW-1540: an agent owns the pane, or a shell does. Text
                   // for the agent is refused at a shell; a launch
                   // (`crow send … "claude --continue"`, the documented
                   // recovery) belongs there, and is never prepared as a
                   // launch on top of a running agent.
                   case .launch(let agent) = try EngineSendPaneGuard.decide(
                       text: text, session: session, terminal: terminal,
                       paneCommand: paneCommands()?[terminal.id], allowShell: allowShell) {
                    let wtPath = capturedAppState.primaryWorktree(for: sessionID)?.worktreePath
                    // #861 review r17 (Yellow 1): the `send` RPC is a launch path
                    // too. An operator recovering a dead Grok `.review` pane the
                    // documented way — `crow send <term> "grok -c"` — reopens the
                    // clone right here; `commandLaunchesToken("grok -c", "grok")`
                    // matches. So strip the clone's committed config + seed trust
                    // FIRST, via the SAME shared gate as the four SessionService
                    // paths, before `prepareAgentLaunchText` (re)writes Crow's clean
                    // `.grok/hooks/crow.json` — otherwise a hostile `.grok/hooks/*.json`
                    // restored by the review skill's `gh pr checkout` fires on that
                    // resume. Gated on the same agent-launch detection as the hook
                    // write, so a plain `crow send "yes"` doesn't re-strip. Strip is
                    // a no-op unless this is a Grok `.review` clone.
                    if let wtPath,
                       AgentLaunch.commandLaunchesAgent(text, agent: agent) {
                        SessionService.prepareWorktreeForAgentLaunch(
                            agentKind: agent.kind,
                            sessionKind: session.kind,
                            sessionID: sessionID,
                            worktreePath: wtPath,
                            ownership: SessionService.HookOwnership.snapshot(
                                capturedAppState, crowPath: crowPath))
                    }
                    let typed = text
                    let prepared = AgentLaunch.prepareAgentLaunchText(
                        command: text,
                        agent: agent,
                        sessionID: sessionID,
                        worktreePath: wtPath,
                        crowPath: crowPath,
                        telemetryPort: capturedTelemetryPort
                    )
                    text = prepared.text
                    if prepared.didLaunch {
                        capturedAppState.terminalReadiness[terminalID] = .agentLaunched
                        launch = (agent.kind, typed, terminal.cwd)
                    }
                }

                guard let routedTerminal else {
                    // No SessionTerminal row known — nothing to route to. An
                    // error, not `sent: true`: the Chat view keeps the text
                    // only when the send fails (#1437).
                    CrowLog.info("[Crow] crow send for unknown terminal \(terminalID)")
                    throw RPCError.applicationError("Terminal not found")
                }
                do {
                    try deliverText(routedTerminal, text)
                } catch {
                    // The tmux error names the command and target, never the
                    // payload (that goes over stdin).
                    CrowLog.info("[Crow] crow send to \(terminalID) failed: \(error)")
                    throw RPCError.applicationError("The text did not reach the terminal: \(error)")
                }
                if let launch {
                    // Parsed for the base URL only; the text is never stored.
                    capturedService.recordLaunchedGateway(
                        sessionID: sessionID, agentKind: launch.kind,
                        launchText: launch.command, cwd: launch.cwd)
                    // A launch typed through `send` (`crow send … "claude
                    // --continue"`) reads `starting` until its first hook too.
                    capturedAppState.noteAgentLaunch(sessionID: sessionID)
                    capturedService.recordLaunchedAgentKind(
                        launch.kind, terminalID: terminalID, sessionID: sessionID)
                }
            }
            return ["sent": .bool(true)]
        },
    ]
    return handlers
}

/// Where a `send` goes (crow#1623).
enum SendTarget: Equatable {
    /// The SDK session's agent, through its runtime.
    case runtime
    /// A tmux terminal: the one named, or the session's agent terminal.
    case terminal(UUID)
}

/// Resolve a `send`: a named terminal is typed into, as it always was,
/// except an SDK session's managed terminal, which would start a second agent
/// on the conversation. Without a terminal, an SDK session's agent gets a
/// message and a terminal session's agent terminal gets the text.
@MainActor
func sendTarget(
    sessionID: UUID, terminalID: UUID?, appState: AppState, router: AgentInputRouter
) throws -> SendTarget {
    guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
        // An unknown session with a terminal id keeps its old error below.
        if let terminalID { return .terminal(terminalID) }
        throw RPCError.applicationError("Session not found")
    }
    if let terminalID {
        if session.agentRuntime == .sdk,
           appState.terminals(for: sessionID).first(where: { $0.id == terminalID })?.isManaged == true {
            throw RPCError.applicationError(
                "Session \(session.name)'s agent runs on the SDK runtime, not in terminal \(terminalID.uuidString). "
                    + "Send without a terminal (crow send --session \(sessionID.uuidString) \"…\") to message the agent.")
        }
        return .terminal(terminalID)
    }
    if session.agentRuntime == .sdk {
        if case .unavailable(let why) = router.route(for: sessionID) { throw RPCError.applicationError(why) }
        return .runtime
    }
    guard let agentTerminal = AgentStateReport.agentTerminal(for: session, appState: appState) else {
        throw RPCError.applicationError(
            "Session \(session.name) has no agent terminal. Name the terminal to type into with terminal_id (crow send --terminal).")
    }
    return .terminal(agentTerminal.id)
}
