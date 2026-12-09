import Foundation
import CrowCore

/// Writes Claude Code's hook configuration into a worktree's
/// `.claude/settings.local.json`. Conforms to `HookConfigWriter` so the main
/// app can treat the configuration step generically; the concrete event list
/// and file format stay local to CrowClaude.
public struct ClaudeHookConfigWriter: HookConfigWriter {

    /// All hook event names we register.
    static let allEvents = [
        "SessionStart", "SessionEnd", "Stop", "StopFailure",
        "Notification", "PreToolUse", "PostToolUse", "PostToolUseFailure",
        "PermissionRequest", "PermissionDenied", "UserPromptSubmit",
        "TaskCreated", "TaskCompleted", "SubagentStart", "SubagentStop",
        "PreCompact", "PostCompact",
    ]

    /// Post-execution events that can safely run async (fire-and-forget).
    /// PreToolUse stays non-async so the agent waits for its hook process to
    /// exit before firing the next hook — which keeps PreToolUse *accepted* by
    /// the daemon ahead of the following PermissionRequest.
    ///
    /// Note (#903): pre-fire-and-forget, non-async also gave end-to-end *apply*
    /// ordering — the hook process blocked on the daemon's reply, written only
    /// after the transition was applied, so event N was applied before N+1 was
    /// sent. `crow hook-event` no longer waits for that reply, and the daemon
    /// applies hook-events on independently-scheduled `MainActor` tasks
    /// (`SocketServer` fans each connection out concurrently), so accept order
    /// no longer implies apply order. Keeping PreToolUse non-async still narrows
    /// the reorder window to that MainActor scheduling race (vs. also racing the
    /// writes if it were async).
    ///
    /// Known limitation until the fix lands: a PreToolUse/PermissionRequest
    /// inversion can show the wrong card state. Two directions, and they are not
    /// equally benign:
    ///   - PostToolUse racing a *later* PreToolUse can strand the card at
    ///     `.waiting` while the agent is actively working — this self-corrects,
    ///     because the agent keeps emitting events (the next PreToolUse/Stop
    ///     fixes it).
    ///   - PreToolUse applied *after* PermissionRequest blanket-clears the
    ///     permission badge and sets `.working` — and this does NOT self-correct.
    ///     The agent is parked at the prompt, so no further hook fires until the
    ///     user answers. The only backstop is a separate `Notification` carrying
    ///     `notification_type == "permission_prompt"`, which re-raises the badge
    ///     (`ClaudeHookSignalSource`); that field is read verbatim from the
    ///     payload, never synthesized, so on any Claude build that doesn't emit
    ///     it the card can read `.working` for the whole prompt and Crow never
    ///     surfaces "waiting". This is Claude-specific — Cursor keeps a
    ///     `PermissionRequest` case for parity but doesn't emit it, so the
    ///     permission-badge case can't arise there.
    ///
    /// A pure client-side signal source can't reliably tell "this PreToolUse is
    /// the one the pending prompt is for" (the event carries no ordering key and
    /// `PermissionRequest` carries no verified tool identity), so the correct fix
    /// is per-session server-side sequencing of hook-event application — the
    /// daemon-side follow-up scoped out of #903 (see docs/agent-harness-matrix.md
    /// "Hook async delivery"). The reorder *window* is a few milliseconds; the
    /// resulting wrong state persists as described above.
    private static let asyncEvents: Set<String> = [
        "PostToolUse", "PostToolUseFailure",
    ]

    public init() {}

    // MARK: - Generate Hook Configuration

    /// The exact hook command Crow writes. Single source of truth shared with
    /// `ClaudeHookRepair`, which both parses this shape to decide what it owns
    /// and re-emits it when repairing a stale entry (#897).
    ///
    /// `crowPath` is shell-quoted: Claude runs hook commands through `/bin/sh
    /// -c`, so an unquoted dev root containing a space (`/Users/x/My Dev`)
    /// silently broke all 17 hooks. Matches `CursorHookConfigWriter` and
    /// `AntigravityHookConfigWriter`, which already quote for this reason.
    static func hookCommand(crowPath: String, sessionID: UUID, event: String) -> String {
        "\(ClaudeLaunchArgs.shellQuote(crowPath)) hook-event --session \(sessionID.uuidString) --event \(event)"
    }

    /// Crow's `hooks` block for a session, exactly as ``writeHookConfig(worktreePath:sessionID:crowPath:)``
    /// writes it into `.claude/settings.local.json`. An SDK review's runner
    /// (crow#1635) gets it as flag settings instead, since it loads nothing
    /// from the review clone.
    public static func hookBlock(sessionID: UUID, crowPath: String) -> [String: Any] {
        generateHooks(sessionID: sessionID, crowPath: crowPath)
    }

    /// Generate the hooks dictionary for a session.
    static func generateHooks(sessionID: UUID, crowPath: String) -> [String: Any] {
        var hooks: [String: Any] = [:]

        for event in allEvents {
            let command = hookCommand(crowPath: crowPath, sessionID: sessionID, event: event)
            var hookEntry: [String: Any] = [
                "type": "command",
                "command": command,
                "timeout": 5,
            ]
            if asyncEvents.contains(event) {
                hookEntry["async"] = true
            }
            // Omit matcher to match all occurrences (avoids invalid regex "*")
            hooks[event] = [
                [
                    "hooks": [hookEntry],
                ] as [String: Any]
            ]
        }

        return hooks
    }

    // MARK: - HookConfigWriter Conformance

    /// Write hook configuration to a worktree's .claude/settings.local.json.
    /// Uses a merge strategy: preserves user settings, only updates our hook entries.
    public func writeHookConfig(
        worktreePath: String,
        sessionID: UUID,
        crowPath: String
    ) throws {
        let claudeDir = (worktreePath as NSString).appendingPathComponent(".claude")
        try FileManager.default.createDirectory(atPath: claudeDir, withIntermediateDirectories: true)

        let settingsPath = (claudeDir as NSString).appendingPathComponent("settings.local.json")

        // Read existing settings if present
        var settings: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: settingsPath),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = parsed
        }

        // Get existing hooks and preserve any non-crow-managed entries
        var existingHooks = settings["hooks"] as? [String: Any] ?? [:]

        // Generate our hooks
        let ourHooks = Self.generateHooks(sessionID: sessionID, crowPath: crowPath)

        // Merge: our hooks overwrite matching event names, user hooks for other events are preserved
        for (eventName, hookConfig) in ourHooks {
            existingHooks[eventName] = hookConfig
        }

        settings["hooks"] = existingHooks

        // Write back
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: settingsPath))
    }

    // MARK: - Gateway env

    /// Keys we manage inside the settings `env` block (CROW-402).
    private static let gatewayEnvKeys = ["ANTHROPIC_BASE_URL", "ANTHROPIC_CUSTOM_HEADERS"]

    /// Write (or clear) the AI-gateway env vars in a directory's
    /// `.claude/settings.local.json` `env` block, merging with existing settings.
    ///
    /// Claude Code reads this `env` block on every launch, so this makes the
    /// gateway survive manual `claude` re-runs in the terminal — not just the
    /// initial launch (CROW-402). Pass a resolved gateway to set the vars, or
    /// `nil` to remove them (so switching a workspace off its gateway clears the
    /// stale values rather than leaving them behind).
    ///
    /// It is also the **only** place the headers reach Claude: the launch line
    /// never carries them (CROW-1484, ``ClaudeLaunchArgs/gatewayEnvPrefix(_:)``).
    ///
    /// A gateway also sets `CLAUDE_ENV_FILE` to the ``ClaudeToolEnvScript`` at
    /// `toolEnvScriptPath`, which unsets `ANTHROPIC_CUSTOM_HEADERS` ahead of
    /// every Bash tool command, so the gateway key isn't in the environment of
    /// the commands an agent runs (CROW-1484). Clearing removes that entry too,
    /// but only when it still names a Crow script, never a user's own value.
    ///
    /// `dirPath` is the worktree path for work/job/review sessions, or the dev
    /// root for the Manager session. `toolEnvScriptPath` is where the shared
    /// script lives; it has no default, so every caller (and every test) names
    /// a directory it owns (ADR 0012). Crow's own callers pass
    /// `SessionService.toolEnvScriptPath`, beside `store.json`.
    public static func writeGatewayEnv(
        dirPath: String,
        resolved: GatewayResolver.Resolved?,
        toolEnvScriptPath: String
    ) {
        let claudeDir = (dirPath as NSString).appendingPathComponent(".claude")
        let settingsPath = (claudeDir as NSString).appendingPathComponent("settings.local.json")

        // Read existing settings if present.
        var settings: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: settingsPath),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = parsed
        }

        var env = settings["env"] as? [String: Any] ?? [:]
        if let resolved {
            env["ANTHROPIC_BASE_URL"] = resolved.baseURL
            env["ANTHROPIC_CUSTOM_HEADERS"] = resolved.customHeaders
            // Fail open: if the script can't be written, Claude Code skips a
            // missing CLAUDE_ENV_FILE silently, so the session still launches
            // (with the key visible to tools, as before this change).
            if !ClaudeToolEnvScript.ensure(at: toolEnvScriptPath) {
                CrowLog.info("[ClaudeHookConfigWriter] Could not write the tool env script at \(toolEnvScriptPath); Bash tool commands will inherit ANTHROPIC_CUSTOM_HEADERS")
            }
            env[ClaudeToolEnvScript.envKey] = toolEnvScriptPath
        } else {
            for key in gatewayEnvKeys { env.removeValue(forKey: key) }
            if let current = env[ClaudeToolEnvScript.envKey] as? String,
               ClaudeToolEnvScript.isCrowScript(current) {
                env.removeValue(forKey: ClaudeToolEnvScript.envKey)
            }
        }

        if env.isEmpty {
            settings.removeValue(forKey: "env")
        } else {
            settings["env"] = env
        }

        // Nothing to write and no file to clean up.
        if settings.isEmpty && !FileManager.default.fileExists(atPath: settingsPath) {
            return
        }

        do {
            try FileManager.default.createDirectory(atPath: claudeDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: settingsPath))
            // The env block can carry a resolved bearer token, so restrict the
            // file to owner-only — matching ConfigStore's 0600 on config.json.
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: settingsPath)
        } catch {
            CrowLog.info("[ClaudeHookConfigWriter] Failed to write gateway env to \(settingsPath): \(error.localizedDescription)")
        }
    }

    /// Remove our hook entries from a worktree's settings.local.json, preserving user settings.
    public func removeHookConfig(worktreePath: String) {
        let settingsPath = (worktreePath as NSString)
            .appendingPathComponent(".claude/settings.local.json")

        guard let data = FileManager.default.contents(atPath: settingsPath),
              var settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var hooks = settings["hooks"] as? [String: Any] else {
            return
        }

        // Remove our managed event entries
        for event in Self.allEvents {
            hooks.removeValue(forKey: event)
        }

        if hooks.isEmpty {
            settings.removeValue(forKey: "hooks")
        } else {
            settings["hooks"] = hooks
        }

        // If settings is now empty, remove the file
        if settings.isEmpty {
            do {
                try FileManager.default.removeItem(atPath: settingsPath)
            } catch {
                CrowLog.info("[ClaudeHookConfigWriter] Failed to remove empty settings file at \(settingsPath): \(error.localizedDescription)")
            }
        } else {
            do {
                let updatedData = try JSONSerialization.data(
                    withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
                try updatedData.write(to: URL(fileURLWithPath: settingsPath))
            } catch {
                CrowLog.info("[ClaudeHookConfigWriter] Failed to write updated settings to \(settingsPath): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Find crow Binary

    /// Resolve the running app's own `crow` CLI — the bundled binary in a
    /// release `.app` (`Contents/MacOS/crow`), or `.build/{config}/crow` in
    /// dev. Does not consult `{devRoot}/.claude/bin/crow`; use that for
    /// agent-facing resolution via `resolveCrowBinary(devRoot:)`.
    ///
    /// Never returns a Crow-managed link (see `isManagedCrowLink`). Inside an
    /// agent session `{devRoot}/.claude/bin` is first on PATH, so a process
    /// with no sibling `crow` (a test runner) used to "find" the very link it
    /// was about to rewrite, and re-pointed it at itself (#1646).
    public static func appCrowBinary() -> String? {
        appCrowBinary(
            executablePath: ProcessInfo.processInfo.arguments[0],
            searchPATH: ShellEnvironment.shared.resolvedPATH,
            fallbackCandidates: [
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/crow").path,
                "/usr/local/bin/crow",
                "/opt/homebrew/bin/crow",
            ])
    }

    /// `appCrowBinary()` with its inputs injectable, so a test can reproduce an
    /// agent shell's PATH without touching the process-wide `ShellEnvironment`.
    static func appCrowBinary(
        executablePath: String, searchPATH: String, fallbackCandidates: [String]
    ) -> String? {
        let fm = FileManager.default
        // Same directory as the running executable (dev + release bundles).
        let sibling = URL(fileURLWithPath: executablePath)
            .deletingLastPathComponent().appendingPathComponent("crow").path
        // Then the user's login-shell PATH, in order (same as
        // CodingAgent.findBinary), then the common install locations.
        let onPATH = searchPATH.split(separator: ":").map { "\($0)/crow" }
        for path in [sibling] + onPATH + fallbackCandidates
        where fm.isExecutableFile(atPath: path) && !isManagedCrowLink(path) {
            return path
        }
        return nil
    }

    /// Whether `path` is a `crow` link Crow manages, or reaches one through a
    /// chain of symlinks: `{someDevRoot}/.claude/bin/crow` or the stable
    /// fallback link. Such a path is never the app's own binary. Pointing a
    /// managed link at it makes the link resolve through itself, which fails
    /// with "Too many levels of symbolic links" (#1646).
    static func isManagedCrowLink(_ path: String) -> Bool {
        let fallbackDirs = Set([stableFallbackLinkPath(), liveStableFallbackLinkPath()]
            .map { (canonicalLocation($0) as NSString).deletingLastPathComponent })
        return symlinkChain(from: path).contains { hop in
            let dir = (hop as NSString).deletingLastPathComponent
            return dir.hasSuffix("/.claude/bin") || fallbackDirs.contains(dir)
        }
    }

    /// Every directory entry `path` passes through on its way to a real file:
    /// `path` itself, then each symlink hop. Entries are in `canonicalLocation`
    /// form, so two spellings of one entry compare equal. Stops at a cycle or
    /// after 32 hops (the kernel's `MAXSYMLINKS`).
    static func symlinkChain(from path: String) -> [String] {
        var chain: [String] = []
        var current = path
        for _ in 0..<32 {
            let location = canonicalLocation(current)
            guard !chain.contains(location) else { break }
            chain.append(location)
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: location)
            else { break }
            current = destination.hasPrefix("/")
                ? destination
                : ((location as NSString).deletingLastPathComponent as NSString)
                    .appendingPathComponent(destination)
        }
        return chain
    }

    /// `path` with its parent directory resolved the way the kernel resolves it
    /// (symlinks and `..`, via `realpath(3)`) but its last component left
    /// alone. It names the directory entry itself, not what a link there points
    /// at, so `/tmp/x` and `/private/tmp/x` compare equal while a link and its
    /// target do not.
    static func canonicalLocation(_ path: String) -> String {
        let parent = canonicalDirectory((path as NSString).deletingLastPathComponent)
        return (parent as NSString).appendingPathComponent((path as NSString).lastPathComponent)
    }

    /// `dir` through `realpath(3)`. A tail that doesn't exist yet is kept as
    /// written, on top of its deepest existing ancestor, so a directory about
    /// to be created still compares equal to itself once it exists.
    static func canonicalDirectory(_ dir: String) -> String {
        var head = dir
        var missing: [String] = []
        while true {
            if let resolved = realpath(head, nil) {
                defer { free(resolved) }
                return missing.reversed().reduce(String(cString: resolved)) {
                    ($0 as NSString).appendingPathComponent($1)
                }
            }
            let next = (head as NSString).deletingLastPathComponent
            guard !next.isEmpty, next != head else { return dir }
            missing.append((head as NSString).lastPathComponent)
            head = next
        }
    }

    /// Find the `crow` binary agents and hook configs should invoke. Prefers
    /// `{devRoot}/.claude/bin/crow` when scaffolded and executable (CROW-552),
    /// then falls back to `appCrowBinary()` and common install locations.
    ///
    /// Read-only — it never *creates* the symlink, so a dev build whose link is
    /// missing or dangling falls through to a `.build/…/debug/crow` path that
    /// dies with the worktree it was built in. Anything whose result is written
    /// to disk must use `resolveCrowBinary` instead (#897); this stays for
    /// callers that only need to *locate* a crow to run right now.
    public static func findCrowBinary(devRoot: String? = nil) -> String? {
        if let devRoot {
            let symlink = (devRoot as NSString).appendingPathComponent(".claude/bin/crow")
            if FileManager.default.isExecutableFile(atPath: symlink) {
                return symlink
            }
        }
        return appCrowBinary()
    }

    /// Materialize `{devRoot}/.claude/bin/crow` → `appCrowPath ?? appCrowBinary()`,
    /// returning the **link** path once it resolves to an executable (`nil`
    /// otherwise). Idempotent; safe to call on every launch.
    ///
    /// The link is the stable anchor that makes hook commands survive worktree
    /// churn: only its target moves when a dev build is rebuilt elsewhere, so
    /// one relink at boot heals every `settings.local.json` at once (#897).
    /// The rules for when an existing link is kept, replaced or removed are on
    /// `materializeCrowSymlink`.
    ///
    /// `appCrowPath` is injectable for tests. All errors are logged and
    /// swallowed — this is best-effort and must never fail a launch.
    @discardableResult
    public static func ensureCrowCLISymlink(devRoot: String, appCrowPath: String? = nil) -> String? {
        let binDir = (devRoot as NSString).appendingPathComponent(".claude/bin")
        let link = (binDir as NSString).appendingPathComponent("crow")
        return materializeCrowSymlink(at: link, target: appCrowPath ?? appCrowBinary())
    }

    /// `{HOME}/.local/share/crow/bin/crow` — the stable link used when the dev
    /// root's own cannot be made (unwritable, or no dev root at all).
    ///
    /// `~/.local/share/crow/` is already Crow's state directory (the daemon
    /// socket lives there), so this introduces no new convention. It exists so
    /// `resolveCrowBinary` always has *some* stable path to emit and never has
    /// to fall back to a `.build/` product (#915) — the failure that put a dead
    /// worktree's binary into every hook command in #897.
    ///
    /// Under a test process it is a per-process temp path instead (ADR 0012).
    /// A test sees no dev root (`ConfigStore.loadDevRoot()` reads a temp
    /// pointer there), so every `resolveCrowBinary(devRoot: nil)` lands here,
    /// and it must not retarget the operator's real link (#1646).
    static func stableFallbackLinkPath() -> String {
        if TestProcess.isRunning {
            return TestProcess.scratchDirectory("bin").appendingPathComponent("crow").path
        }
        return liveStableFallbackLinkPath()
    }

    /// The real `~/.local/share/crow/bin/crow`, whatever process this is.
    static func liveStableFallbackLinkPath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/crow/bin/crow").path
    }

    /// Point `link` at `target`, creating the parent directory as needed.
    /// Returns the **link** path once it resolves to an executable, `nil`
    /// otherwise. Idempotent; safe to call on every launch.
    ///
    /// Deliberate behaviors, all load-bearing:
    /// - A link already pointing at `target` is left alone rather than
    ///   unlink+relink'd — that window is one where a concurrently firing hook
    ///   sees ENOENT.
    /// - A **non-symlink** `crow` at that path is never replaced. We only ever
    ///   own symlinks here; a real file is the user's.
    /// - A target that *is* the link, or resolves through it, is refused and
    ///   the link left as it is. Pointing the link there would make it point at
    ///   itself, and every hook would fail with ELOOP (#1646).
    /// - With no usable target, only a link that no longer resolves is
    ///   removed. A working link is kept: having nothing better to point it at
    ///   is no reason to break it.
    ///
    /// All errors are logged and swallowed — this is best-effort and must never
    /// fail a launch.
    static func materializeCrowSymlink(at link: String, target resolved: String?) -> String? {
        let fm = FileManager.default
        let binDir = (link as NSString).deletingLastPathComponent
        trapIfWritingLiveLinkUnderTests(link)

        guard let target = resolved, fm.isExecutableFile(atPath: target) else {
            if fm.isExecutableFile(atPath: link) {
                if let resolved {
                    CrowLog.info("[ClaudeHookConfigWriter] app crow binary not executable at \(resolved) — keeping \(link) as it is")
                }
                return link
            }
            // Drop a link we can no longer back, so a broken pointer doesn't
            // shadow a working PATH install.
            if let attrs = try? fm.attributesOfItem(atPath: link),
               (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                try? fm.removeItem(atPath: link)
            }
            if let resolved {
                CrowLog.info("[ClaudeHookConfigWriter] app crow binary not executable at \(resolved) — skipping symlink")
            }
            return nil
        }

        // `target` is executable, so if its chain passes through `link` then
        // `link` already resolves to that executable: keep it.
        if symlinkChain(from: target).contains(canonicalLocation(link)) {
            CrowLog.info(
                "[ClaudeHookConfigWriter] refusing to point \(link) at \(target): it resolves"
                + " through the link itself, so the link would point at itself (#1646). Leaving it as it is.")
            return fm.isExecutableFile(atPath: link) ? link : nil
        }

        // Unlike Scaffolder, this can run against a dev root no scaffold pass
        // has touched yet (a `crow send` before the first boot scaffold), so
        // create the directory rather than assuming it.
        do {
            try fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)
        } catch {
            CrowLog.info("[ClaudeHookConfigWriter] could not create bin dir \(binDir): \(error.localizedDescription)")
            return nil
        }

        // Drive off attributesOfItem, not fileExists — the latter follows
        // symlinks, so a dangling `crow` link (target moved/deleted) looks
        // absent and we'd skip removal, then createSymbolicLink hits EEXIST.
        if let attrs = try? fm.attributesOfItem(atPath: link) {
            guard (attrs[.type] as? FileAttributeType) == .typeSymbolicLink else {
                CrowLog.info("[ClaudeHookConfigWriter] crow exists at \(link) but is not a symlink — leaving alone")
                return fm.isExecutableFile(atPath: link) ? link : nil
            }
            if (try? fm.destinationOfSymbolicLink(atPath: link)) == target {
                return link
            }
            try? fm.removeItem(atPath: link)
        }

        do {
            try fm.createSymbolicLink(atPath: link, withDestinationPath: target)
            return link
        } catch {
            CrowLog.info("[ClaudeHookConfigWriter] failed to symlink \(link) -> \(target): \(error.localizedDescription)")
            return nil
        }
    }

    /// Fail fast when a test process is about to create, retarget or remove a
    /// `crow` link inside the operator's home directory (ADR 0012, #1646).
    ///
    /// Every real dev root and the real stable fallback link live under home;
    /// test dev roots live under the temp directory. A test that gets here has
    /// found a way to the operator's real links, the way `resolveCrowBinary(
    /// devRoot: ConfigStore.loadDevRoot())` once did, and silently rewriting
    /// them is how the link ended up pointing at itself. Checked before any
    /// change, so tripping it costs the test run, never the link.
    private static func trapIfWritingLiveLinkUnderTests(_ link: String) {
        guard TestProcess.isRunning else { return }
        let location = canonicalLocation(link)
        func isInside(_ dir: String) -> Bool {
            let root = canonicalDirectory(dir)
            return location.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
        guard isInside(NSHomeDirectory()), !isInside(NSTemporaryDirectory()) else { return }
        fatalError("""
            A test tried to write the crow CLI link \(link), inside the operator's \
            home directory. That is a live link every hook command runs through \
            (#1646). Give the code under test a temp dev root, inject \
            `appCrowPath` / `stableFallbackLink`, or override the call site's \
            crow resolver (e.g. `SessionService.managerCrowBinary`). See ADR 0012.
            """)
    }

    /// The `crow` path to bake into a hook command (or any other file on disk).
    ///
    /// **Never returns a `.build/…` path.** A build product belongs to whichever
    /// worktree the running daemon was built in; when that worktree is reaped the
    /// command dies with it, every hook event fails in `/bin/sh` before `crow`
    /// runs, and the session silently records no telemetry. That is the root
    /// cause of #897, and — because a worktree session also loads its *main
    /// clone's* settings — one such command breaks every session on the repo
    /// (#915).
    ///
    /// Resolution order, each step a stable path that survives a rebuild:
    ///   1. `{devRoot}/.claude/bin/crow` (also on the agent's PATH)
    ///   2. `~/.local/share/crow/bin/crow`, for an unwritable or absent dev root
    ///   3. `appCrowBinary()`, but only when it is not itself a build product —
    ///      i.e. a real install on PATH or in a release `.app`
    ///   4. `nil`
    ///
    /// Returning `nil` means the caller writes no hook block at all. That costs
    /// telemetry for the session, but it is strictly better than writing a
    /// command that is already broken: a dangling block outlives the session,
    /// and every worktree of the repo inherits its errors. Deliberately not a
    /// `precondition` — crashing the daemon would be worse than either.
    ///
    /// `appCrowPath` and `stableFallbackLink` are injectable for tests, which
    /// must not write into the real `~/.local/share` (ADR 0012). Under a test
    /// process the default fallback link is already a temp path, and a write to
    /// any link under the home directory traps (#1646).
    public static func resolveCrowBinary(
        devRoot: String?, appCrowPath: String? = nil, stableFallbackLink: String? = nil
    ) -> String? {
        if let devRoot, let link = ensureCrowCLISymlink(devRoot: devRoot, appCrowPath: appCrowPath) {
            return link
        }
        let target = appCrowPath ?? appCrowBinary()
        let fallbackLink = stableFallbackLink ?? stableFallbackLinkPath()
        if let link = materializeCrowSymlink(at: fallbackLink, target: target) {
            CrowLog.info(
                "[ClaudeHookConfigWriter] \(devRoot ?? "<no dev root>")/.claude/bin is not usable"
                + " — writing hook commands against \(link) instead.")
            return link
        }
        // Both stable links failed. Only hand back the raw binary if it is one
        // that will still exist after the next rebuild.
        if let target, !target.contains("/.build/") {
            return target
        }
        CrowLog.error(
            "[ClaudeHookConfigWriter] no stable crow path available"
            + " (candidate \(target ?? "<none>") is a build product); writing no hook config."
            + " Check that \(devRoot ?? "<no dev root>")/.claude/bin or"
            + " \(fallbackLink) is writable.")
        return nil
    }
}
