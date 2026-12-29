import Foundation
import CrowCore

/// Installs the Crow ↔ OpenCode state bridge. OpenCode has **no**
/// command-based hook file like Claude Code's `settings.json` or Cursor's
/// `hooks.json`; instead it auto-loads JS/TS **plugins** from
/// `~/.config/opencode/plugins/` (global) and `<project>/.opencode/plugins/`
/// (per-project). Upstream globs `{plugin,plugins}` (`plugin.ts@v1.18.4:21`),
/// so either spelling loads; Crow's writer uses `plugins/`.
///
/// **Two scopes, one plugin body (CROW-831):**
///
///  - **Per-project (primary).** `writeHookConfig` writes
///    `<worktree>/.opencode/plugins/crow-hooks.js` with the Crow **session
///    UUID baked in**, so each worktree emits `crow hook-event --session
///    <uuid> …`. Resolution is exact — no cwd matching — which closes the
///    shared-`cwd` collision two sessions rooted at (or resolving to) the same
///    path could otherwise hit. Every Crow-launched OpenCode session
///    (`.work`/`.job`/`.review`) flows through `AgentLaunch` →
///    `writeHookConfig`, so all of them get a session-scoped plugin.
///
///  - **Global (fallback).** `installGlobalConfig` still writes a single
///    `<configHome>/plugins/crow-hooks.js` with **no** session UUID; it
///    resolves the session by matching the worktree `cwd` against registered
///    worktree paths (the same mechanism Codex's global hooks use). This
///    covers a `opencode` a user starts *by hand* in a terminal Crow didn't
///    auto-launch. To avoid **double emission** — OpenCode dedups plugins by
///    file URL, so the global and per-project files are distinct and *both*
///    load — the global plugin self-suppresses (returns no hooks) whenever a
///    per-project `crow-hooks.js` exists in the cwd. So in a Crow worktree only
///    the session-scoped plugin ever fires.
///
/// Both variants subscribe to OpenCode's `event` bus plus the
/// `tool.execute.before/after` and `permission.ask` hooks and shell out (via
/// Bun's `$`) to `crow hook-event --agent opencode --event <PascalName>`,
/// piping a JSON payload (`{ cwd, … }`) on stdin — the shape the crow server's
/// `hook-event` RPC expects.
///
/// The plugin maps OpenCode's event/hook vocabulary onto Crow's canonical
/// PascalCase names so `OpenCodeSignalSource` can share Claude/Codex/Cursor's
/// vocabulary verbatim. The `event.type` strings below were verified against
/// the `@opencode-ai/sdk` `Event` union and the `Hooks` interface in
/// `@opencode-ai/plugin` (CROW-545 review):
///
///   session.created           → SessionStart      (event bus)
///   tool.execute.before       → PreToolUse        (hook)
///   tool.execute.after        → PostToolUse       (hook)
///   session.status {idle}     → Stop              (event bus; "agent finished")
///   session.status {busy}     → UserPromptSubmit  (event bus; "turn started")
///   session.status {retry}    → (none — still busy; see below)
///   session.idle              → Stop              (deprecated fallback only)
///   permission.ask            → PermissionRequest (hook — see below)
///   session.error             → Notification      (event bus)
///
/// **`session.status`, not `session.idle` (CROW-1000).** Upstream deprecated
/// `session.idle` in favor of `session.status`, whose payload is
/// `{ sessionID, status: { type: "idle" | "busy" | "retry" } }`
/// (`packages/schema/src/session-status-event.ts` — `Idle` is literally marked
/// `// deprecated`). Two properties of the upstream publisher
/// (`packages/opencode/src/session/status.ts`) drive the plugin's shape, both
/// confirmed empirically against **opencode 1.18.5** (headless `opencode run`;
/// the events come off the same server bus the TUI uses, but the *interactive
/// TUI* pass is still the human re-check in CROW-1000):
///
///  1. **Both events fire, status first.** `SessionStatus.set` publishes
///     `session.status` and then, only when the type is `idle`, `session.idle`
///     — 246 µs apart in the probe. So a plugin that handles both naively emits
///     `Stop` twice per turn. The plugin therefore latches: once *any*
///     `session.status` arrives, this build speaks the modern event and the
///     deprecated `session.idle` is ignored. Older builds that never emit
///     `session.status` keep the `session.idle` path, so one plugin body works
///     across both eras with no version probe.
///  2. **`session.status` is published on every set, not only on changes** —
///     the probe recorded three consecutive `busy` events in a single turn. The
///     plugin tracks the last status per `sessionID` and acts only on
///     transitions, so one turn costs one `UserPromptSubmit` and one `Stop`
///     rather than a subprocess per internal status write.
///
/// `busy` earns its own mapping: it is the "turn started" edge OpenCode
/// otherwise never gave us. Before this, a session left `.done` only when its
/// first tool ran, so a turn that answered without calling a tool (or thought
/// for a while first) showed a stale `.done` card. `retry` is a *busy*
/// sub-state (a provider retry mid-turn), so it is normalized to `busy` for
/// transition bookkeeping and never mapped to `Stop` — treating it as "done"
/// would park the card on a turn that is still running.
///
/// **Subagent child sessions are dropped (CROW-1082).** OpenCode's bus is
/// per-*server* and `session.status` / `session.idle` carry only a `sessionID`
/// with no parent link, so before this fix a **subagent's** child session was
/// mapped onto this plugin's one Crow session UUID: the child going idle emitted
/// a `Stop` while the parent was still working (measured 1.9 s early on 1.18.5),
/// parking the card on `.done` mid-turn. `session.created` is the one event that
/// exposes the parent link (`info.parentID`), so the plugin records every child
/// session's id there and then **ignores that id's `session.status` /
/// `session.idle`** — only the **root** session (no `parentID`) drives the card,
/// and it also skips `SessionStart` for a child so a subagent never re-announces
/// the parent. Scoped to the premature-`.done` failure: a child's tool hooks
/// (`tool.execute.before`/`after`) still map to working state, which is correct
/// because the parent *is* working. See `docs/agent-harness-matrix.md` → Hook
/// async delivery.
///
/// Permission detection uses the **first-class `permission.ask` hook**, not a
/// bus `event.type`: the SDK `Event` union has no `permission.asked` literal
/// (only `permission.updated` / `permission.replied`), so keying off the bus
/// would silently no-op the "agent is blocked waiting on you" indicator. The
/// `permission.ask` hook fires exactly when OpenCode requests a decision; we
/// only observe it (never set `output.status`), so the user's/agent's choice
/// still stands.
///
/// **Two plugin generations (CROW-1332).** OpenCode 2 replaced the plugin API —
/// V1 implementations "do not run in V2" — and replaces the `opencode` binary in
/// place. Every write therefore probes the installed binary
/// (`OpenCodePluginGeneration`) and emits the matching body into the same
/// `crow-hooks.js`: `pluginSourceV1` below for `< 2.0.0`, `pluginSourceV2` for
/// `≥ 2.0.0`. The vocabulary Crow receives is the same either way.
///
/// **Off on the SDK runtime (crow#2037).** An SDK session's runner reads the
/// session's state from its own `opencode serve`, so this plugin would report
/// it a second time. The global file and a user's checked-out copy still load
/// there, so the V2 body returns before it registers anything when it runs
/// inside a server Crow's runner started (``sdkRuntimeCheck``). The V1 body
/// carries no check: the runner refuses OpenCode 1.
public struct OpenCodeHookConfigWriter: HookConfigWriter {

    private let generationResolver: @Sendable () -> OpenCodePluginGeneration

    /// `generation` overrides the per-write probe (tests). The default probes
    /// the binary `OpenCodeAgent` would launch, on every write — the probe is
    /// cached per binary fingerprint, so this costs a `stat` once warm and
    /// still catches an `opencode upgrade --major` under a running `crowd`.
    public init(generation: (@Sendable () -> OpenCodePluginGeneration)? = nil) {
        self.generationResolver = generation ?? { Self.detectInstalledGeneration() }
    }

    /// Probe the `opencode` Crow would launch and log the verdict. A failed
    /// probe keeps the V1 body (see `OpenCodePluginGeneration.forVersion`) and
    /// says so, rather than silently guessing.
    static func detectInstalledGeneration() -> OpenCodePluginGeneration {
        let binary = OpenCodeAgent().launchBinary()
        let (generation, version) = OpenCodePluginGeneration.detect(binary: binary)
        if version == nil {
            CrowLog.info("[OpenCode] could not read `\(binary ?? "opencode") --version`; writing the V1 state plugin")
        }
        return generation
    }

    // MARK: - HookConfigWriter Conformance (per-project plugin)

    /// Install `<worktreePath>/.opencode/plugins/crow-hooks.js` with
    /// `sessionID` baked in, so this worktree's OpenCode emits
    /// `crow hook-event --session <sessionID> …`. Idempotent — we own this
    /// single-purpose file and overwrite it wholesale, so there's nothing to
    /// merge. Called from the `AgentLaunch` path on every OpenCode launch.
    public func writeHookConfig(worktreePath: String, sessionID: UUID, crowPath: String) throws {
        let pluginsDir = Self.worktreePluginsDir(worktreePath)
        try FileManager.default.createDirectory(atPath: pluginsDir, withIntermediateDirectories: true)
        let pluginPath = (pluginsDir as NSString).appendingPathComponent(Self.pluginFileName)
        let content = Self.pluginSource(
            crowPath: crowPath, sessionID: sessionID, generation: generationResolver())
        try content.write(to: URL(fileURLWithPath: pluginPath), atomically: true, encoding: .utf8)
        // The plugin embeds the absolute `crow` path and the session UUID and
        // lives inside the user's git worktree, where an agent's `git add -A`
        // could stage it. A self-scoped `.gitignore` keeps our generated files
        // out of the index without touching OpenCode's own `.opencode/.gitignore`
        // (a level up, which upstream manages).
        Self.writeGitignore(inDir: pluginsDir)
    }

    /// Remove the per-project plugin from a worktree's `.opencode/plugins/`,
    /// leaving any user-authored files (plugins *and* a hand-written
    /// `.gitignore`) untouched. Best effort: removes our own `.gitignore` when
    /// it still carries exactly our content, and prunes the `plugins`/`.opencode`
    /// dirs when they're left empty (i.e. Crow created them), so tearing a
    /// session down leaves no trace — but never touches a file or directory that
    /// isn't ours.
    public func removeHookConfig(worktreePath: String) {
        let pluginsDir = Self.worktreePluginsDir(worktreePath)
        let pluginPath = (pluginsDir as NSString).appendingPathComponent(Self.pluginFileName)
        let fm = FileManager.default
        // Remove the plugin if it's still there — but don't early-return when it
        // isn't: a user who took the "safe to delete" header at its word and
        // removed `crow-hooks.js` by hand must not be left with an orphaned,
        // self-ignoring `.gitignore` that `git status` can't even surface.
        try? fm.removeItem(atPath: pluginPath)
        // Drop our `.gitignore` only if it still holds exactly our content — a
        // user may have replaced it with their own rules (same provenance
        // discipline as writeGitignore).
        let gitignorePath = (pluginsDir as NSString).appendingPathComponent(".gitignore")
        if (try? String(contentsOfFile: gitignorePath, encoding: .utf8)) == Self.gitignoreBody {
            try? fm.removeItem(atPath: gitignorePath)
        }
        Self.removeIfEmpty(pluginsDir)
        Self.removeIfEmpty((worktreePath as NSString).appendingPathComponent(".opencode"))
    }

    // MARK: - Global Configuration (fallback)

    /// Install or refresh `<configHome>/plugins/crow-hooks.js`. `configHome`
    /// is OpenCode's config dir (default `~/.config/opencode`, honoring
    /// `XDG_CONFIG_HOME`). Idempotent — we own this single-purpose file and
    /// overwrite it wholesale on every launch. The global plugin carries no
    /// session UUID and self-suppresses when a per-project plugin is present
    /// (see the type doc), so it only ever fires for hand-started sessions.
    ///
    /// `generation` defaults to probing the installed binary, like the
    /// per-project write. The global file is written once per `crowd` launch,
    /// so an upgrade under a running daemon leaves it stale until the next
    /// restart — acceptable for a fallback that only covers hand-started
    /// sessions; every Crow-launched session rewrites its per-project plugin.
    public static func installGlobalConfig(
        configHome: String,
        crowPath: String,
        generation: OpenCodePluginGeneration? = nil
    ) throws {
        let pluginsDir = globalPluginsDir(configHome)
        try FileManager.default.createDirectory(atPath: pluginsDir, withIntermediateDirectories: true)
        let pluginPath = (pluginsDir as NSString).appendingPathComponent(pluginFileName)
        let content = pluginSource(
            crowPath: crowPath, sessionID: nil,
            generation: generation ?? detectInstalledGeneration())
        try content.write(to: URL(fileURLWithPath: pluginPath), atomically: true, encoding: .utf8)
    }

    // MARK: - Plugin Source

    static let pluginFileName = "crow-hooks.js"

    /// JavaScript that is true inside an `opencode serve` Crow's runner
    /// started. The runner names its own plugin's settings in
    /// `CROW_OPENCODE_RUNTIME`; that plugin (`agent-runtime/opencode-plugin.mjs`)
    /// deletes the variable as it loads and leaves the symbol in its place, so
    /// one of the two is there whichever plugin loads first. A runtime test
    /// keeps the names equal.
    static let sdkRuntimeCheck =
        #"Boolean(process.env.CROW_OPENCODE_RUNTIME || globalThis[Symbol.for("crow.opencode.runtime")])"#

    /// `<configHome>/plugins` — the global config home already ends at
    /// `…/opencode`, so no `.opencode` segment is added.
    private static func globalPluginsDir(_ configHome: String) -> String {
        (configHome as NSString).appendingPathComponent("plugins")
    }

    /// `<worktree>/.opencode/plugins` — per-project scope adds the `.opencode`
    /// segment OpenCode discovers project config/plugins under.
    private static func worktreePluginsDir(_ worktree: String) -> String {
        let opencodeDir = (worktree as NSString).appendingPathComponent(".opencode")
        return (opencodeDir as NSString).appendingPathComponent("plugins")
    }

    private static func removeIfEmpty(_ dir: String) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: dir), contents.isEmpty else { return }
        try? fm.removeItem(atPath: dir)
    }

    /// The exact body Crow writes to `.opencode/plugins/.gitignore`. A single
    /// source of truth so `writeGitignore` and `removeHookConfig` agree on what
    /// "ours" means when deciding whether it's safe to write/delete.
    static let gitignoreBody = """
    # Crow-generated — safe to delete.
    \(pluginFileName)
    .gitignore
    """

    /// Write a self-scoped `.gitignore` into `dir` that ignores Crow's generated
    /// plugin (and the `.gitignore` itself), so an agent's `git add -A` in the
    /// worktree never stages them. `.opencode/plugins/` is the *user's*
    /// directory (their own plugins live there), so this never clobbers a
    /// pre-existing `.gitignore` — it writes only into an empty slot or over our
    /// own previous body. Idempotent; best effort.
    private static func writeGitignore(inDir dir: String) {
        let path = (dir as NSString).appendingPathComponent(".gitignore")
        if let existing = try? String(contentsOfFile: path, encoding: .utf8),
           existing != gitignoreBody {
            // A `.gitignore` we didn't write (user's own rules) — leave it.
            return
        }
        try? gitignoreBody.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
    }

    /// The JS plugin body, with `crowPath` baked in as a string literal
    /// (mirrors how Cursor bakes `crowPath` into its `hooks.json` commands).
    /// Written as plain `.js` so it needs no `@opencode-ai/plugin` types or a
    /// build step — OpenCode runs it directly on Bun.
    ///
    /// When `sessionID` is non-nil the emit carries `--session <uuid>` (exact
    /// resolution, per-project scope). When nil the emit omits it and the
    /// server resolves by cwd match (global fallback scope), and the plugin
    /// self-suppresses if a per-project plugin exists in the cwd.
    static func pluginSource(
        crowPath: String,
        sessionID: UUID? = nil,
        generation: OpenCodePluginGeneration = .v1
    ) -> String {
        switch generation {
        case .v1: return pluginSourceV1(crowPath: crowPath, sessionID: sessionID)
        case .v2: return pluginSourceV2(crowPath: crowPath, sessionID: sessionID)
        }
    }

    /// The V1 function plugin (OpenCode `< 2.0.0`). See the type doc for the
    /// event mapping, the `session.status` latch (CROW-1000) and the child
    /// filter (CROW-1082).
    static func pluginSourceV1(crowPath: String, sessionID: UUID?) -> String {
        let crow = jsStringLiteral(crowPath)
        let session = jsStringLiteral(sessionID?.uuidString ?? "")
        let scopeNote = sessionID != nil
            ? "session-scoped (UUID baked in below)"
            : "global fallback (resolves by cwd; defers to a per-project plugin)"
        return """
        // Crow ↔ OpenCode hook bridge — auto-generated by Crow (safe to delete).
        // Scope: \(scopeNote).
        // Forwards OpenCode lifecycle events to the running Crow app so session
        // cards reflect agent state. Regenerated on every Crow launch.
        //
        // Each emit pipes a JSON payload ({ cwd, ... }) to `crow hook-event`.
        // With a session UUID we pass `--session <uuid>` so the crow server
        // resolves the session exactly; without one it matches `cwd` against
        // registered worktree paths.
        const CROW = \(crow);
        const SESSION = \(session);

        // Does this OpenCode build speak `session.status`? Upstream publishes
        // BOTH `session.status {idle}` and the deprecated `session.idle` on the
        // same turn end (status first, ~246µs earlier on 1.18.5), so handling
        // both unconditionally would emit Stop twice. Latch on the first
        // `session.status` we see and ignore `session.idle` from then on; a
        // build old enough to never emit `session.status` keeps the fallback.
        let sawSessionStatus = false;

        // Last status type per sessionID. `session.status` is published on
        // every internal status write, not only on changes (three consecutive
        // `busy` events in one observed turn), so we act on transitions only.
        // Absent means idle — matching upstream, which deletes the entry when a
        // session goes idle.
        const lastStatus = new Map();

        // sessionIDs of subagent CHILD sessions. OpenCode's bus is per-server
        // and `session.status`/`session.idle` carry only a `sessionID` with no
        // parent link, so a child going idle would mark the parent's card
        // `.done` mid-turn. `session.created` is the one event carrying
        // `info.parentID`, so we record every child there and drop its
        // status/idle events below — only the root session drives the card.
        const childSessions = new Set();

        async function emit($, cwd, event, extra) {
          try {
            const payload = JSON.stringify(Object.assign({ cwd }, extra || {}));
            if (SESSION) {
              await $`echo ${payload} | ${CROW} hook-event --session ${SESSION} --agent opencode --event ${event}`.quiet();
            } else {
              await $`echo ${payload} | ${CROW} hook-event --agent opencode --event ${event}`.quiet();
            }
          } catch (_) {
            // Fire-and-forget: a hook failure (e.g. Crow not running) must
            // never disrupt OpenCode.
          }
        }

        export const CrowHooks = async ({ directory, worktree, $ }) => {
          // Prefer the git worktree path — that's what Crow registers and
          // matches on. Fall back to the process cwd.
          const cwd = worktree || directory;
          // Global fallback only: if this worktree has a session-scoped Crow
          // plugin, defer to it. OpenCode loads both (they are distinct file
          // URLs), so without this guard the same event would emit twice.
          if (!SESSION) {
            try {
              if (await Bun.file(cwd + "/.opencode/plugins/crow-hooks.js").exists()) {
                return {};
              }
            } catch (_) {
              // Bun.file unavailable / unreadable — fall through and emit.
            }
          }
          return {
            event: async ({ event }) => {
              switch (event.type) {
                case "session.created": {
                  // A subagent runs as a CHILD session on the same per-server
                  // bus. `info.parentID` is the only place the parent link is
                  // exposed, so record child ids here and drop their lifecycle
                  // events below. Root sessions (no parentID) alone drive the
                  // card — and a child never re-announces via SessionStart.
                  const info = (event.properties && event.properties.info) || {};
                  if (info.parentID) {
                    childSessions.add(info.id);
                    break;
                  }
                  await emit($, cwd, "SessionStart", { source: "startup" });
                  break;
                }
                case "session.status": {
                  // Canonical idle/busy signal (`session.idle` is deprecated).
                  sawSessionStatus = true;
                  const props = event.properties || {};
                  const id = props.sessionID || "";
                  // A subagent's status must never move the parent's card: its
                  // idle would falsely mark it `.done`. Drop after the latch
                  // above so a child-only status still disables the deprecated
                  // `session.idle` fallback.
                  if (childSessions.has(id)) break;
                  const raw = (props.status && props.status.type) || "";
                  // `retry` is a busy sub-state (provider retry mid-turn), NOT a
                  // finished turn — fold it into `busy` so a busy→retry→busy
                  // round trip stays one working stretch and never reads as done.
                  const state = raw === "retry" ? "busy" : raw;
                  // Absent = idle, so the first `busy` of a turn is a transition.
                  const prev = lastStatus.get(id) || "idle";
                  if (prev === state) break;
                  if (state === "idle") {
                    lastStatus.delete(id);
                    // OpenCode has finished the turn and is waiting on the user.
                    await emit($, cwd, "Stop");
                  } else {
                    lastStatus.set(id, state);
                    if (state === "busy") {
                      // Turn started — the only "agent began working" edge
                      // OpenCode gives us. Without it a session stays `.done`
                      // until its first tool call. An unrecognized future state
                      // is recorded but emits nothing.
                      await emit($, cwd, "UserPromptSubmit");
                    }
                  }
                  break;
                }
                case "session.idle": {
                  // Deprecated upstream, and emitted alongside
                  // `session.status {idle}` on builds that have it — so only
                  // act on it when this build never spoke `session.status`.
                  // Same child guard as `session.status`: a subagent's idle
                  // must not mark the parent's card done.
                  const id = (event.properties && event.properties.sessionID) || "";
                  if (childSessions.has(id)) break;
                  if (!sawSessionStatus) await emit($, cwd, "Stop");
                  break;
                }
                case "session.error":
                  await emit($, cwd, "Notification", { message: "Session error" });
                  break;
              }
            },
            "permission.ask": async (_input, _output) => {
              // First-class permission hook — the SDK Event union has no
              // matching bus type, so keying off `event.type` would silently
              // no-op. This fires when OpenCode asks for a decision (agent is
              // now blocked). Observe only: we never set `_output.status`, so
              // the user's/agent's choice stands.
              // Ordering (#903): permission.ask fires BEFORE tool.execute.before,
              // so PermissionRequest is emitted ahead of PreToolUse. Under the
              // fire-and-forget apply-order caveat (docs/agent-harness-matrix.md)
              // that means an inversion lands on the correct final state and
              // self-heals — OpenCode is not exposed to the non-self-healing
              // permission-badge case Claude is.
              await emit($, cwd, "PermissionRequest");
            },
            "tool.execute.before": async (input) => {
              await emit($, cwd, "PreToolUse", { tool_name: (input && input.tool) || "unknown" });
            },
            "tool.execute.after": async (input) => {
              await emit($, cwd, "PostToolUse", { tool_name: (input && input.tool) || "unknown" });
            },
          };
        };

        """
    }

    /// The V2 object plugin (OpenCode `≥ 2.0.0`, CROW-1332). Same Crow
    /// vocabulary as V1; every V2 fact below was read from the `v2.0.32`
    /// source, not the migration guide.
    ///
    /// **Shape.** V2 decodes the module's *default export* as `{ id, setup }`
    /// (`packages/core/src/plugin/module.ts`); `Plugin.define` is an identity
    /// helper (`packages/plugin/src/promise/plugin.ts`), so a plain object needs
    /// no `@opencode/plugin` import and still loads as plain `.js`
    /// (`PluginSourceDirectory.discover` admits `.js` and `.ts` in
    /// `.opencode/{plugin,plugins}/`). `$` is gone — V2 says to bring your own
    /// process API — so the bridge spawns `crow` with `node:child_process`,
    /// which both Bun and Node hosts provide.
    ///
    /// **Done is `session.execution.*`, not `session.idle`.** The V2 migration
    /// guide's example still keys off `session.idle`, but nothing in V2 core
    /// publishes `session.status` or `session.idle` — the schemas survive only
    /// in the public-event inventory. The V2 TUI derives running/idle from
    /// `session.execution.started` and `session.execution.succeeded | failed |
    /// interrupted` (`packages/client/src/solid/data.ts`), so the plugin does too:
    ///
    ///   session.created (root)            → SessionStart
    ///   session.execution.started         → UserPromptSubmit
    ///   session.execution.succeeded       → Stop
    ///   session.execution.failed          → Stop
    ///   session.execution.interrupted     → Stop  (reason `user` / `inactivity`)
    ///                                       — each only for the root, and only
    ///                                       when no background work is still
    ///                                       running (CROW-1464, below)
    ///   session.execution.interrupted     → (none) reason `superseded` — a new
    ///                                       execution replaces it, so a `.done`
    ///                                       here would complete a job mid-turn;
    ///                                       reason `shutdown` — the server is
    ///                                       going away, not the turn finishing
    ///   permission.asked                  → PermissionRequest (bus event; V2's
    ///                                       `permission.evaluate` hook fires for
    ///                                       every evaluation, including allows)
    ///   tool hook execute.before / after  → PreToolUse / PostToolUse
    ///
    /// **Event shape.** V2 payloads are `{ id, type, created, data, location? }`
    /// — `data`, not V1's `properties`. A plugin's `ctx.event.subscribe()` is
    /// filtered to its own location (`bus.ts` `local`), so a per-worktree plugin
    /// on the shared background server sees its worktree's sessions, not every
    /// session the server owns.
    ///
    /// **Child sessions (CROW-1082 on V2).** `session.created` carries
    /// `data.parentID`; children are recorded there and their execution events
    /// dropped, so a subagent finishing never parks the parent on `.done`. V2
    /// reloads a plugin when its file changes — and Crow rewrites this file on
    /// every launch — so the in-memory set can miss a child created before the
    /// reload. An execution event for an id the plugin has never seen is
    /// therefore resolved with `ctx.session.get({ sessionID })` before it may
    /// move the card.
    ///
    /// **Background subagents (CROW-1464).** From OpenCode **2.3.0** every
    /// subagent runs in the background (anomalyco/opencode#63382): the tool
    /// returns a child `sessionID` at once, the root's execution ends while the
    /// child is still working, and each child report wakes the root for a new
    /// execution. So a root `session.execution.succeeded` is no longer "done".
    /// The plugin decides a root ending in two layers, and never emits `Stop`
    /// while either says work is outstanding:
    ///
    ///  1. **`experimental.idle` (primary, ≥ 2.2.1, #59437).** Registered via
    ///     `ctx.session.hook`, it runs inside the drain just before a session
    ///     goes idle — before `succeeded` is published — with `background`: the
    ///     work still running for the session or its descendants. The report is
    ///     cleared on every `execution.started`, so only a report from *this*
    ///     execution counts. A fresh report decides a `succeeded`: any entry
    ///     other than `kind: "shell"` holds `Stop` (an unknown future kind holds
    ///     too). That includes 2.4.0's `video` (CROW-1522): a video job is
    ///     finite (the provider poll gives up 2h after submission), a restart
    ///     re-tracks it, and its notice wakes the session. Shells are excluded on purpose, like upstream's own TUI "done"
    ///     (`feature-plugins/system/notifications.ts`): a dev server or watcher
    ///     never finishes, so counting it would hold the card on working forever.
    ///  2. **Tracked children (fallback, stable events only).** A child counts
    ///     as running from its `session.created` (or any `execution.started`)
    ///     until it ends an execution. This decides every ending the hook does
    ///     not report — `failed` and `interrupted` (the hook skips both; on
    ///     2.3.0 Escape no longer cancels children), a `succeeded` with no fresh
    ///     report (hook missing, renamed, or the plugin reloaded mid-turn) — and
    ///     holds `Stop` while any tracked child is running. An automation's
    ///     `ses_aut_*` run child is never tracked: it reports to no one, so
    ///     nothing would release the hold (CROW-1522).
    ///
    /// A held ending emits nothing: the card stays where the turn left it
    /// (working, or `.waiting` on a child's permission prompt). The child's
    /// report wakes the root, whose next execution ends with an empty
    /// `background` and emits the `Stop`. Below 2.3.0 a parent's execution spans
    /// its foreground children, so both layers report nothing outstanding at the
    /// root's end and behaviour is unchanged.
    ///
    /// **Ids differ per scope.** V2 registers plugins by `id` and keeps only
    /// the first occurrence — later ones fail as `Duplicate plugin ID`
    /// (`packages/core/src/plugin/supervisor.ts`) — and loads the global config
    /// dir before the project's `.opencode`. V1 deduped by file URL, so both
    /// files loaded and the global one self-suppressed; with one shared id on V2
    /// the global file would win, self-suppress, and leave the session dark. So
    /// the per-project body is `crow-hooks` and the global body
    /// `crow-hooks-global`; self-suppression stays on the global body only.
    ///
    /// **Fail closed.** If `ctx.event.subscribe` is missing, throws, or its
    /// stream ends without Crow aborting it, the plugin emits
    /// `BridgeUnavailable`, which `OpenCodeSignalSource` maps to `.waiting` with
    /// a notification — the session asks for attention instead of sitting on a
    /// card that looks healthy. It deliberately does **not** emit `Stop` or
    /// `Notification`: both can reach `.done`, and `.done` completes a job
    /// (ADR 0015). A module V2 cannot load at all never runs, so that case is
    /// covered by the version gate in front of this body.
    static let v2ProjectPluginID = "crow-hooks"
    static let v2GlobalPluginID = "crow-hooks-global"

    /// **Automations off for `.job` / `.review` (CROW-1526).** OpenCode
    /// **2.4.0** automations (#65296) let the model schedule work. A `prompt`
    /// automation targets the creating session, the scheduler runs on the
    /// shared background server, and deleting the session does not delete the
    /// automation. So a woken `.job` keeps working after `JobScheduler` has
    /// marked it `.completed`, and a `.review` clone (attacker-controlled)
    /// could leave timers behind. `.work` sessions and Managers keep them,
    /// because someone is watching.
    ///
    /// The per-project V2 plugin removes every tool in the `automation`
    /// namespace with `ctx.tool.transform`. The model and Code Mode
    /// (`tools.automation.*`) both read the same registry, so the tools vanish
    /// from both. Verified on a live **v2.4.2** server: the removal holds when
    /// a repo `opencode.json`, `opencode.jsonc` or `.opencode/opencode.jsonc`
    /// sets `"automations": true` and the config reloads, and a second
    /// worktree of the same project keeps its tools.
    ///
    /// The plugin gets the kind from `crow get-session` at setup, so
    /// `HookConfigWriter` stays kind-free across adapters. It registers the
    /// removal first and drops it (`ctx.tool.reload()`) only when Crow answers
    /// a kind in this list. If the lookup fails or returns any other kind, the
    /// tools stay off.
    ///
    /// The global fallback plugin (hand-started sessions) never removes them.
    /// This does not gate the scheduler or the server's `automation.*` routes,
    /// which only the `automations` config key does. A Crow-owned
    /// `.opencode/opencode.jsonc` was rejected: it is the very file a repo can
    /// track (it outranks `.opencode/opencode.json` and the root files), so
    /// Crow would have to overwrite a tracked, attacker-controllable file.
    static let sessionKindsKeepingAutomations: [SessionKind] = [.work, .manager]

    static func pluginSourceV2(crowPath: String, sessionID: UUID?) -> String {
        let crow = jsStringLiteral(crowPath)
        let session = jsStringLiteral(sessionID?.uuidString ?? "")
        let scopeNote = sessionID != nil
            ? "session-scoped (UUID baked in below)"
            : "global fallback (resolves by cwd; defers to a per-project plugin)"
        let pluginID = jsStringLiteral(sessionID != nil ? v2ProjectPluginID : v2GlobalPluginID)
        let keepsAutomations = "["
            + sessionKindsKeepingAutomations.map { jsStringLiteral($0.rawValue) }.joined(separator: ", ")
            + "]"
        return """
        // Crow ↔ OpenCode hook bridge — auto-generated by Crow (safe to delete).
        // Plugin API: OpenCode 2 (`export default { id, setup }`).
        // Scope: \(scopeNote).
        // Forwards OpenCode lifecycle events to the running Crow app so session
        // cards reflect agent state. Regenerated on every Crow launch.
        import { spawn } from "node:child_process";
        import { existsSync } from "node:fs";

        const CROW = \(crow);
        const SESSION = \(session);

        // Spawn `crow hook-event`, piping a JSON payload ({ cwd, ... }) on
        // stdin. Resolves once crow exits, so events reach Crow in order.
        // Fire-and-forget: a failure (e.g. Crow not running) never disrupts
        // OpenCode.
        function emit(cwd, event, extra) {
          return new Promise((resolve) => {
            try {
              const args = SESSION
                ? ["hook-event", "--session", SESSION, "--agent", "opencode", "--event", event]
                : ["hook-event", "--agent", "opencode", "--event", event];
              const child = spawn(CROW, args, { stdio: ["pipe", "ignore", "ignore"] });
              child.on("error", () => resolve());
              child.on("close", () => resolve());
              child.stdin.on("error", () => {});
              child.stdin.end(JSON.stringify(Object.assign({ cwd }, extra || {})));
            } catch (_) {
              resolve();
            }
          });
        }

        // Session kinds that keep OpenCode automations: someone is watching.
        const KEEPS_AUTOMATIONS = \(keepsAutomations);

        // This session's Crow kind from `crow get-session`, or null when Crow
        // can't say (not running, slow, unparsable output).
        function sessionKind() {
          return new Promise((resolve) => {
            let out = "";
            let settled = false;
            let timer;
            const finish = (kind) => {
              if (settled) return;
              settled = true;
              clearTimeout(timer);
              resolve(kind);
            };
            try {
              const child = spawn(CROW, ["get-session", "--session", SESSION], { stdio: ["ignore", "pipe", "ignore"] });
              timer = setTimeout(() => {
                try { child.kill(); } catch (_) {}
                finish(null);
              }, 30000);
              child.stdout.on("data", (chunk) => { out += chunk; });
              child.on("error", () => finish(null));
              child.on("close", (code) => {
                if (code !== 0) return finish(null);
                try {
                  const kind = JSON.parse(out).kind;
                  finish(typeof kind === "string" ? kind : null);
                } catch (_) {
                  finish(null);
                }
              });
            } catch (_) {
              finish(null);
            }
          });
        }

        export default {
          // Distinct per scope: V2 keeps the first plugin with a given id and
          // fails the rest as duplicates, and loads the global config dir first.
          id: \(pluginID),
          async setup(ctx) {
            // A server Crow's SDK runner started: the runner reports this
            // session's state itself.
            if (\(sdkRuntimeCheck)) return;
            const location = (ctx && ctx.location) || {};
            const cwd = location.directory || process.cwd();
            // Global fallback only: defer to a session-scoped Crow plugin in
            // this worktree, or every event would emit twice.
            if (!SESSION) {
              try {
                if (existsSync(cwd + "/.opencode/plugins/crow-hooks.js")) return;
              } catch (_) {
                // Unreadable — fall through and emit.
              }
            }

            // Automations (OpenCode >= 2.4.0) are off for Crow `.job` and
            // `.review` sessions (CROW-1526): a `prompt` automation wakes this
            // session from the shared server's scheduler after Crow has called a
            // job done, and a review clone is attacker-controlled. Removing the
            // `automation` tools takes them out of Code Mode too. The removal is
            // registered first and kept until Crow answers `work` or `manager`,
            // so no turn sees the tools while the kind is unknown. A failed
            // lookup keeps them off.
            if (SESSION && ctx && ctx.tool && typeof ctx.tool.transform === "function") {
              let keepAutomations = false;
              try {
                await ctx.tool.transform((editor) => {
                  if (keepAutomations) return;
                  for (const tool of editor.list()) {
                    if (tool && tool.options && tool.options.namespace === "automation") editor.remove(tool.id);
                  }
                });
                void sessionKind().then(async (kind) => {
                  if (!KEEPS_AUTOMATIONS.includes(kind)) return;
                  keepAutomations = true;
                  try {
                    await ctx.tool.reload();
                  } catch (_) {
                    // No reload: the tools come back on the next plugin load.
                  }
                });
              } catch (_) {
                // Transform API unavailable: nothing to remove on this build.
              }
            }

            // Fail closed: the bridge is how Crow sees `.done`. If it can't
            // observe the session, say so as an attention state — never as
            // Stop/Notification, which can mark a job finished.
            const unavailable = (reason) =>
              emit(cwd, "BridgeUnavailable", { message: "OpenCode state bridge unavailable: " + reason });
            if (!ctx || !ctx.event || typeof ctx.event.subscribe !== "function") {
              await unavailable("this OpenCode build has no ctx.event.subscribe");
              return;
            }

            // true = root session, false = subagent child. Children are dropped
            // so a subagent's end never marks the parent done (CROW-1082).
            const roots = new Map();
            async function isRoot(id) {
              if (!id) return false;
              if (roots.has(id)) return roots.get(id);
              // Unseen id: this plugin reloaded after the session was created
              // (Crow rewrites this file on every launch). Ask the server.
              try {
                const res = await ctx.session.get({ sessionID: id });
                const info = (res && res.data) || res || {};
                const root = !info.parentID;
                roots.set(id, root);
                return root;
              } catch (_) {
                // Lookup failed: count it as the root, uncached, so the card
                // still moves; the next event retries the lookup.
                return true;
              }
            }

            // Background work (CROW-1464). From OpenCode 2.3.0 subagents always
            // run in the background: the root's execution ends while its
            // children work, and each child's report wakes it again. So a root
            // ending is only `Stop` when nothing it waits on is still running.
            //
            // Children counted as running: from `session.created` (or any
            // `execution.started`) until they end an execution. Stable events
            // only, so this still works when the hook below is missing.
            const runningChildren = new Set();
            // sessionID -> true when this execution's `experimental.idle`
            // listed work that will wake the session again. Cleared on every
            // `execution.started`, so only a report from the current execution
            // is trusted.
            const idleReports = new Map();
            // Shells never finish when they are a dev server or a watcher, so
            // they don't hold the card (upstream's own TUI "done" skips them
            // too). Every other kind — subagent, codemode, image, video (2.4.0,
            // bounded by the provider's 2h deadline), or one added later —
            // reports back and wakes the session.
            const holdsDone = (work) => !work || work.kind !== "shell";
            // An automation's `{ subagent }` run (OpenCode >= 2.4.0) is a child
            // `ses_aut_*` session that finishes quietly: it never reports to
            // or wakes its parent (`Automation.isRunSession`). Counting it as
            // running would hold a root ending that no later turn releases.
            const automationRun = (id) => typeof id === "string" && id.startsWith("ses_aut_");

            // `experimental.idle` runs inside the drain just before a session
            // goes idle, before `session.execution.succeeded` is published. It
            // is experimental (OpenCode >= 2.2.1), so it is feature-detected;
            // without it, the tracked children above decide alone. Never
            // throws: a failing session hook fails the execution.
            if (ctx.session && typeof ctx.session.hook === "function") {
              try {
                await ctx.session.hook("experimental.idle", (input) => {
                  try {
                    const id = input && input.sessionID;
                    if (!id || !Array.isArray(input.background)) return;
                    idleReports.set(id, input.background.some(holdsDone));
                  } catch (_) {
                    // A malformed report is no report: the fallback decides.
                  }
                });
              } catch (_) {
                // Hook unavailable or renamed: the fallback decides.
              }
            }

            // A root execution ended. Emit Stop only when nothing it waits on
            // is still running; otherwise emit nothing and let the report that
            // wakes the root end a later execution. Never Stop on doubt.
            async function rootEnded(id, outcome) {
              // The hook does not run after a failure or an interruption, so a
              // report only speaks for a `succeeded`.
              const holding = outcome === "succeeded" ? idleReports.get(id) : undefined;
              idleReports.delete(id);
              if (holding === true) return;
              if (holding === undefined && runningChildren.size > 0) return;
              await emit(cwd, "Stop");
            }

            async function handle(event) {
              const data = (event && event.data) || {};
              switch (event && event.type) {
                case "session.created": {
                  if (data.parentID) {
                    roots.set(data.sessionID, false);
                    // A background subagent is working from creation: its own
                    // `execution.started` can trail the parent's ending.
                    if (data.sessionID && !automationRun(data.sessionID)) runningChildren.add(data.sessionID);
                    break;
                  }
                  roots.set(data.sessionID, true);
                  await emit(cwd, "SessionStart", { source: "startup" });
                  break;
                }
                case "session.execution.started":
                  // Before any await: a slow `isRoot` lookup must not let this
                  // execution's idle report land first and then be cleared.
                  idleReports.delete(data.sessionID);
                  if (await isRoot(data.sessionID)) {
                    await emit(cwd, "UserPromptSubmit");
                  } else if (data.sessionID && !automationRun(data.sessionID)) {
                    runningChildren.add(data.sessionID);
                  }
                  break;
                case "session.execution.succeeded":
                case "session.execution.failed":
                  if (await isRoot(data.sessionID)) {
                    await rootEnded(data.sessionID, event.type.slice("session.execution.".length));
                  } else {
                    runningChildren.delete(data.sessionID);
                  }
                  break;
                case "session.execution.interrupted":
                  // `superseded`: a new execution replaces this one, so the turn
                  // is still running.
                  if (data.reason === "superseded") break;
                  if (!(await isRoot(data.sessionID))) {
                    runningChildren.delete(data.sessionID);
                    break;
                  }
                  // `shutdown`: the server is stopping, not the turn finishing.
                  if (data.reason === "shutdown") break;
                  await rootEnded(data.sessionID, "interrupted");
                  break;
                case "permission.asked":
                  // The agent is blocked on a user decision. Observe only.
                  await emit(cwd, "PermissionRequest");
                  break;
              }
            }

            const controller = new AbortController();
            void (async () => {
              try {
                for await (const event of ctx.event.subscribe({ signal: controller.signal })) {
                  try {
                    await handle(event);
                  } catch (_) {
                    // One bad event must not stop the bridge.
                  }
                }
                if (!controller.signal.aborted) await unavailable("event stream ended");
              } catch (_) {
                if (!controller.signal.aborted) await unavailable("event stream failed");
              }
            })();

            // Tool hooks are additive (working-state detail); a build without
            // them still reports done via the event stream above.
            try {
              await ctx.tool.hook("execute.before", (event) =>
                emit(cwd, "PreToolUse", { tool_name: (event && event.tool) || "unknown" }));
              await ctx.tool.hook("execute.after", (event) =>
                emit(cwd, "PostToolUse", { tool_name: (event && event.tool) || "unknown" }));
            } catch (_) {
              // Hook registration unavailable — keep the event bridge.
            }

            return () => controller.abort();
          },
        };

        """
    }

    /// Escape a path for embedding inside a JS double-quoted string literal.
    /// Paths won't normally contain quotes/backslashes, but escape defensively.
    private static func jsStringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
