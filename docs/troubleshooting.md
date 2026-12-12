# Troubleshooting

## Build Issues

| Problem                                                  | Solution                                                                 |
| -------------------------------------------------------- | ------------------------------------------------------------------------ |
| `swift build` fails on missing `BuildInfo`               | Use `make build` — it generates build info before compiling. Bare `swift build` only works after an initial `make build`. |
| `make build` fails partway through                       | Run `make clean-all && make build` to force a clean rebuild. |

## Runtime Issues

| Problem                                                  | Solution                                                                 |
| -------------------------------------------------------- | ------------------------------------------------------------------------ |
| `crow` CLI: "Connection refused"                         | A server must be listening on `~/.local/share/crow/crow.sock`. That's the `crowd` daemon (`make daemon-run`, or run `crowd` with defaults). A "connection refused" (vs "no such file") means the socket file is stale — start `crowd` and it reclaims it. As of CROW-1220 the CLI then retries loopback `POST /rpc` (`http://127.0.0.1:8787/rpc`, override with `CROW_HTTP_URL` / `CROW_HTTP_PORT`) so a sandboxed Cursor agent can still reach a live daemon. If both fail, `crowd` is not reachable. As of #234, `crow hook-event` is a silent no-op when nothing is listening, so non-Crow `claude` sessions no longer log noise. |
| GitHub API errors / empty issue list                     | Check auth: `gh auth status`. Ensure scopes include `repo`, `read:org`, `project`. If missing, run `gh auth refresh -s project,read:org,repo`. |
| `INSUFFICIENT_SCOPES` in `[IssueTracker]` stderr         | Run `gh auth refresh -s project`. **`read:project` is NOT sufficient** — the write `project` scope is required to update ticket status via `updateProjectV2ItemFieldValue`. See `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift`. |
| Ticket stays "Backlog" when starting a session           | Same as above — the session-start transition (`crow transition-ticket --to inProgress`, called by `setup.sh`) requires the write `project` scope |
| Terminal not starting                                    | Check stderr for `[TmuxBackend]` or `[XTermSurfaceView]` messages. Managed terminals run on tmux; if one is stuck, close and reopen it from the session detail header, or use the on-terminal Retry affordance after a readiness timeout. |
| tmux backend not starting                                | tmux is required for managed terminals (#303). If tmux is missing or < 3.3, Crow surfaces a launch alert with a `brew install tmux` hint and managed terminals won't render until tmux is installed. Verify with `tmux -V`, then relaunch Crow. |
| Issue tracker shows no tickets                           | Verify `gh auth status` shows `repo`, `read:org`, `project` scopes       |
| GitLab tickets missing                                   | Run `glab auth status --hostname <your-host>`; ensure `GITLAB_HOST` matches what's in `{devRoot}/.claude/config.json`. After #215, Crow silently skips GitLab candidates whose host can't be determined instead of failing the whole reconcile pass — check the workspace's `host` field if a repo isn't being polled. |
| GitLab nested-group repo fails to fetch                  | Slug parsing was widened in #233 to preserve nested paths like `big-bang/product/packages/elasticsearch-kibana`. If a fetch still fails, run `glab repo view <full-path>` from inside the worktree to confirm the slug, and check `glab auth status --hostname <host>`. |
| SDK session won't start, keeps stopping, or fell back to the terminal | See [The SDK runtime → Troubleshooting](agent-runtime.md#troubleshooting): `crow agents runtime-status` checks Node, Claude Code and the bundle, and each runner logs to `~/.local/share/crow/rt/<session-uuid>.log`. `crow agents set --sdk-runtime false` turns the SDK runtime off and moves every SDK session back to a terminal. |
| Sidebar status dot stuck gray                            | Terminal never initialized — click the session tab to trigger `createSurface()` |
| Sidebar status dot stuck yellow                          | Shell is spawning but the probe file never appeared. Check `[TerminalManager]` logs for shell-startup errors |
| Auto-respond didn't fire on a failed CI run              | Toggle is at **Settings → Automation → Auto-respond**, off by default. The session must have an active Claude Code terminal that `TerminalRouter.canSend` accepts; a torn-down terminal won't receive the prompt. See [automation.md](automation.md) for full coverage. |
| Auto-merge never enables on a `crow:merge` PR            | Look at the session's PR pill first (#888): a **red ⛙** means Crow permanently gave up (hover for the reason), **orange** means it will retry, **grey** means the watcher is off in **Settings → Automation**. The most common permanent cause is the repo having GitHub's **Allow auto-merge** setting disabled — Crow direct-squash-merges a fully green, approved, Crow-authored PR in that case, and reports a blocked verdict when the PR isn't eligible for that. For the full history, `~/Library/Logs/crow/crowd-automation.log` writes an `auto-merge:` line every poll naming each candidate and its skip reason: `already-enabled`, `not-open`, `draft`, `no-crow-merge-label`, `conflicting`, `changes-requested`, `in-flight`, `not-in-viewer-prs`, `update-branch-already-attempted-for-head`, `no-crow-session-trailer`, `backend-lacks-auto-merge-capability`, `repo-disallows-auto-merge`, `repo-disallows-auto-merge-not-yet-mergeable`, `watcher-off`, `direct-merge-failed`. A `skipped entirely — autoMergeWatcherEnabledProvider() is false` line means the watcher is off. Before #782, a `crowd` started without tmux on its PATH disabled every automation silently; the `startup:` line in that log now records whether tmux was found. |
| Sidebar shows "working" forever after a `※ recap:` line  | The Claude Code session recap (`awaySummaryEnabled`, on by default in v2.1.108+) fires hook events after a turn's `Stop`. Crow now ignores those — if you're on an older build, disable the recap by setting `"awaySummaryEnabled": false` in `~/.claude/settings.json`, toggling "Session recap" off via `/config` inside Claude Code, or exporting `CLAUDE_CODE_ENABLE_AWAY_SUMMARY=0`. |
| Claude Auto (Manager / job / review) stalls on a file-read prompt | Claude Code 2.1.257 through 2.1.338 prompted once in `--permission-mode auto` before the first Read outside the working directory (sibling checkouts, `$TMPDIR`, `$HOME`). 2.1.339 removed that prompt (#1673), so updating Claude Code fixes it. On an older version it is upstream's auto-mode contract, not a Crow bug — Crow does **not** emit `--dangerously-skip-permissions`, a blanket `--add-dir`, or `--permission-prompts none` to skip it (CROW-1176 / CROW-1215). `--permission-prompts none` is print-mode only (`claude -p`) and does not apply to Crow's interactive TUI. Answer the prompt in the pane, or keep Reads inside the session cwd. The prompt was once per host: allowing it set `hasSeenAutoModeOutsideReadPrompt` in `~/.claude.json` for every later session. **Choosing to block it wrote `permissions.blockReadsOutsideWorkingDirectories: true` to `~/.claude/settings.json`, and the key stays set after an update.** With that setting on (≥ 2.1.327, CROW-1523), Read-tool calls outside the cwd are denied, and Bash commands that name an outside path (`cat $TMPDIR/…`, `git -C <sibling>`) wait on an approval dialog even under an allow rule. Unattended sessions stall there. Crow warns when it launches a Claude auto-mode session (Manager, job, review, coder-view Auto) with the setting on: a **Claude Outside Reads Blocked** notification and a `[ClaudeOutsideReads]` line in crowd's log name the file that turns it on, checked in `{cwd}/.claude/settings.local.json`, `{cwd}/.claude/settings.json`, then `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`) (CROW-1527). Crow never changes the setting. To leave the mode, remove the key or set it to `false` in that file; new sessions pick it up. |
| Terminal looks wrong on iPad / iPhone (cursor, double chrome, keyboard covering the prompt) | Record **on the broken device**, not from a desktop watch tab. Long-press the terminal (or `crow tui record start --session <uuid>`) → reproduce → Mark → Stop. Open `#/tui-recordings/<id>` or `crow tui record get --id <id>` and paste `report.json` `first_red` onto the follow-up issue. A second browser attach is not a diagnostic: it is a private grouped tmux view and will steal `window-size latest`. HUD is an overlay and must not move the prompt; if it does, that is itself a bug. See [ADR 0027](adr/0027-tui-form-factor-recording.md). |
| iPad Chrome: tapping the terminal shows Autofill + iPadOS bars and the TUI jumps up | Crow cannot hide those bars (Chrome draws Autofill on essentially every text field; the iPadOS strip is system chrome). It overlays the keyboard instead of panning the page and sizes the grid from `visualViewport`, including accessory height. If the bars still bother you: use **Safari** on iPad (no Chrome Autofill strip), or in Chrome go to Settings → Autofill and turn off passwords, payment methods, and addresses — that *sometimes* drops Chrome's strip; it does not drop the iPadOS bar. Do not set `inputmode="none"` on the helper — that hides the keyboard. |
| iPad Chrome: tapping the SDK view's or Chat's message box shows Autofill + iPadOS bars over it | The same two bars as the terminal, and the same limits: Crow cannot hide either one for sure. Both message boxes (`#agent-input`, `#chat-input`) get the terminal helper's best-effort treatment (#1749): `autocomplete="off"`, `data-lpignore` / `data-1p-ignore`, a name that isn't a form field's (`crow-agent-message`, `crow-chat-message`), and on a touch screen `autocorrect` and `autocapitalize` off and `spellcheck="false"`. Neither box sits in a `<form>` any more; Send is a plain button and Enter sends from the box's own handler. That makes Chrome less likely to take the box for a login, address or payment field, but Chrome still draws its strip on many text fields, and the iPadOS bar (keyboard, ⌃ ⌄, dictation, shown with a hardware keyboard attached) is system chrome that no page can remove. For a page without Chrome's strip, open Crow in **Safari**, or add it to the Home Screen from Safari. In Chrome, Settings → Autofill with passwords, payment methods and addresses turned off *sometimes* drops the strip. On an iPad, spellcheck and autocorrect are off in these boxes as part of the trade; a Mac and the desktop app keep them. |

## Debugging

The app logs diagnostic information to stderr with component tags:

- `[TerminalManager]` — Surface creation, shell readiness transitions
- `[SessionService]` — Orphan detection, session lifecycle changes
- `[IssueTracker]` — GitHub/GitLab API errors, scope issues, project status queries
- `[JSONStore]` — Decode failures (store data loss prevention)
- `[XTermSurfaceView]` — Surface creation success/failure
- `[TerminalRouter]` — tmux send/destroy errors when the tmux backend is enabled (#229)
- `[AppSupportDirectory]` — One-time `rm-ai-ide` → `crow` migration events
- `[Scaffolder]` — Template file loading (development builds)
- `[hook-event]` — Claude Code hook event arrivals and `ClaudeState` transitions. Off by default. Set `CROW_HOOK_DEBUG=1` before launching to enable; useful when diagnosing why the sidebar status dot is in the wrong state.

Run with log filtering to focus on a subsystem:

```bash
.build/debug/crowd 2>&1 | grep '\[TerminalManager\]\|\[SessionService\]'
```

Filter for scope / auth errors while you're iterating on `gh` permissions:

```bash
.build/debug/crowd 2>&1 | grep '\[IssueTracker\]'
```

### Automation log

Background-automation decisions (auto-merge, auto-rebase, auto-respond) are also
written to a durable, rotating file so a skip is diagnosable after the fact —
stderr is not retained across daemon restarts (#782):

```bash
tail -f ~/Library/Logs/crow/crowd-automation.log
grep 'auto-merge' ~/Library/Logs/crow/crowd-automation.log | tail -20
```

Each poll emits one `auto-merge:` summary (`dispatched=… updateBranch=… directMerge=…
skipped=…` with a per-PR reason list), plus a `startup:` line recording whether tmux
was found and which automation flags were armed. The file rotates to `…log.1` past 5 MB.

Since #888 the log is the audit trail rather than the only channel: the same verdict
also reaches the web UI as a tinted ⛙ chip on the PR pill (with the reason in its
tooltip), and a *permanent* block additionally fires an **Auto-Merge Blocked**
notification — once per PR, not once per 60s poll.

## Unsigned Builds

Crow builds two command-line binaries — `crow` and `crowd`. Building from source needs no signing certificate: `make daemon` produces unsigned but fully functional binaries that you run directly from `.build/` (or via the `make install` symlinks).

**GitHub Releases are signed and notarized** (Developer ID Application + `notarytool`; see [Signed + notarized macOS releases](macos-release-signing.md), [ADR 0021](adr/0021-signed-notarized-macos-releases.md), and [ADR 0024](adr/0024-tauri-sidecar-app.md)). Verify the published `.sha256` checksum before extracting. The CLI tarball still needs its `.bundle` resources alongside the binaries. `Crow-<version>-macos.app.zip` is a stapled `Crow.app` — unzip and drag to `/Applications`. A browser download still applies Gatekeeper quarantine; first launch of the CLI zip contacts Apple to look up the ticket, while the `.app` carries a stapled ticket on disk.

A **local** unsigned build (or a browser-downloaded unsigned binary from an older release) may be blocked until you clear quarantine:

```bash
xattr -d com.apple.quarantine ~/.local/bin/crow ~/.local/bin/crowd 2>/dev/null || true
```

Adjust the paths to wherever you installed the binaries. To avoid quarantine entirely on a local build, build from source instead of downloading.
