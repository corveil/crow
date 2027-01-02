# crow CLI — per-verb reference

Loaded on demand by the `crow-cli` skill; it is deliberately **not** part of the always-loaded Manager context. Search it for the group or verb you need rather than reading it top to bottom. `crow <verb> --help` prints any verb's exact flags.

The `crow` CLI communicates with the Crow app via Unix socket at `~/.local/share/crow/crow.sock`. The app must be running for commands to work. **All `crow`, `gh`, `glab`, and `git worktree` commands require `dangerouslyDisableSandbox: true`** and return JSON. When `crow.sock` is unreachable (Cursor sandbox), `crow` retries over loopback `POST /rpc` (`http://127.0.0.1:8787/rpc`; `CROW_HTTP_URL` / `CROW_HTTP_PORT`).

## Session Commands
```
crow new-session --name "feature-name" [--runtime terminal|sdk] [--autonomy ship|ask|hold] [--request-key <uuid>] → {"session_id":"<uuid>","name":"...","agent_kind":"...","agent_runtime":"terminal|sdk"}
crow start-agent --session <uuid> [--prompt-file <path>|- | --prompt "..."] → {"session_id":"...","agent_runtime":"sdk","conversation_id":"..."|null}  start an SDK session's agent with its first prompt
crow rename-session --session <uuid> "new-name" → {"session_id":"...","name":"..."}
crow select-session --session <uuid>            → {"session_id":"..."}
crow mark-session-visited --session <uuid>      → {"session_id":"...","visited_at":"..."}  (clears an SDK session's unseen_completion; restarts the week before an idle session moves to Later)
crow list-sessions                              → {"sessions":[...]}  (`review_failure`: why a review ended without a verdict, or null; `review_prompt_stop`: {message, since} when Crow stopped prompting about a changes-requested review and the operator must act, or null; `state`: `needs_you` | `working` (every other open session, idle ones included) | `later` (snoozed) | `done`, the sidebar's four sections; `needs_you`: [{kind, message, since}], what the session waits on the operator for, most urgent first)
crow get-session --session <uuid>               → {id, name, status, kind, ticket_url, agent_state, last_prompt_at, agent_terminal_id, ..., agent_conversations:[{id, agent_kind, started_at, last_active_at}], context:{tokens, max_tokens, idle_seconds, cache_ttl_seconds, cache_expired, large, compacted_at, …}|null, parent_session_id:"<uuid>"|null, notify_parent:true|false|null}
crow find-session --agent-session <id|prefix|transcript path> → {session_id, name, status, kind, agent_kind, conversation:{…}}  agent conversation id → Crow session
crow find-session --request-key <uuid>          → {request_key, session_id|null, name|null}  the session crow new-session --request-key made, if any; new-session and this exit 75 when crowd did not answer
crow wait --session <uuid> --until idle|working|waiting_permission|usage_limited|starting|exited [--timeout 60] → blocks; errors on exit/timeout
crow set-status --session <uuid> active|paused|inReview|completed|archived   (`paused` is an older name: it snoozes the session with no end time and keeps an open session's status, reopening a finished one as `active`; `active` ends a snooze)
crow set-status --session <uuid> archived --with-children   → also archives its live spawn-child children (crow#1831); without it, archiving a parent with live children answers {live_children, warning}
crow set-locked --session <uuid> true|false     → exempt a session from (or return it to) the retention reaper
crow set-mcp-writes-blocked --session <uuid> true|false   → block (or allow) MCP send_prompt/answer_question/approve_request/interrupt_session/set_session_status on it; on the primary also start_work, on a live Scratch Manager also explore_todo/ticket_todo
crow handoff-agent --session <uuid> --agent cursor [--note "..."] → {"session_id":"...","agent_kind":"...","terminal_id":"..."}
crow set-runtime --session <uuid> terminal|sdk [--force] → {"session_id":"...","agent_runtime":"...","conversation_id":"...","changed":true,"terminal_id":"..."}  move a Claude Code or Codex work session, review or Manager between the terminal and the SDK runtime, resuming the same conversation by id; changed:false if already there
crow delete-session --session <uuid>            → {"deleted":true}  an error when its folder could not be removed: the session stays
crow reorder-manager --session <uuid> (--before <uuid> | --after <uuid>) → {"session_id":"...","order":["..."]}
```

`--runtime` picks how the agent runs. Without it, a work session is `sdk` only when the SDK runtime is on (`crow agents set --sdk-runtime true --work-runtime sdk`) and its agent is `claude-code`, or `codex`, `opencode`, `grok` or `antigravity` where this host can start it (`runtime-status`'s `harnesses`), else `terminal`. An explicit `--runtime sdk` is refused (no session created) when the flag is off, the agent is another or can't start here, or the kind is `review` or `manager`. Creating a session starts nothing; `setup.sh` starts the agent (`--runtime sdk` there runs `start-agent`).

`parent_session_id` (on `get-session` and `list-sessions` rows, and MCP `list_sessions`) is the session that spawned this one, recorded once at creation (crow#1820). `new-session`, `create-manager`, `start-review`, `start-work` and `todo explore|ticket` send `$CROW_SESSION_ID` as `from_session`, so a session you create from inside your session records yours, and a work session `/crow-workspace` sets up records the Manager that ran it. `crow mcp serve` names the session it runs in. A missing or unknown caller records `null` and never fails the spawn; a deleted parent's id stays, and `family_parent_id` on `list-sessions` rows then names the nearest session above it that still exists (display only: the sidebar nests by it). The web UI, auto-review, jobs and label watchers record none.

`start-agent` runs an SDK session's agent in its primary worktree, in `plan` mode (`auto` with `coderViewAutoPermissionMode`), and sends the prompt as the first message; a session with a conversation resumes it by id. The CLI reads `--prompt-file`. Refused for a terminal session, a session with no worktree, or one whose agent is already running. An Antigravity session is also refused in a workspace with a gateway. Fails after 60 s (160 s for Grok Build, 75 s for Antigravity), naming the step that didn't finish; running it again finishes a launch that failed between its steps (the runner up without its first message), sending the prompt once. `conversation_id` is null for a new conversation until Claude Code reports it.

`set-runtime` refuses, changing nothing: `sdk` while the SDK runtime flag is off; job sessions, and agents other than Claude Code and Codex (an OpenCode session's two runtimes keep separate databases, crow#2039: start a new session instead; Grok Build and Antigravity don't switch yet, crow#2042, crow#2044); no conversation id or no transcript; a Codex thread recorded in another folder (a Manager's own folder is where its runner and terminal run), a subagent's, or under another `model_provider` (its gateway's routing for Codex changed: route the gateway the error names as it was); an archived Codex thread, for `terminal` (`codex unarchive <id>` first; to `sdk` the runner unarchives it); and a session mid-turn (SDK: a turn running or a request pending; terminal: working, waiting on a question, or starting) unless `--force`, which interrupts the turn. Terminal → SDK closes the managed agent terminal (Shell tabs stay), waits up to 8s for it to exit, then starts the runner; it is refused if tmux can't read that terminal. A completed or archived session moves to the terminal with no terminal opened. A switch can take ~45s (the client waits 90s). If the runner fails to start, the session lands back on a terminal resuming the same conversation and the error says why; if no terminal can be opened, run `crow relaunch-agent`. With the flag off, Crow moves every SDK session back to the terminal at its next idle moment. `handoff-agent` on an SDK session switches it to the terminal first. A review moving to the terminal has its clone made safe first (the `review restrip` re-strip, Crow's `.claude/settings.json` and hooks written again); a clone that can't be is refused with nothing changed. While a session is on the SDK, `relaunch-agent` and `new-terminal --managed` are refused: use `start-agent`, or `set-runtime … terminal`. Managers switch too (crow#1634): `set-runtime --session <manager-id> terminal` stops the runner and opens the Manager's terminal with `--resume <id>`; `sdk` closes its agent terminal and starts a runner on the same conversation. A Codex work session switches on its thread (crow#1874): the terminal runs `codex resume <thread id>`, and the runner reads the thread's earlier turns back from Codex the first time.

## Session Lifecycle

The web session-menu actions, as CLI verbs. All take only `--session`. Preconditions are enforced server-side (the browser hides menu items instead); current status is **not** gated, so these are safe to re-run.

```
crow mark-in-review --session <uuid>            → {"session_id":"...","status":"inReview","warning":"…"}  moves the ticket to In Review on the provider's board, then the session; needs a linked ticket
crow complete-session --session <uuid>          → {"session_id":"...","status":"completed"}
crow set-session-active --session <uuid>        → {"session_id":"...","status":"active"}      reopen a completed session
crow mark-issue-done --session <uuid>           → {"ok":true,"session_id":"..."}              closes the linked issue, then completes the session
crow add-merge-label --session <uuid>           → {"ok":true,"session_id":"...","warning":"…"}  the same as `set-autonomy … ship` (crow:merge mirrors the setting); needs a linked PR. `warning` is present only when Ship won't lead to a merge (watcher off)
crow retry-auto-merge --session <uuid>          → {"ok":true,"session_id":"...","pr_url":"...","cleared":[...],"dispatch":"none|updateBranch|directMerge","previous_state":{...},"auto_merge_state":{...},"warning":"…"}  after fixing what blocked a crow:merge PR, clears the auto-merge watcher's latches on it and re-evaluates it now (all gates re-run; adds crow:merge only to a Ship PR whose label Crow failed to write)
crow merge-gate --pr <pr-url>                   → {"pass":false,"reasons":["it isn't approved (review decision none)"],"codes":["not-approved"],"review":{"pass":false,"rule":"approved|merge-without-review|merge-without-review+self-review","approval":"decision|board|unattended","reasons":[...]},"autonomy":"ship|ask|hold|null",...}  read-only: may Crow's automation merge this PR now, and if not why. The one merge rule the watcher, Merge PR and the CI queue share
crow set-autonomy --session <uuid> ship|ask|hold|clear → {"ok":true,"session_id":"...","autonomy":"ship|ask|hold","autonomy_source":"set|label|workspace|default","merge_ask":null,"seed":"…","seed_delivery":"sent|held|pending|given","warning":"…"}  the one merge setting of the session's PR; `seed` is what it means for the agent, which crowd gives the agent itself (don't paste it). Inside a session it can only tighten that session's own setting (ship → ask → hold). `send`/`full-send` still mean ship, `stop`/`full-stop` still mean hold
crow mark-wip --session <uuid>                  → {"ok":true,"session_id":"...","pr":"...","number":N,"title":"WIP: …","made_draft":true,"retitled":true,"changed":true}  on pushback: the PR becomes a draft titled "WIP: …", once (a second run changes nothing)
crow snooze-session --session <uuid> (--until <ISO> | --for 3h | --indefinitely) [--wake-on review,checks,closed]
                                                → {"ok":true,"session_id":"...","name":"...","indefinitely":false,"snoozed_until":"...","snoozed_at":"...","snooze_wake_on":["review"],...}  set a session aside until a time; it wakes early when it needs you, for your message, or for a --wake-on PR event. `--until` with no zone is local time. `--indefinitely` also holds the session: Crow doesn't continue a turn a runner exit cut short, nor drive its job run, until it ends. Refused while an approval waits, and for the primary Manager
crow unsnooze-session --session <uuid>          → {"ok":true,"session_id":"...","name":"...","was_snoozed":true,...}  end a snooze now (not a wake: no Woke pill)
```

**The merge setting** (crow#1977). Each PR a session owns has one: **Ship** (`ship`): Crow merges it when `crow merge-gate` passes. **Ask me** (`ask`): Crow never merges it on its own; once it is approved the session shows as needing the operator, in the sidebar and the Inbox, with Ship and Hold buttons (`merge_ask` in `get-session` / `list-sessions`: `{message, since, pr_url, pr_number}`, else null). **Hold** (`hold`): Crow never merges it, never moves its branch for being behind, and never starts its full suite; the CI queue and the merge train leave it out. A person can still press Merge PR. `crow:merge` mirrors the setting: a person who adds the label on GitHub sets Ship, and one who removes it sets Ask me, so don't add or remove it yourself. A Ship PR with `ci:full` may have no `crow:merge`: Crow leaves it off, since any label change runs the full suite again, and merges it all the same. A session starts as Ask me, or as its workspace's `--default-merge`; `crow:merge` on the PR when Crow first sees it makes it Ship, and a ticketless session in a `--ship-repo` starts as Ship. `clear` goes back to that. `new-session --autonomy ship|ask|hold` sets it at creation. A Manager has one only while it has a PR linked, and it always starts as Ask me; without a PR, and for a review, `autonomy` is null. On pushback, the agent runs `crow mark-wip`. Merge PR, the watcher and the CI queue all follow the repo's `--merge-without-review-repo` / `--self-review-repo` lists.

**Snooze** (crow#1828). The one way to set a session aside. A snoozed session is under Later in the sidebar and its SDK runner parks at once; Crow's own prompts still reach it without ending the snooze. crowd checks every 30 s and wakes it at `snoozed_until`, or earlier on an event newer than `snoozed_at` (`last_snooze_wake_reason`: `timer`, `approval`, `question`, `failed_run`, `operator_message`, `attention`, `agent_exited`, `merge_ask`, `merge_blocked`, `rebase_stuck`, `review_stopped`, `second_pr`, `release`, `review`, `checks`, `closed`). Every session row carries `snoozed_until`, `snoozed_at`, `snooze_wake_on`, `last_snooze_wake_at`, `last_snooze_wake_reason`, `snooze_woke` (Woke pill until opened) and `snoozed_for_idle` (Crow snoozed it by itself after 7 idle days; it also wakes when the agent works again).

`complete-session` / `set-session-active` write Crow's session status only — to move the **provider's** board for those, use `crow transition-ticket --to ...`. `mark-in-review` moves the board itself: it transitions the ticket **first**, so a failed transition errors instead of leaving the session marked. When the provider has no In Review status to move to (GitLab, or a board whose column isn't named "In Review"), the session still moves and `warning` says the ticket did not. Manager sessions are rejected.

## Daemon Autostart

Runs locally, not over the socket — these work with `crowd` down (CROW-769). macOS (launchd) and Linux (systemd `--user`).

```
crow autostart install [--binary PATH] [--host H] [--port N] [--dev-root PATH] [--socket PATH]
  → registers a login item so crowd starts at login (idempotent; re-points after an upgrade)
crow autostart uninstall                        → removes the login item
crow autostart status [--json]                  → {enabled, running, loaded, stale, plistPath, logPath, ...}
```

## Metadata Commands
```
crow set-ticket --session <uuid> --url "..." [--title "..."] [--number N]
crow set-goal --session <uuid> --goal "..." | --clear                  → tag the session's org goal/KPI (feeds alignment weight; exactly one of --goal/--clear)
crow add-link --session <uuid> --label "Issue #123" --url "..." --type ticket|pr|repo|custom
crow add-link --session <uuid> --secondary --label "Results dashboard" --url "..."   → a secondary link: a page the session made or pointed at (dashboard, docs, CI run); Artifacts strip, never read by automation, always custom
crow list-links --session <uuid>                                       → each link with its role (primary|secondary), pinned/hidden when set
crow remove-link --session <uuid> --id <link-uuid> | --url "..."       → detach a link by id (from list-links) or url; returns {"removed":N}
crow edit-link --session <uuid> --id <link-uuid> | --url "..." [--label "..."] [--new-url "..."] [--type ...] [--pinned true|false] [--hidden true|false]   → update a link in place (only provided fields change; --url selects, --new-url sets; --pinned/--hidden: secondary links only); returns {"updated":N}
```

Primary links (ticket, PR, repo) say what a session is and drive status, the board, auto-merge and auto-rebase. Secondary links are what it produced or pointed at. An SDK session captures them by itself: a completed assistant message's http(s) URLs that stand on their own line or are a markdown link's target become secondary links (not code blocks, not tool output; one per URL, 50 per session). In a terminal session, add them with `--secondary` when you post a page the operator should be able to find again.

```
crow transition-ticket --session <uuid> --to inProgress|inReview|done   → moves the linked ticket to a pipeline status (Jira honors jiraStatusMap)
crow resync-jira                                                        → re-sync every Jira ticket's status from its Crow session state
```

## Settings Commands
```
crow telemetry get                                                      → {"telemetry":{"enabled":…,"port":…,"retention_days":…}}
crow telemetry set [--enabled true|false] [--port N] [--retention-days N]  → patch; enabled/port need a crowd restart (returns "restart_required")
crow cleanup get                                                        → {"cleanup":{"enabled":…,"retention_hours":…}}
crow cleanup set [--enabled true|false] [--retention-hours N]           → patch; live within ~1 board poll. Deletes completed/archived sessions incl. worktree + branch
crow ui get                                                             → {"ui":{"sidebar":{"hide_session_details":…,"brandmark_color":"gold"|"pink","move_idle_to_later":true}}}
crow ui set --hide-session-details true|false                           → patch; connected browsers repaint within ~2s
crow ui set --brandmark-color gold|pink                                 → particle crow color (default gold); browsers recolor live, /brand.svg follows
crow ui set --move-idle-to-later true|false                             → move a session to Later by itself after 7 days idle (default true)
crow ui set --chat-view true|false                                      → show the experimental web Chat view toggle (default off); live in ~2s
crow ui set --debug-mode true|false                                     → debug mode (Settings → About): diagnostic features, today the sidebar recording indicator, context badge and PR rounds badge (default off)
crow terminal get                                                       → {"terminal":{"wheel_scroll_lines":…,"agent_wheel_notches":…}}
crow terminal set [--wheel-scroll-lines N] [--agent-wheel-notches N]    → patch; wheel-scroll tuning (CROW-835, ADR 0013); both floor at 1; live on next scroll
crow version                                                            → prints the stamped build version
crow version --check                                                    → compare against corveil/crow main; human summary, exit 0/1/2
crow version check                                                      → same as --check
crow version get                                                        → {"version_update":{…},"status":{…},"crow_version_header":"0.2.0+8e32cc67"}
crow version set [--enabled true|false] [--interval-hours N]            → patch; interval floored at 1h
```

## Defaults

`AppConfig.defaults` — Settings → Workspaces (provider, branch prefix), → Automation (board filter lists), → General (corveil binary path).

```
crow defaults get                                                       → {"defaults":{…all 13 fields…},"config_readable":bool}
crow defaults set [--provider github|gitlab] [--cli gh|glab] [--branch-prefix 'feat/']
crow defaults set --binary NAME=PATH ...                                → merge; NAME= removes. LOCAL-ONLY; needs a crowd restart
crow defaults set --corveil-auto-update true|false [--corveil-version latest|vX.Y.Z]
 → download/link corveil from corveil/corveil-releases (CROW-1210); default on (CROW-1229). When on, Crow owns binaries["corveil"] (CROW-1247)
crow defaults set --manager-workspace NAME|''                          → workspace new extra Managers are tagged with (CROW-1382); '' clears
crow defaults set --max-live-children N                                 → live children a parent may have via spawn-child (crow#1823; 1-50, default 5)
crow defaults set --child-notice-minutes N                              → fewest minutes between two lines about one child in its parent's child notices (crow#1831; 1-1440, default 10)
crow defaults set --add-exclude-review-repo R | --remove-exclude-review-repo R | --clear-exclude-review-repos
                  --add-exclude-ticket-repo R | --remove-exclude-ticket-repo R | --clear-exclude-ticket-repos
                  --add-ignore-review-label L | --remove-ignore-review-label L | --clear-ignore-review-labels
```

Patch; at least one flag required. Lists are edited incrementally (add/remove compose, remove applied first; `--clear-X` is exclusive with add/remove **for that list only**) and matched case-insensitively, like the board filters. `--add-*-repo` takes one `*` wildcard; labels are exact.

Everything is live except `--binary` (agent discovery + `.claude/bin` symlinks are set up at startup) — that returns `restart_required`, *including on removal*. A non-executable path is saved with a warning, not rejected; `crow` is rejected as a binary name. `--provider`/`--cli` are independent — setting one warns via `provider_cli_mismatch` if the pair ends up crossed. `get` echoes all 13 fields, including the two `set` doesn't write (`exclude_dirs`, `mirror_claude_mcp_to_codex`). `--corveil-auto-update` is **on by default** (CROW-1229): Crow downloads from public `corveil/corveil-releases`, checksum-verifies, and hot-swaps the symlink. When it is on, Crow owns `binaries["corveil"]` (a previous source-build path is adopted, not skipped — CROW-1247). Pass `false` to leave an operator path, including `out/`, alone.

The review board filters on defaults ∪ every workspace's own `excludeReviewRepos`, so `--clear-exclude-review-repos` won't unhide a repo a workspace excludes.
## Agent Commands

Which coding harness Crow launches — `AppConfig.defaultAgentKind` + `agentsByKind`, the Settings → General Agent pickers. Resolution is `agentsByKind[<role>] ?? defaultAgentKind`; roles are `work|review|job|manager`.

```
crow agents list                                        → {"agents":{"known":[{kind,name,binary,available}],"default_agent_kind":…,"by_kind":{…},"effective":{work,review,job,manager},"config_readable":…,"sdk_runtime":{enabled,by_kind,effective,continue_after_restart,prompt_suggestions,opencode_jobs_without_asking,opencode_managers_without_asking}}}
crow agents set [--default <kind>] [--work|--review|--job|--manager <kind>] [--clear <role>]…
                [--sdk-runtime true|false] [--work-runtime terminal|sdk] [--review-runtime terminal|sdk]
                [--job-runtime terminal|sdk] [--manager-runtime terminal|sdk]
                [--sdk-continue-after-restart true|false] [--sdk-prompt-suggestions true|false]
                [--opencode-jobs-without-asking true|false] [--opencode-managers-without-asking true|false]
                                                        → patch; echoes the same subtree plus {"saved":true}; live within ~1 board poll
crow agents runtime-status [--refresh]                  → {"bundle":{present,protocol,sdk_version,claude_code_version,node_min,codex_min,opencode_min,grok_min:[…],antigravity_min,harnesses,problem},"node":{found,version,ok,warning,problem},"claude":{…},"codex":{…},"opencode":{…},"grok":{…},"antigravity":{…},"ready":…,"harnesses":{"claude":…,"codex":…,"opencode":…,"grok":…,"antigravity":…},"codex_account":{state,method,plan_type,problem,checked_at,usage:[{window,status,used_percent,resets_at,observed_at}]}|null,"opencode_account":{state,providers:[{name,source,variable}],sign_in_command,problem,checked_at}|null,"grok_account":{state,sign_in_command,problem,checked_at}|null,"antigravity_account":{state,sign_in_command,problem,checked_at}|null}
crow agents auth-status [--refresh]                     → {"accounts":[{account,name,default,workspaces,signed_in,method,label,email,usage,signing_in,problem,…}],"claude_found":…,"checked_at":…}
crow agent-events --session <uuid> [--after N] [--limit N]
                                                        → {"session_id":…,"events":[…],"high_water":…,"pruned_through":…,"snapshot_required":…,"has_more":…}
```

- `sdk_runtime` is the experimental SDK runtime flag, off by default: `--sdk-runtime` is the global opt-in, `--work-runtime` and `--review-runtime` the runtimes new coding sessions and new PR reviews get while it is on, `--job-runtime` the default for scheduled job runs (a job's own `--runtime` wins), `--manager-runtime` the one new Managers get (the primary too, when it is first created). `effective` is `terminal` for every role while it is off. `work`, `review`, `job` and `manager` can run on the SDK in this release with Claude Code, and with Codex too (work sessions crow#1872; Managers, jobs and reviews crow#1875) where this host can start it (`runtime-status`'s `harnesses.codex`: the bundle's runner starts it, crow#1870, and `codex` passes): otherwise a Codex session stays in a terminal by default (a default made before `crowd`'s first host check answers waits for it, 20 s at most), and an explicit `--runtime sdk` for it (`new-session`, `create-manager`, `start-review`) is refused before anything is created. Grok Build runs only work sessions on the SDK, by the same rule with `harnesses.grok` (crow#2042), in `plan` or `default` only. So does Antigravity, with `harnesses.antigravity` (crow#2044), in `plan`, `default` or `acceptEdits`, and never in a workspace with a gateway; a session on a ticket (`start-work`, `setup.sh`) starts it on the SDK only. OpenCode follows the same rule with `harnesses.opencode` (crow#2037, crow#2039). It has no sandbox, so a session whose settings ask for `auto` starts in `default` and waits for approvals in the Inbox. Only `--opencode-jobs-without-asking true` or `--opencode-managers-without-asking true`, the operator's own choice (off by default), starts its jobs or Managers in `auto`, running everything unasked; never turn one on unless the operator asks for it. An OpenCode SDK review loads none of the PR's `opencode.json`, `.opencode/` or `AGENTS.md`, asks before each command, and never falls back to a terminal. A Codex SDK review loads none of the PR's `.codex/`, hooks or `AGENTS.md` (the runner marks the clone untrusted), and a Codex SDK job runs in the jobs mode (`auto` or `default`). Sessions report theirs as `agent_runtime` on `list-sessions` / `get-session`, and an SDK session's detached runner as `agent_runner` (`state`, `pid`, `connected`, `turn_state`, `pending_requests`, `live_tasks`, `usage_limit`, …; null for terminal sessions). `usage_limit` is `{since, resets_at, source: "runtime", message}` while the runner's last report of a limit lasts, else null.
- **Claude in Chrome on the SDK runtime** (crow#1682): an SDK work session, Manager or job gets the `mcp__claude-in-chrome__*` tools when Claude Code's Chrome **Enabled by default** is on (`/chrome` in a terminal `claude`; `claudeInChromeDefaultEnabled` in `~/.claude.json` or the account's `CLAUDE_CONFIG_DIR`). The runner reads it at start and passes `--chrome` / `--no-chrome`; `/chrome` can't run in an SDK session. A changed setting reaches a running session after `set-runtime … terminal` then `sdk`. SDK reviews never get Chrome. It needs a Claude subscription sign-in (API-key and gateway sessions start without the tools) and the extension connected.
- `--sdk-continue-after-restart` (default `true`, #1625): when an SDK session's runner dies mid-turn, Crow fails that turn (`runner_exited`), resumes the conversation by id, and asks the agent to continue — unless a request was open on the turn, the session is completed, archived or snoozed with no end time, or 3 continuations already chained within 5 minutes. Off, or refused, the session posts "Stopped when the runner exited. Send a message to continue." A `crowd` restart alone cuts nothing: the runner survives it.
- `--sdk-prompt-suggestions` (default `true`, #1734): after each reply an SDK session's runner asks Claude Code for a suggested next message, shown grayed out in the SDK view's message box. Each is a small extra model call. Read when a runner starts, so it applies to runners started after the change; the view hides suggestions at once.
- `known` lists **every** agent Crow ships, each with `available` — the same surface-but-disable roster the web pickers show (#879), so an off-PATH agent reads as "not installed" rather than vanishing. Availability is decided when `crowd` **starts**, so a newly installed agent needs a daemon restart.
- Only `available: true` kinds are selectable. An unavailable one is **rejected and nothing is written** (stricter than `crow new-session --agent`, which falls back to the default); a known-but-uninstalled kind gets its own message naming the binary.
- A role flag also rejects an agent that can't run that session kind — but **no agent is review-incapable today** (Antigravity's review dispatch landed in #902), so the gate refuses nothing right now; it's kept in lockstep with `crow handoff-agent` for a future harness. `--default` is not gated this way on purpose.
- `--clear <role>` **removes** the override key, never writes a null — one null would make the whole `config.json` undecodable. Repeat per role; `--clear X` with `--X <kind>` is rejected.
- `auth-status` lists the Claude accounts SDK sessions run as (#1616): `default` plus one per distinct workspace `sessionEnv.CLAUDE_CONFIG_DIR`, named after workspaces. `label` reads like "Claude Max Subscription", "Claude API Key" or "Gateway (<host>)". Cached a minute; `--refresh` rechecks. Sign in or out with `claude auth login` / `logout`, or Settings → Integrations → Claude Code (works from a phone).
- `runtime-status` says whether this host can run the Agent SDK runtime (#1615): the bundle crowd ships, Node ≥ 18.14.0, and Claude Code (older than `bundle.claude_code_version` is a `warning`, not a failure) or Codex ≥ 0.171.0 (crow#1872) or OpenCode ≥ 2.6.7 (crow#2037) or Grok Build ≥ 1.0.122 on 1.x, ≥ 2.0.31 on 2.x (crow#2042) or Antigravity ≥ 1.6.1 (crow#2044). `harnesses` says which agent's sessions it can start: the binary passes and the bundle's runner starts it (`bundle.harnesses`, null = `claude` only). Cached from startup and config reloads; `--refresh` rechecks (up to 20 s). Versions only, never paths. `codex_account` (crow#1875) is a Codex it can start's sign-in, from Codex's own `account/read` (never a credential file, never the email): `state` `signed_in` / `signed_out` / `not_required`, or null with `problem`; signed out, run `codex login` in a terminal. It is asked after the host check (15 s at most), so a session's start never waits on it. `usage` is the plan's `five_hour` and `seven_day` windows, kept current by Codex SDK sessions' rate-limit updates; a window past its `resets_at` is left out until it is read again. `opencode_account` (crow#2037) is whether Crow's OpenCode is signed in: it has its own sign-ins, apart from the user's. `state` is `signed_in` / `environment` (a provider's key is in the environment) / `signed_out`, or null with `problem`; signed out is a warning, but a session that would fall back to a free model OpenCode hosts, with no model chosen, sends nothing: each message fails (`hosted_model`) until the user runs `sign_in_command` in a terminal, or a model is chosen (`crow set-agent-options --model provider/model`), and the message is sent again. `grok_account` (crow#2042) is Grok Build's sign-in (`signed_in` / `environment`, an API key / `signed_out`), a warning too; signed out, the user runs `grok login`. `antigravity_account` (crow#2044) is Antigravity's (`signed_in` / `signed_out`), from `agy login --status`; signed out, the user runs `agy login`.
- `agent-events` reads an SDK session's runtime events from crowd's store (#1620), oldest first after `--after` (default 0), up to `--limit` (default 100, max 1000). Read on by passing the last `session_seq` as `--after`. A cursor older than `pruned_through` gets `snapshot_required: true` and no events. Refused for sessions that never ran on the SDK. Browsers follow the same stream live over `/rpc` (`agent-events-subscribe`, WebSocket only).
- If `effective` names a kind that isn't available, the CLI warns on stderr — that role's sessions will not launch.

## Corveil CLI

Settings → General → Corveil CLI's **Verify** and **Reinstall skill** buttons, as verbs (CROW-1011). Both act on `defaults.binaries["corveil"]`; `--path` overrides it for one call, which is how you check a binary before committing it to config.

```
crow corveil verify [--path PATH]              → {"ok":bool,"message":"corveil 1.4.0","path":"…"}
crow corveil reinstall-skill [--path PATH]     → {"ok":bool,"message":"Skill reinstalled","path":"…","skill_path":"…"}
```

- **Branch on `ok`, not the exit code.** A corveil that is missing, non-executable, exits non-zero, or hangs past 5s is a successful *report* of a broken binary. A non-zero `crow` exit means the request never ran (no daemon, or no path configured anywhere).
- `reinstall-skill` re-runs the launch-time `corveil skill install` for **every** embedded skill (enumerated via `corveil skill list`), writing each into `{devRoot}/.claude/commands/<name>.md` — the "I just rebuilt corveil, pick up its new embedded skills" loop, no `crowd` restart. `skill_path` names that directory. It is idempotent; one skill failing doesn't abort the rest (the warning names any that didn't install).
- A reinstall also updates the launch-time corveil warning: succeeding clears it, failing replaces it.
- Both are **local-only** on `/rpc` (they execute a path on the daemon host), like `gateway`/`web-password`/`mcp token`. The CLI is unaffected — it goes over the Unix socket.

## Corveil connection

The local-only write path for the **Corveil OAuth connection** (CROW-1120) — the source of truth an Integrations → Corveil setup writes, from which the AI gateway + log-shipping configs are generated. It is the "door" the browser Connect flow (corveil/crow#1119) and org provisioning (corveil/crow#1121) persist a `corveilConnection` through, never `set-config`, because it holds OAuth tokens.

```
crow corveil connect [--base-url URL] [--client-id ID] [--user-id ID] [--user-email E] [--user-name N] [--access-token T] [--refresh-token T] [--registration-access-token T] [--access-token-expires-at ISO8601]
                                                → status payload + {"saved":true}
crow corveil status                             → {connected, state, needs_reconnect, base_url, client_id, connected_user, org_count, has_*_token, access_token_expires_at, last_refresh_at, last_refresh_error}
crow corveil disconnect                         → {"saved":true,"was_connected":bool}
crow corveil orgs                               → {"orgs":[{org_id,org_name,key_id,key_prefix,created_at}],"count":N}   the LOCAL provisioned-key metadata
crow corveil list-orgs [--refresh]              → {"orgs":[{org_id,org_name,role,is_active,provisioned}],"count":N}   the orgs you belong to, cached
crow corveil select-org --org ID [--name N] [--rotate]  → {"saved":true,"reused":bool,"org":{org_id,org_name,key_id,key_prefix,created_at}}
crow corveil deselect-org --org ID              → {"saved":true,"removed":bool}
crow corveil detect-gateways                    → {"gateways":[{target,target_name,base_url,value_kind,key_prefix,classification,org_id?,org_name?,reason?}],"count":N,"connected":bool}
crow corveil link-gateway (--workspace NAME | --manager) --org ID [--org-name N]  → {"saved":true,"linked":true,"target":"...","target_name":"...","org":{org_id,org_name,key_prefix,created_at}}
```

- All nine are **local-only** on `/rpc`, like `gateway`/`web-password`/`mcp token`: `connect` stores OAuth tokens and `disconnect` clears them, and the reads + the provisioning/migration verbs are gated alongside the writes so the whole connection is one local-only surface. The CLI is unaffected — it goes over the Unix socket.
- `connect` is a **merge**: every field is optional, and a blank/omitted one keeps the stored value, so a token refresh can restate only `--access-token` + `--access-token-expires-at`. The merged result needs at least a client id and an access token; `orgKeys` + their per-org secrets (provisioned by corveil/crow#1121) are preserved.
- `status`/`orgs`/`list-orgs`/`select-org`/`deselect-org`/`detect-gateways` never return a token or a key value — only presence booleans and non-secret metadata (a redacted `key_prefix`).
- **Token health/refresh (CROW-1125):** a daemon-lifetime watcher renews the access token before it expires. `status.state` is the derived health — `connected` · `expired` (past expiry, refresh not keeping up) · `revoked` (a refresh was rejected `invalid_grant`/`invalid_client` — the grant is dead) · `disconnected` — and `needs_reconnect` is true for `expired`/`revoked`. `last_refresh_at`/`last_refresh_error` expose the watcher's most recent outcome. `revoked`/`disconnected` mean rerun Connect; `expired` self-heals once the daemon can reach Corveil again. The Integrations tab (corveil/crow#1122) keys its Reconnect affordance off the same `needs_reconnect`.
- **Org provisioning (CROW-1121):** `list-orgs` lists the orgs you belong to (`GET /api/me/organizations`, cached; `--refresh` re-fetches) and flags which already have a key. `select-org` mints **one** `sk-citadel-…` gateway key per org via `POST /api/keys`, **reusing** the stored one if the org already has a key (`reused:true`, no re-mint — the backend rotates the key on each POST, so re-minting would break bound gateways); `--rotate` forces a fresh key. The key value is stored as a per-org secret in `corveilConnection`; only its metadata is ever printed. `deselect-org` revokes the key server-side and drops the local record (idempotent).
- **Manual-gateway migration (CROW-1126):** `detect-gateways` reports every Manager/workspace gateway carrying an `x-citadel-api-key` header, classified against the connection — `managed` (already equals the connection's derived gateway for a provisioned org), `linkable` (a plaintext key on the connection's base URL), or `manual` (a `reason` says why it can't link yet: no connection, an `op://` value, or a mismatched base URL). `link-gateway` **adopts** a linkable gateway's existing plaintext key into the connection as `--org`'s key — offline (the backend has no key→org lookup, so you name the org), non-disruptive, and stored with no key id so a later `select-org` mints a real managed key. Only a gateway on the connection's own base URL is adopted (trailing slash ignored); `op://` values are refused; and an org that already has a provisioned key is refused rather than orphaned — `deselect-org` (which revokes) then link.
- `disconnect` clears the local record; revoking the per-org gateway keys on the Corveil side is `deselect-org` (or a dashboard cascade on revoke).

## Job Commands

Scheduled prompt-sets (CROW-604) — the Jobs sidebar, as CLI verbs. A job runs in a repo (fresh worktree + session each run) or in a Manager (`--manager`, CROW-1606: no repo or worktree). Jobs are addressed by UUID; `crow job list` prints them. Mutations hit the app's live config, so the scheduler and Settings UI see them immediately.

```
crow job list                                   → {"jobs":[...]}
crow job get --id <job-uuid>                    → {"job":{...}}
crow job add --name "..." --workspace "..." --repo owner/repo --prompt "..." (--interval-seconds N | --daily-at HH:MM [--weekdays mon,tue]) [--runtime terminal|sdk|default]
crow job add --name "..." --manager <manager-session-uuid|workspace> --prompt "/skill args" --daily-at HH:MM
crow job add --name "..." --new-manager --workspace W --prompt "/skill args" --daily-at HH:MM   a fresh Manager in W each run
crow job edit --id <job-uuid> [--name ...] [--manager ... | --repo ... [--workspace ...]] [--prompt ...] [--daily-at HH:MM] [--weekdays ...] [--runtime terminal|sdk|default]
crow job enable --id <job-uuid>                 → {"job":{...}}
crow job disable --id <job-uuid>                → {"job":{...}}
crow job run --id <job-uuid>                    → {"job_id":"...","session_id":"...","terminal_id":"...","agent_runtime":"terminal"}   ignores schedule + enabled; an SDK run has "terminal_id":null
crow job delete --id <job-uuid>                 → {"deleted":true,"job_id":"..."}
crow job duplicate --id <job-uuid>              → {"job":{...}}   the copy starts disabled with a uniquified name
crow job add ... --shared [--time-zone America/New_York]   → publish to the shared jobs repo instead of config.json
crow job add --name "..." --shared --new-manager --workspace W --prompt "/crow-backlog-brief crow check" --daily-at 08:30
crow job share --id <job-uuid> [--time-zone ...]  → {"job":{...,"shared":true}}   moves a local job into the shared repo
crow job unshare --id <job-uuid>                → {"job":{...}}   back to a local job on this machine only
crow job shared-repo get                        → {configured, workspace, repo, path, cloned, remote_url, jobs, last_refresh_at, error}
crow job shared-repo set --workspace W --repo owner/repo
crow job shared-repo clear                      → this machine stops showing/firing shared jobs
```

- `add` needs exactly one schedule (`--interval-seconds` **or** `--daily-at`) and at least one `--prompt`/`--prompt-file`. `--prompt` and `--prompt-file` are repeatable and sent in that order; `--prompt-file -` reads stdin (at most once).
- On `edit`, any `--prompt` replaces the **whole** prompt list and any schedule flag replaces the **whole** schedule — so changing `--weekdays` means restating `--daily-at`. Use `enable`/`disable` instead of `edit` to toggle enabled.
- `job run` can take a while on first run (it may clone the repo); the run continues in the app even if the CLI stops waiting.
- **Manager jobs.** `--manager <session-uuid>` sends the prompts to that Manager (looked up each run) once it is idle: typed into its terminal with an empty prompt box (Claude Code), so it never joins an operator's draft, or one turn each on the SDK runtime (crow#1980). If that Manager no longer exists, the run opens another in its workspace (else `defaults.managerWorkspace`) and points the job at it. A scheduled run waits up to 30 min (or one interval) for a busy Manager, then skips; `job run` never waits and errors instead. Disabling, deleting or retargeting a job stops a run that is still waiting; nothing more is typed. One run at a time goes into a Manager; another job aimed at it counts it as busy until the first run's prompts are in (SDK: until its last turn ends). `--manager <workspace>` opens a fresh Manager there each run, seeded with the first prompt (a `/command` is wrapped so it still runs behind the workspace brief), and leaves it open, so schedule it in hours or days, not minutes. Use these for Manager loops (`/crow-backlog-brief … check`, `/crow-release`, a project skill) instead of a repo job that `crow send`s into the Manager.
- **The runtime** (`--runtime`, `agent_runtime` on `list`/`get`, `null` = follow `crow agents set --job-runtime`). A repo job's run goes on the SDK runtime only while the flag is on, the job (or the default) says `sdk`, and the job agent is Claude Code; else a terminal. On the SDK there is no terminal: each prompt is one turn, sent after the last one's turn completed (command id `job:<session>:<n>`); the session completes after the last prompt's turn, and a failed or stopped turn ends the run with the session left active. An open approval or question pauses it. `job run` returns `agent_runtime: "sdk"` and `terminal_id: null`. A Manager job runs on its Manager's runtime (a fresh one: `crow agents set --manager-runtime`; `--runtime terminal` keeps it off the SDK): `--runtime sdk` with `--manager` is refused. An edit mid-run applies from the next run.
- Each job's `runs` (newest first, last 20) says what each run did: `launched`, `sent` (`waited_seconds` if it waited), `skipped` (Manager busy) or `failed`, with a `detail`; an SDK run has `running: true`, then `finished_at`. `failing` on `list`/`get` is null until a job that is on fails twice in a row (`failures`, `since`, `error`, `session_id`, `retrying`); the web Inbox shows those.
- **Shared jobs** (CROW-1607, ADR 0036): one definition every operator sees, fired by exactly one machine per period (the date for `--daily-at`, each whole interval for `--interval-seconds`). They live in the shared repo's `refs/crow/*`, not `config.json`. `list`/`get` show them after local jobs with `"shared":true`, `last_run_at` / `last_run_by` / `last_run_machine` from the latest claim, and `edited_by` / `edited_on` / `edited_at`. Periods count from the share, then from each schedule edit, so neither fires a job on the spot. Anyone who can push to the shared repo can change what runs on every operator's machine. Every shared edit pushes to the repo and errors if it can't be reached. Local jobs behave exactly as before. A shared job runs in a repo or in a fresh Manager (`--new-manager --workspace W`, or `--manager <workspace>`), never in an existing Manager (`--manager <session-uuid>` is refused: that Manager is on one machine).
- **Shared Manager loops keep state** (#1709). A shared fresh-Manager run's terminals get `$CROW_JOB_STATE_DIR`, a directory in that Manager's own folder (writable from its sandbox). Crow restores it from `refs/crow/state/<job>` in the shared repo before the first prompt and saves it back (compare-and-swap) once the run's last turn ends, so the next run, on either machine, starts from it. Keep only small loop state there: plain files, 1 MiB each, 4 MiB and 200 files in all; a symlink, a hard-linked file or a larger file fails the save, which is logged, and the next run gets the last saved state. The run ends at the save: Crow then removes the directory, so write nothing there after the run's last turn (no Manager cron). `/crow-backlog-brief` keeps its page URL and current round there.

## Todo Commands

Durable Scratch items (CROW-1231) — the Scratch sidebar. Capture in Crow, then promote into a Manager / ticket / work session. Lives in the shared `JSONStore` (not `config.json`) and is **not** reaped by session cleanup.

```
crow todo add "text" [--tag a,b] [--priority p1|p2|p3|p4] [--note "..."] [--workspace NAME] [--agent KIND]
crow todo list [--state captured|exploring|ticketed|working|done|parked|dropped] [--tag ...]
crow todo get --id <uuid>
crow todo edit --id <uuid> [--text ...] [--note ...] [--append-note ...] [--priority ...] [--workspace NAME|""] [--agent KIND|""] [--add-tag ...] [--remove-tag ...]
crow todo done --id <uuid>
crow todo reopen --id <uuid>
crow todo park --id <uuid>
crow todo drop --id <uuid>
crow todo delete --id <uuid>
crow todo link --id <uuid> --type session|ticket|pr|custom [--url ...] [--session <uuid>] [--label "..."]
crow todo explore --id <uuid> [--agent KIND] [--workspace NAME]  → create-manager, seed an explore brief, state → exploring
crow todo ticket --id <uuid> [--agent KIND] [--workspace NAME]   → create-manager, seed a /crow-diagnose brief, state → exploring
crow todo work --id <uuid>                            → /crow-workspace off the linked ticket, state → working
crow todo talk --id <uuid> "..."                      → crow send to the item's linked Manager
```

- Items persist until acted on — unlike completed sessions, they are exempt from the 24h cleanup reaper.
- Every item carries an **agent** and a **workspace** (CROW-1387), echoed as `agent_kind` / `workspace`. `todo add` resolves each from its flag, then the Manager running it when that Manager is tagged with a workspace (`$CROW_SESSION_ID`), then the defaults (`defaults.managerWorkspace`; `agentsByKind.manager ?? defaultAgentKind`). It fails only when no workspace resolves — it never guesses one. Items from before CROW-1387 have neither and launch with the default agent and `defaults.managerWorkspace` (refused when it doesn't resolve — CROW-1386).
- `explore` and `ticket` both open a Manager and seed a brief. The brief is written to `$TMPDIR/crow-explore-<session>.md`: a fresh Manager launches with that file as its prompt (argv, nothing pasted), and a Manager that is already up is typed one line, `Read and follow the instructions in <path>` (CROW-1327). `seeded` is false only when the file could not be written or the pane never appeared; `todo talk` (or that same one-liner) can finish it. `explore` / `ticket` launch a Manager tagged with the item's workspace and running its agent; `--agent` / `--workspace` override them for that launch only. `ticket` tells the agent to run `/crow-diagnose <item-id> --yes --workspace <ws>` (CROW-1416) and finish the item by its outcome: a ticket or an epic links every issue it filed with `todo link --type ticket` (the first link moves the item to `ticketed`; an epic is linked last, so `todo work` starts it), a duplicate links the existing issue, a commitment or needs info is parked and a won't do dropped, each with the reason appended by `todo edit --append-note`. There is no repo picker. Re-linking a URL that is already on the item moves it to the end instead of adding it twice, and parking or dropping clears the pending Ticket dispatch. A Jira-tracked workspace files with the `jira` MCP, never `diagnose.sh file`. When the item's linked Manager is still up, the brief goes there instead; if that Manager's workspace differs, the response carries a `warning` and the Manager is never re-tagged. A second `todo ticket` within 15 minutes is a no-op until that URL is linked — do not call it again from the filing Manager.
- `work` needs a linked ticket (`todo link --type ticket`).
- MCP reads at `todos:read` (`list_todos` / `get_todo`); `todos:write` grants `add_todo` (capture only). `sessions:spawn` grants `explore_todo` / `ticket_todo` (#1496): `explore` / `ticket` on an item by id, with the item's own workspace and agent (no `--agent` / `--workspace` override), the item's text, note and tags marked `[via MCP: …]` in the brief, the shared 3-starts-an-hour budget, and, when the item's Manager is already up, a refusal if that Manager is the primary, blocked from MCP writes, or not at its prompt. Every other Scratch write (`edit`, `link`, state changes, `work`, `talk`) is CLI/web only.

## TUI recording Commands

Opt-in capture of a TUI on the broken surface (desktop / browser / iPad / phone). Local-first, never uploaded. Watch is `log --since` or `#/tui-recordings/:id`, never a second tmux attach.

```
crow tui record start --session <uuid> [--terminal <uuid>] [--note "..."]
crow tui record stop --id <recording-id>
crow tui record mark --id <recording-id> [--note "..."]
crow tui record list [--session <uuid>]
crow tui record get --id <recording-id>
crow tui record log --id <recording-id> [--since t]
crow tui record delete --id <recording-id>
crow tui record hud --session <uuid> on|off
crow tui record export --id <recording-id> --dir PATH   # local copy; NO RPC
```

- Start/stop/mark/hud are reachable from the iPad (not local-only).
- `export` copies from Application Support and does **not** call `rpc()`. `--fixture` is geometry + detector inputs only.

## Worktree Commands
```
crow add-worktree --session <uuid> --repo "name" --repo-path "/main/repo" --path "/worktree/path" --branch "feature/..." [--primary]
                                                 → {worktree_id, session_id, path, primary, warning?}  `warning` when the repo tracks .claude/settings.local.json: Crow hid its writes from git (skip-worktree); tell the operator
crow list-worktrees --session <uuid>
```

## Terminal Commands
```
crow new-terminal --session <uuid> --cwd "/path" [--name "Claude Code"] [--command "claude ..."] [--managed]
crow list-terminals --session <uuid>
crow close-terminal --session <uuid> --terminal <uuid>
crow rename-terminal --session <uuid> --terminal <uuid> "new name"
crow recreate-terminal --session <uuid> --terminal <uuid>   → DESTRUCTIVE: rebuilds the pane to restore scrollback; relaunches the agent with --continue
crow relaunch-agent --session <uuid>                   → open a managed terminal and resume the agent when the session has none (CROW-1295); refused on the SDK runtime
crow send --session <uuid> "text to send\n"           → to the session's agent: its agent terminal, or an SDK session's runtime
crow send --session <uuid> --queue "after this turn"   → SDK session: into crowd's queue for a next turn, instead of steering this one
crow send --session <uuid> --terminal <uuid> "text to send"
crow send --session <uuid> --wait-ready --wait-ack [--timeout 60] "brief\n" → {"sent":true,"accepted":true,...}
crow send --session <uuid> --terminal <uuid> --allow-shell "text"   → type into an agent terminal whose pane is at a shell (CROW-1540)
```

The `crow send` command writes text to the terminal. Newlines in the text are converted to Enter keypresses. To submit a command, include a newline at the end of the text. The text goes in as one bracketed paste, so a multi-line message reaches an agent TUI whole. If it can't be delivered (unknown terminal, tmux failure), `crow send` errors instead of printing `"sent": true`.

- Without `--terminal`, `crow send` goes to the session's agent (crow#1623). A terminal session's text is typed into `agent_terminal_id`. An SDK session's (`agent_runtime: sdk`) is one message to its runner: the trailing newline is dropped, inner newlines stay, nothing is typed. It steers the running turn by default; `--queue` puts it in crowd's queue for the session (`crow queue list`), sent as a next turn when the running turn ends. A stopped runner (a completed session left idle) is started on the same conversation first, with or without `--queue` (not while the queue is paused); the session keeps its status (crow#1685). It is refused while the runner is starting or reconnecting, for an archived session, and while the agent waits on an approval or question (answer it with `crow approve` / `crow answer-question`). `--terminal` on an SDK session must name a Shell tab, never its agent; `--queue` doesn't go with `--terminal`. Run inside a Crow session, `crow send` (and `crow quick-action`) pass `$CROW_SESSION_ID` as `from_session`: the target counts it as another session's input, never as an operator touch, and an SDK send prints `"origin": "session"` (crow#1812).
- `agent_state` (on `get-session` and `list-sessions`): `starting` (launched, no hook yet), `idle` (ready for input), `working`, `waiting_permission`, `usage_limited`, `exited`; `null` without an agent terminal. `last_prompt_at` is the last `UserPromptSubmit`.
- `children` (on a parent's `list-sessions` row, crow#1830): its child sessions, oldest first, each `{id, name, kind, status, pill, pr}`. `pill` is `approval|question|working|exited|usage_limit|failed|waiting_children|completed|null` (`waiting_children`: its own children, other than Managers, are live); `pr` is null or `{label, url, state: open|merged|closed|null, checks, review, …}`. No key without children. A parent with a live child (not completed or archived, and not a Manager) isn't auto-completed when its PR merges or its ticket closes; it completes on the first poll after its last child finishes or is deleted (crowd keeps the closed ticket it held on, and reads a ticket that has left the board's day-long closed search directly). `crow set-status <id> completed` still completes it and returns `live_children`, counting every live child here, not only `spawn-child` ones (archiving's `live_children` counts only `spawn-child` ones).
- `inbox_at` (on `list-sessions` rows, crow#1819): when the session last came back to the operator, the latest of created, last prompt (an SDK run's start), latest run end and request opened. `list-sessions` also returns `flags`: each global trial flag's key and whether it is on, and `failing_jobs`: the scheduled jobs that keep failing (see Job Commands).
- SDK sessions (`agent_runtime: sdk`, #1621) take `agent_state`, `activity` and `attention` from their runtime events and runner, never from hooks; `agent_terminal_id` is always null, `exited` means no runner, and right after `crowd` starts every SDK session reads `starting` until its runner is known. They alone add `pending_request` (`{id, kind, tool_name, since, response_capability}`), `doing_now` ("Running swift", "Waiting for approval: Bash"; a command's program only, never its arguments), `running_subagents`, `background_tasks` (`[{task_id, kind, description, started_at, parent_task_id}]`: a background command, Monitor, subagent or workflow still running, turn or no turn; #1696), `last_error_class`, `working_since`, `latest_run_completed_at` and `unseen_completion` (the latest run completed after the last `mark-session-visited`, or after creation if never opened). crowd stops the runner of a session idle for 10 minutes to free its memory (#1818); it still reads `agent_state: idle`, and any message or Crow prompt starts a runner on the same conversation. A background command, subagent or workflow left running after the turn keeps the session `activity: working` (`doing_now` "1 background command: make") with no `unseen_completion` until it ends; a Monitor doesn't. Its `agent_state` stays `idle` (a message starts a run beside it), so `send --wait-ready` and `wait --until idle` don't wait on it. Leaving `working` waits 2 s, so a queued next run never reads `done`; a pending request, `exited`, `usage_limited` and a failed run show at once.
- `exited`: the agent is gone and its pane is a bare shell (it crashed, or Codex updated itself and quit), or a relaunch brought nothing up within 60s. `crow send` to that terminal errors (`the agent isn't running: its pane is at a shell`) rather than letting the shell run the text; a bare agent launch such as `"claude --continue\n"` is still allowed (binary, flags, at most `resume`/`continue`; prose that starts with an agent's name is refused), and `--allow-shell` types anything into the shell. Crow holds auto-respond prompts, notifies once (`agentExited`), and never relaunches on its own. Relaunch restarts the agent that last ran in that terminal, not the session's configured kind.
- `usage_limited` (with `usage_limit: {since, resets_at, source, message}`): the agent hit its account's usage limit (Codex). Don't `crow send` until `resets_at`: the text is lost (Codex's rate-limit picker can even take the Enter and switch the model). Crow holds auto-respond prompts and sends them once after the reset.
- After `create-manager` or a relaunch, don't sleep or grep transcripts: `crow wait --until idle`, or `crow send --wait-ready` to paste only once the agent is idle. `--wait-ack` reports whether the agent picked the text up (`accepted`), and exits non-zero with `accepted: false` on timeout. Both flags need the agent as the target: no `--terminal`, or `--terminal` set to `agent_terminal_id`. On an SDK session leave `--terminal` off; there `--wait-ack` counts the runner's ack of the message (`"accepted_by": "runtime"`), and `--wait-ready` sends at once to a stopped runner, which the send starts.
- Sending to the agent terminal of a session whose `context` is `large` and `cache_expired` still sends, then prints `crow: warning: sent into a cold session: …` on stderr with the token count (CROW-1499). stdout stays pure JSON. Before waking a big idle session, check `context` in `get-session` and ask whether the message is worth a full cache rebuild.

## Agent Input Commands

Answer, approve and stop an agent without typing keys (crow#1623), queue messages and set the model for one (crow#1631), and stop one of its background tasks (crow#1697). `approve`, `interrupt`, `stop-agent-task`, `queue`, `get-agent-options` and `set-agent-options` are for SDK sessions (`agent_runtime: sdk`); `answer-question` works on both.

```
crow answer-question --session <uuid> --answers '[{"selected":[1]},{"other":"text"}]'      → answers the one open question
crow answer-question --session <uuid> --request <request_id> --answers '[...]'             → or --tool-id <tool_use_id>
crow approve --session <uuid> --decision accept|always|decline|cancel [--request <request_id>] [--feedback "why"]
                                                → {session_id, request_id, decision}
crow approve --session <uuid> --request <request_id> --decision accept --answer team=Web [--answer labels=bug ...]
                                                → fills in an MCP server's form (Codex): one --answer per field or choice, `id=` sends it empty; ids are get-session's pending_request.questions[].id
crow interrupt --session <uuid> [--force] [--with-children]
                                                → {session_id, outcome: idle|interrupt_requested|force_stopped, ..., children?: [{session_id, name, outcome: interrupt_requested|force_stopped|idle|skipped|error, error?}]}
crow stop-agent-task --session <uuid> --task <task_id> | --all
                                                → {session_id, task_id, stopped, status?, reason?} | {session_id, all, stopped, tasks: [...]}
crow queue list --session <uuid>                → {session_id, paused, pause_reason, entries: [{id, position, text, attachments, queued_at}]}
crow queue remove --session <uuid> --id <id>    → {..., removed, entry}
crow queue send-now --session <uuid> [--id <id>] → {..., sent, sent_id, mode: steer|queue}
crow get-agent-options --session <uuid>         → {model, effort, model_default, effort_default, permission_mode, models, effort_levels, permission_modes, auto_per_model, context_window, ultracode: true|false|null, catalog: live|cached|none}; with model_default / effort_default true, model / effort are the defaults in effect
crow set-agent-options --session <uuid> [--model ID|default] [--effort LEVEL|default] [--permission-mode default|acceptEdits|auto] [--ultracode true|false]
                                                → {session_id, model, effort, permission_mode, ultracode?, applied: now|after_turn|next_start, checked, warning?, note?}
```

- `answer-question` takes one answer per question, in order: `selected` is zero-based option indexes (one for a single-select question), `other` is free text. With no `--tool-id` or `--request` it answers the session's one open question, and errors listing the ids when there are several. On an SDK session the answers go to the runner as data; on a terminal session Crow drives the picker. An SDK question that is no longer live (the runner restarted, or it was answered) is refused: use `crow send`.
- `approve` answers an open approval (a command, edit or tool the agent asked to run). With no `--request` it answers the one open approval. `always` is "Always allow this session" (also spelled `accept-for-session`): it keeps Claude Code's suggested rule for this session only, and is refused when the request doesn't offer it. `--feedback` (or `--message`) goes with `decline` only and reaches the agent as what to do instead. Questions go through `answer-question`, not here. A pending MCP form shows in `get-session` as `pending_request` with `reason` (the server's message, and any default no answer can send) and `questions` (`{id, header, question, multi_select, options, default, required}`): read the ids there before `--answer`. A field left out gets its default; `--answer id=` sends it empty; a `required` field can't be sent empty.
- `interrupt` stops the running turn and waits up to 20 s for it to stop, polling `get-session`. Background commands, Monitors and subagents keep running (crow#1698): `stop-agent-task` stops those. A turn that doesn't stop prints a warning naming `--force`, and exits non-zero. An idle session is a no-op and exits 0. `--force` kills the runner's agent outright whenever a runner is attached, turn or no turn (the way out for a stuck agent).
- `stop-agent-task` stops one background task (a command, Monitor, subagent or workflow; its `task_id` is in the `task.updated` events of `crow agent-events`), or with `--all` every running non-housekeeping one, and leaves the session running: no turn is interrupted. It waits up to ~5 s per task. Not stopped: `reason` is `not_running` (it ended first; `status` says how), `timeout`, `unsupported`, `failed` or `unknown_task`, and it exits non-zero unless every task stopped or had already ended. A `--task` that isn't running is refused; `--all` with no runner stops nothing.
- The SDK message queue (crow#1631) is crowd's, per session, and shows as `agent_queue` on session rows. When a turn ends normally crowd sends the first queued message as the next turn. A Stop, a Force stop or a failed turn pauses a queue that has messages (`paused: true`; an empty one never is): nothing starts on its own until you send a message or `queue send-now`. A message being sent can't be removed. `send-now` steers into a running turn, else starts one. A repeat of `remove` or `send-now` is a no-op (`removed`/`sent`: false). While a Stop is in progress, `agent_runner.stop.phase` is `stopping`, `closing` (10 s), `unresponsive` (20 s, or the runner says so: use `--force`) or `force_stopping`.
- `set-agent-options` is kept on the session and reapplied at every start, restart and recovery. `--effort` takes the session's agent's levels: Claude Code's `low`, `medium`, `high`, `xhigh`, `max`; Codex's `none`, `minimal`, `low`, `medium`, `high`, `xhigh`. The running agent gets it now when idle, else when the turn ends (`applied`). A model this session's Claude Code doesn't offer, an effort the model lacks, Claude Code's Auto on a model without it (Codex's takes any), and other modes (`plan`, `bypassPermissions`) are refused. With the session's model list unknown (Claude Code hasn't run since crowd started), the change is saved unchecked (`checked: false`, with a `warning`). A new model keeps the effort only if its list shows the model offers it; otherwise the effort goes back to the default and `note` says why. `default` resets the model or effort to Claude Code's default. `permission_mode` in the output is the one Claude Code reports. Reading options never starts Claude Code. `--ultracode` (standing workflow orchestration; many more tokens) needs a running Claude Code that reports it (`get-agent-options` `ultracode` not null), is never kept, and ends with the runner.
- Crow's own prompts (auto-respond, quick actions, the merge notice) reach SDK sessions as queued messages. They are held while the runner isn't attached, while a request is open, or while the runner's usage limit (`agent_runner.usage_limit`) is in force, and sent once that clears: the reset passes, a turn completes, or the runner reports nothing rejected.
- `approve` and `answer-question` read requests from Crow's event store. A request the runner holds that the store hasn't recorded yet can't be answered; the error names it and points at `crow interrupt`.

## AWS Sign-in Commands

Wait for the operator to sign in to AWS instead of asking them to say they did (crow#2014).

```
crow aws check --profile <name>                 → {profile, state, signed_in, expected_account, found_account, message}; asks AWS now
crow aws wait --session <uuid> --profile <name> --step "read the logs" [--step "..."]
                                                → {session_id, waiting, ...same fields}
crow aws cancel-wait --session <uuid> [--profile <name>] → {session_id, cancelled: [profile]}
crow aws status                                 → {profiles: [{name, account}], waits: [{session_id, session_name, profile, steps, since, state, ...}]}; runs no AWS command
```

- Just before a step that needs AWS, run `check`. Go on only with `signed_in: true`. Otherwise `wait` with one `--step` per step that waits, do what needs no AWS, and end the turn. Crow sends the session one message naming the steps once the profile reaches the expected account. `waiting: false` means it is signed in already: go on, no message follows.
- `state`: `signed_in`, `signed_out`, `other_account` (`found_account`: run nothing against it), `not_added`, `no_profile`, `no_cli`, `no_answer`, `failed`, `unknown`. All exit 0.
- `not_added`: Crow runs no AWS command until the operator adds the profile and its account number in Settings → Integrations → AWS (no verb). Tell them once and leave the wait in place.
- Waiting again on the same profile adds steps. A wait survives a crowd restart and ends when the session is told, withdraws it, or is completed, archived or deleted.
- The operator signs in from the Inbox card, on their Mac or from a phone, or with `aws sso login` anywhere on this machine.

## Maintenance Commands

Need tmux on the daemon host; otherwise they error with "… requires tmux on the daemon host".

```
crow restart-manager                            → relaunch the Manager's agent in place (primary Manager only; new terminal UUID; on the SDK, restarts its runner on the same conversation)
crow restart-tmux-server                        → DESTRUCTIVE: kills every pane (all agents die), then rebuilds every terminal
crow reload-tmux-config                         → `tmux source-file` the bundled config into the live server (non-destructive)
crow launch-agent --terminal <uuid>             → launch the session's coding agent in a shell-ready terminal
crow retry-readiness --terminal <uuid>          → re-arm the readiness watch for a terminal whose first attempt timed out
crow open-in-vscode --session <uuid>            → open the session's worktree in VS Code on the host
crow open-terminal --session <uuid>             → open a macOS Terminal.app window at the worktree (host GUI, NOT a Crow tab)
```

- `restart-tmux-server` returns as soon as the teardown is done — the rebuild continues in the background, so don't chain a `crow send` right after it.
- `launch-agent` / `retry-readiness` take **only** `--terminal` (no `--session`), and their `{"ok": true}` means the request was accepted, not that it applied — the daemon no-ops them unless the terminal is in the right state.
- `open-terminal` is macOS-only and is not `new-terminal`: it opens Terminal.app on the host rather than a tab inside Crow.

## Inspection & Analytics
```
crow list-artifacts --session <uuid>  → {"files":[{name,kind,size,mtime,url,path}],"images":[…images only…],"pages":[{kind:"page",url,title,surface,waiting,…}],"dir":"..."} — images and videos (mp4/webm/mov; kind image|video) agents dropped in $CROW_ARTIFACTS_DIR (use path/dir, not url), plus the decision pages the session registered (`crow page list --session` fields)
crow get-scorecard                    → the efficiency scorecard itself (grade, weekly rollups, baseline, per-session rows); timestamps are epoch ms
crow get-scorecard | jq '.attention.weeks[-1]'   → this week's operator-attention row (crow#1812): merged, merged_untouched, touches per merged PR, needs-you waits
crow get-merge-numbers [--repo owner/name]  → {pipeline:{targets,repos:[{repo,recent,normal,alerts,days:[…30 UTC days, newest first],error,…}],not_read},evals:[{suite,command,last|null}]}: CI suites, branch updates, Ship-to-merge time and the wait for a person per merged PR, and each eval suite's last run on this machine. null = can't be given; never starts an eval
crow rebuild-scorecard                → backfill analytics snapshots; {"rebuilt":true}; errors when telemetry is off
crow get-state                        → the daemon's ENTIRE state snapshot; large, capped at 1 MB — prefer list-sessions / get-session / list-links
```

## Board & Workflow Commands

The CLI half of the web Ticket Board / Reviews board buttons — drive the board without a browser. The three read/refresh verbs need only a provider-configured daemon; the session-spawning verbs additionally need tmux on the daemon host.

```
crow list-tickets                               → {issues:[...], counts:{...}, done_last_24h:N, loading:bool}
crow list-reviews                               → {reviews:[...], loading:bool, loaded:bool (false until the first poll after crowd starts), unseen:N, group_counts:{...}, group_order:[...], group_announces_new_request:{...}, hidden_by_filters:N}
crow refresh-tickets                            → {"ok":true}   (awaits the poll; see note below)
crow work-on-issue --url "..." [--wait] [--cascade [--cascade-flags "..."]] [--agent KIND] [--model M] [--effort E] [--permission-mode plan|default|acceptEdits|auto]
                                                → {"ok":true,"route":"start-work","status":"dispatched"|"already_dispatching"}; with --wait the outcome: {"status":"ok","session_id","session_name"} | {"status":"error","step","message","fallback_manager":{"id","name"}?,"no_fallback_reason"?} (exit 1) | {"status":"already_dispatching"} (exit 1: another start has it)
crow batch-work-on-issues --url "..." [--url "..."] [--urls-file FILE|-]  → {"ok":true,"sent":N,"rejected":[...],"results":[{"url","status"}]}
crow explore-issue --url "..."                  → the same as work-on-issue, for a read-only exploration
crow batch-explore-issues --url "..." [--url "..."] [--urls-file FILE|-]  → {"ok":true,"sent":N,"rejected":[...],"results":[{"url","status"}]}
crow start-review --url "<pr-url>" [--runtime terminal|sdk] [--agent KIND] [--model M] [--effort E] [--permission-mode plan|default|acceptEdits|auto]  → {"session_id":"<uuid>"}
crow start-preview --url "<issue-or-pr-url>"    → {"url","kind":"issue|pull_request|unsupported","repo","number","title","author","state","mine","self_review","workspace","clones_repo","session":{"id","name","kind"}|null,"problem"}   (reads only: what the link would start)
crow start-options                              → {"agents":[{"kind","name","available","work_runtime","manager_runtime","review_runtime","sdk_problem","models":[...],"effort_levels":[...],"permission_modes":[...]}],"defaults":{"work","manager","review"}}
crow start-work --url "<issue-url>" [--explore | --cascade [--cascade-flags "..."]] [--unattended] [--runtime terminal|sdk] [--agent KIND] [--model M] [--effort E] [--permission-mode plan|default|acceptEdits|auto]
                                                → setup.sh's JSON: {"status":"ok","session_id","terminal_id","runtime","worktree_path","branch","retries":[...]} | {"status":"error","step","message","partial":{"session_id"?,"workspace"?},"retries":[...]}   (exit 1 on error; both have "cloned_path" when it cloned the repo first)
crow spawn-child (--repo REPO --task "..." [--base-branch B] | --pr "<pr-url>") [--parent <uuid>] [--workspace NAME] [--name "..."] [--no-notify] [--host this|<id|label>|auto] [--agent KIND] [--model M] [--effort E] [--permission-mode plan|default|acceptEdits|auto]
                                                → {"session_id","name","worktree_path","branch","workspace","repo","parent_session_id","notify_parent","permission_mode","took_over_worktree","agent_started","pr_url"?,"pr_link_id"?,"parent_notice"?,"warning"?}
crow pr-offer list [--session <uuid>]           → {"offers":[{"session_id","session_name","url","number","repo","branch","reasons":["custom_link"|"worktree"|"add_link_skip"],"since","headline"}]}
crow pr-offer dismiss --session <uuid> --url "<pr-url>"  → {"session_id","url","dismissed":true,"already_dismissed":bool,"withdrawn":N}
crow inbox dismiss --kind merge_alert|failing_job|release --id <owner/name|job-uuid|release-id>  → {"kind","id","dismissed":bool} — hides that Inbox card until something new; a session is set aside with snooze-session
crow dispatch-log [--limit N]                   → {"capacity":200,"entries":[{"url","at","origin","explore","status","session_id","session_name","step","message","fallback_session_id","fallback_session_name","no_fallback_reason","cloned_path"}]}   (newest first)
crow review restrip --session "$CROW_SESSION_ID" → {"ok":true,"clone_path":"...","removed":[...]}   (review sessions only, right after gh pr checkout)
crow review body-dir --pr "<pr-url>" [--session "$CROW_SESSION_ID"] → {"dir":"...","body_file":".../body.md","target":"owner/repo#N"}
crow review post --pr "<pr-url>" --body-file "<body_file>" --approve|--request-changes [--check-only]
                                                → {"ok":true,"posted":true,"target":"owner/repo#N",...}   (REFUSED to post: … and exit 1 on a mismatch)
crow review post --pr "<pr-url>" --body-file "<body_file>" --approve|--request-changes --self-review --head-sha <sha>
                                                → {...,"self_review":true,"event":"--comment","status_state":"success|failure","head_sha":"..."}
crow review self-start --pr "<pr-url>" --head-sha <sha>  → {"self_review":true,"status_state":"pending",...} | {"self_review":false,"own_pr":bool,"reason":"..."}
crow review line --pr "<pr-url>" [--round N] [--baseline L@R] --approve|--request-changes [--growth-note]
                                                → {"ok":true,"target":"owner/repo#N","line":"<!-- crow:review-line --> …","changed":true}   (exit 1 when gh can't read or save the PR)
crow create-manager [--agent claude-code|cursor|codex|opencode] [--workspace NAME] [--name "..."] [--prompt "..." | --prompt-file PATH|-] [--runtime terminal|sdk] [--host this|<machine>|auto] [--model M] [--effort E] [--permission-mode plan|default|acceptEdits|auto]
                                                → {"session_id":"<uuid>","name":"Manager N","workspace_id":…,"workspace_name":…,"agent_runtime":"terminal|sdk","seeded":bool}
crow create-manager --workspace Corveil --runtime sdk --prompt-file "$TMPDIR/brief-$CROW_SESSION_ID.md"   (an SDK Manager: no terminal, the brief is its first message)
crow create-manager --workspace Corveil --name "review crow-1078" --prompt-file "$TMPDIR/brief-$CROW_SESSION_ID.md"   (hand work to a new Manager in one call)
crow quick-action --session <uuid> --action fixConflicts|addressChanges|fixChecks|mergePR|reReview
                                                → {"dispatched":bool,"action":"...","reason":"..."}
crow quick-action --session <uuid> --action mergePR [--head-sha <sha>] [--via-agent]
                                                → {"direct":true,"result":"merged|refused|branch_updating|merge_failed","gate":"...","reason":"...","can_ask_agent":bool}
```

- `list-tickets` / `list-reviews` print the board payload verbatim — filter with `jq`. A ticket with `linked_session_id: null` (or a review with `review_session_id: null`) is one nothing is working yet.
- Each ticket names its epic: `parent_key` (`org/repo#N` for a GitHub sub-issue, the Jira `parent` key), `parent_summary`, `parent_url`, `parent_state` (the epic's own `open` or `closed`, GitHub only) and `parent_progress` (`{done,total}` over all the epic's sub-issues, GitHub only). `sub_issues` is the ticket's own `{done,total}`, and `is_epic` is true for an issue labelled `epic` that has sub-issues. Group by epic with `jq 'group_by(.parent_key)'` over `.issues`.
- Each review carries a `group` — `in_review`, `not_approved_yet`, `waiting_on_author`, or `recently_completed` — matching the web board's four sections exactly (one payload, one rule). `group_order` is the display order, `group_counts` counts **every** group including empty ones, and `group_announces_new_request` says which groups may chime `reviewRequested` (the last two never do — they fill when work *leaves* your queue). Reviewing clears GitHub's pending request, so anything you have already answered is invisible to `review-requested:@me` and reaches the board through a separate `reviewed-by:@me` pair of searches: `waiting_on_author` is every open PR whose last word from you was CHANGES_REQUESTED or COMMENTED (no time limit — the ball is with the author, however long that takes), and `recently_completed` is a 24-hour tail of PRs that merged or closed, plus ones you approved that haven't merged yet. `recently_completed` includes PRs someone else approved and merged after your review, and its rows are never offered for review (`kickoff_action` is always `skip`). `waiting_on_author` rows are suppressed the same way — no Start Review button, not tickable in the board's batch mode — but only while the PR's `head_ref_oid` still matches `viewer_last_reviewed_head_sha`, the head your last verdict was submitted against. When the author pushes without re-requesting you the PR stays under that heading with something genuinely new in it, so the action flips back to `create`; an unfetched SHA on either side also keeps the button, since suppressing claims there is nothing to look at and a partial fetch cannot support that claim. Anything still in the requested queue is `not_approved_yet` no matter what you decided last round — a PR re-requested after your verdict is asking for something, so it never hides under a finished heading. `hidden_by_filters` counts requested reviews that `ignoreReviewLabels`/`excludeReviewRepos` hid — a non-zero value with an empty board means the filters, not GitHub.
- `review restrip` (CROW-1492) is how a review removes the PR head's harness config after `gh pr checkout`: the daemon deletes `.cursor` `.grok` `.agents` `.agent` `_agents` `_agent` `.gemini` `.muse` `.codex` `.mcp.json` `.claude/settings.json` `.claude/settings.local.json` from the session's own `crow-reviews/` clone, outside the agent's sandbox. Working tree only. A non-review session, or any path left after the strip, is a non-zero exit: stop the review. Don't use your own `rm` instead, since Claude Code's sandbox blocks writes to `.claude/settings*.json`.
- `review body-dir` / `review post` (CROW-1543) are how a review posts its verdict. `body-dir` makes a new private (0700) directory under `$TMPDIR` that records the PR; write the body to its `body_file`. `post` runs `gh pr review <url> <flag> --body-file <file>` only when that file is from this PR's directory, the body has exactly one `**Recommendation:** Approve|Request Changes` line matching the flag, and exactly one `**PR:** owner/repo#N` line naming the PR. Then it removes the directory. Otherwise it prints `REFUSED to post:` and why, exits 1 and keeps the file. Both run locally, with no daemon. Never post a review from a fixed `$TMPDIR` file: every session shares `$TMPDIR`, so overlapping reviews posted each other's text.
- `review line` (crow#1816) rewrites the PR body's one `<!-- crow:review-line -->` line after a review round: agent, round N, diff size, the growth note's baseline, verdict. `--growth-note` adds "growth note" when the diff has grown past the threshold; it is not a verdict and doesn't affect one (crow#1937). Pass all three exactly as Crow passed them to the review. It reads and saves the body with the agent's own `gh`, changing nothing else, with no daemon. Never rewrite a PR body by hand for it. Nothing reads the line back: crowd keeps the count and the baseline.
- `review self-start` / `review post --self-review` (CROW-1766) are how a review of your own PR posts, in a repo a workspace opts in with `--self-review-repo`. GitHub refuses `--approve`/`--request-changes` from the author. `self-start`, run after checkout with `git rev-parse HEAD`, sets `crow/review` to `pending` on that SHA, or prints `self_review: false` and sets nothing; with `own_pr: true` (your PR, self-review off for the repo) stop the review. `post --self-review --head-sha` makes the usual checks, then posts the body with `gh pr review --comment` and sets `crow/review` on that SHA: `success` for `--approve`, `failure` for `--request-changes`, finding counts as the description. Both refuse a PR the `gh` viewer didn't write and a repo no workspace opts in, and read the opt-in from the daemon (`workspace-list`).
- **Starting from a ticket link** (crow#1804, crow#1988, ADR 0048): `work-on-issue`, `explore-issue`, the batch verbs, `todo work`, MCP `start_work`, the `crow:auto` / `crow:explore` watcher (`--unattended`) and an issue link in the web UI's New all run `start-work` in `crowd`, at most 3 at once, with no Manager. Each call answers once its start is under way; `--wait` waits for the outcome (at most 10 minutes). The outcome is one `crowd-automation.log` line and a `dispatch-log` entry (the last 200, kept across restarts), and a created session sends the Auto-Workspace Created notification. A failure (crow#1806) opens an extra Manager `setup <repo>-<n>`, tagged with `partial.workspace`, else the workspace claiming the repo, else `defaults.managerWorkspace`, whose brief holds the URL and the error JSON; the log line and notification link it. With no workspace at all (or a `resolve_names` collision, or an `agent_options` refusal: an option the session can't take, before anything is made) no session is made, and `list-tickets` puts `dispatch_error` (`step`, `message`, `fallback_manager_id`, `fallback_manager_name`, `no_fallback_reason`, `at`) on the ticket's row until its next start. URLs must be `http(s)` with no whitespace or control characters; `start-review`'s isn't checked that way.
- `--agent`, `--model`, `--effort` and `--permission-mode` (crow#1988) pick how a new session's agent runs; `start-options` lists what each agent takes. A model, an effort and a mode need the SDK runtime: a session that would run in a terminal refuses them, and nothing is created. `start-work`, `work-on-issue`, `start-review` and `spawn-child` refuse an agent they can't start the same way. A child never gets a mode that lets it do more than its parent. Leave them out unless you were asked for one: the defaults are the operator's.
- `start-work --cascade` (also `work-on-issue --cascade`) starts an epic's **cascade session**: a work session on the epic, named `{repo}-{number}-cascade-{slug}`, that follows the `crow-cascade-epic` skill and starts each sub-ticket's session as its child. It writes no code and opens no PR. `--cascade-flags "--gate auto --reviewer octocat"` is what `/crow-cascade-epic` takes after the URL. Not with `--explore`. Rows carry `is_cascade`; if the epic already has such a session, use that one.
- `start-preview` says what a link is and who holds it, before you start it: `session` is a live session that already has it, `problem` why it can't be started.
- `start-review` refuses a PR the `gh` viewer wrote, whoever asks, unless its repo is a self-review repo (crow#1916): no session, clone or label. That is the operator's setting, not something to work around.
- `start-review --runtime sdk` runs the review on the SDK runtime: its agent loads only user settings, none of the clone's `.claude/` settings, `CLAUDE.md`, `.mcp.json`, subagents or commands, and gets Crow's hooks and allowlist from `crowd`; the first message is the review skill, inlined. Refused, nothing cloned, while the SDK runtime is off, or for a review agent the SDK runtime can't start here (it runs Claude Code, Codex and OpenCode). Without `--runtime`, `agents set --review-runtime` decides (the board, `batch-start-review`, MCP `start_review` and auto reviews too).
- `start-work` (crow#1803) is `/crow-workspace <url>` for one ticket, run in `crowd` with no LLM: it parses the GitHub, GitLab or Jira URL, finds the workspace and clone, fetches the ticket, default branch and any open PR, renders the skill's prompt to `{devRoot}/.claude/prompts/crow-prompt-{session}.md`, and runs `setup.sh`. A workspace folder that holds only linked worktrees of a repo leads to their main clone wherever it sits (its real path is `--repo-path`, and it must sit under `devRoot`; a clone in the folder wins), and when those worktrees' clone can't be read the `resolve_workspace` error names it rather than asking for a second clone (crow#1861). When no folder leads to a clone of a GitHub repo, it asks GitHub for the current names of the clones that are there: one whose `origin` has the repo's old name is used as it is (its `origin` isn't rewritten). With none, and exactly one workspace claiming the repo, it clones it into `{devRoot}/{workspace}/{repo}` (at most 5 minutes; allow the call 10) and names the clone in `cloned_path`. It never clones when that lookup fails (`resolve_workspace`, saying so), when no workspace or several claim the repo, when something is already at that path, or for GitLab and Jira; a failed clone is step `clone_repo` with git's own error. Names are fixed: `{repo}-{number}-{slug}`, the slug being the title's first four non-stopwords (lowercased, ≤ 40 chars), or `{repo}-{number}` when none is left; an open PR's `headRefName` is used unchanged when that PR closes the ticket or its branch names it (never for a mere mention, or a fork's PR). `--unattended` embeds only comments from `OWNER`/`MEMBER`/`COLLABORATOR`, the author and the signed-in user (none on GitLab or Jira). It retries the known errors once each (CROW-1218's empty worktree list, a branch checked out in a clean worktree matching origin, a partial session, and two `setup.sh` itself retries: a failed `git fetch` and a `new-session` crowd didn't answer) and names them in `retries` (`crow-1218-missing-worktree`, `branch-checked-out`, `partial-session`, `git-fetch`, `new-session-reply-lost`); the last is repeated with the same `--request-key`, so it never makes a second session (crow#1935). If crowd stays unreachable or predates request keys, nothing is repeated and the `new_session` error's `message` says how to find the session; any other failure is the structured error. `warnings`, when there, says that assigning the ticket or moving its board card failed or is still running (they run beside the agent's launch) and names the log: pass it on, the session is fine. A worktree path that already exists is refused (`step: resolve_names`). `partial.workspace` is the workspace it resolved, once it got that far. New, the board, Scratch, MCP and the label watcher all run it. `/crow-workspace <url>` is a wrapper over it: on `ok` it reports and stops, and on an error it runs the skill's full flow (with `--session-id` from `partial`).
- `spawn-child` (crow#1823) keeps **one session, one PR**: when your work needs a second PR, hand it to a ticketless child session instead of opening it yourself. `--parent` defaults to `$CROW_SESSION_ID`, `--workspace` to the parent's. `--repo R --task T` makes `{devRoot}/{workspace}/{repo}-{slug}` on `feature/{slug}` off the default branch (`-2`, `-3` on a collision; the repo must be cloned in the workspace); its PR links to the child by branch. `--pr URL` (an open GitHub PR, same repo, not a fork, held by no other live session) makes `{repo}-pr-{number}-{slug}` on the PR's branch and gives the child the PR link at once; if the branch is checked out in another of the parent's worktrees, the child takes that worktree over, and its `warning` says to stop editing, committing or pushing there (refused for the parent's primary worktree, or a branch checked out anywhere else). `--name` must be no other session's. The child is a Claude Code work session (`--agent codex`, `opencode`, `grok` or `antigravity` for those) on the SDK runtime (refused unless `crow agents set --sdk-runtime true --work-runtime sdk`), with the parent's model and effort, never auto permission mode unless the parent is in it. At most `defaults.maxLiveChildren` (5) live `spawn-child` children per parent; other sessions that record it as parent don't count. With no parent (outside a session, no `--parent`) it starts a top-level ticketless session in `--workspace`, as the web UI's New does (crow#1834). A task child is told to write its PR body itself: the task (or a summary) and how it verified the change (ADR 0039 rule 5). A refusal means nothing was created. `agent_started: false` comes with a `warning` naming the `crow start-agent` retry. MCP: `spawn_child`.
- **Child notices** (crow#1831): a child tells its parent when its run ends or fails, its PR merges or closes, or it waits on a question or an approval. The parent gets a queued message, one line per child, like ``[crow] Child `name` (<id>): PR #12 merged. `crow get-session --session <id>` ``, after its turn ends or its open request is answered (a stopped or parked parent is resumed for it). Read the child with `crow get-session` and act on it; answering the child's own requests stays with the operator. One child adds at most one line per `defaults.childNoticeMinutes` (10). `--no-notify` turns a child's notices off. `notify_parent` on a session row is true/false for a `spawn-child` child, null otherwise. `crow interrupt --with-children` stops those children's running turns with the parent's; `crow set-status <parent> archived --with-children` archives them too; a session that only records the parent is never touched. After a Stop, a parent's notices wait for its next message.
- `pr-offer` (crow#1833) lists the second PRs Crow caught: an open, non-fork PR no live session holds, that a work session linked as `custom`, has checked out in a non-primary worktree, or tried to `add-link --type pr` after it already had one (that skip answers `"reason": "session_has_pr"` and a `hint`). Accept with `crow spawn-child --parent <uuid> --pr <url>`; `dismiss` means "not separate work" and the PR is never offered to that session again. `list-sessions` / `get-session` rows carry the same `pr_offers`; the web Inbox shows them as Second PR cards. Crow never spawns the child without asking. The Inbox, `crow spawn-child --parent <another session>` and MCP `spawn_child` for another session tell the parent's agent when its child takes over one of its worktrees (`spawn-child` RPC param `notify_takeover: true`, which the CLI sends when `--parent` isn't `$CROW_SESSION_ID`; answer `parent_notice`: `sent`, `queued` or `not_sent`): stop editing, committing or pushing there. `spawn-child` refuses a branch checked out in the parent's primary worktree (`parent_primary`): switch that worktree back to your own branch, then run it again. A GitLab MR's skip hint says to link it as `custom` instead (`spawn-child` takes only GitHub PRs).
- `explore-issue` / `batch-explore-issues` are the Start Exploring siblings: same URL rules, same RPCs with `explore: true`. The session is still `kind=work`, tagged `isExplore`.
- `batch-work-on-issues` sends `--url` values first, then the lines of `--urls-file`. Bad URLs come back in `rejected` instead of failing the batch.
- `quick-action` returns `dispatched:false` + `reason` with a **zero** exit code when the session has no agent terminal or no linked PR — branch on `dispatched`, not the exit code (for a direct `mergePR`, on `result`, below).
- `quick-action --action mergePR` on a GitHub session merges through the daemon (CROW-1598): no agent turn, and it works with no terminal or with the agent exited or rate-limited. It re-reads the PR and merges only if it is open, not a draft, `MERGEABLE`, approved (by the board's rule, which counts an approving latest review when the repo requires none), checks `SUCCESS` and `CLEAN`, with the repo's method (squash when allowed) and `--delete-branch`, never `--admin`. `--head-sha` (full, or 7+ hex as a prefix) must still be the PR's head, and the merge is pinned to it (`gh pr merge --match-head-commit`), so a push since aborts it as `refused` with `gate: "head-changed"`. A `BEHIND` PR gets its branch updated instead (`branch_updating`): merge again once checks pass. Where the merge train acts, it sets the PR to Ship and puts it at the front (`on_train`): accepted, and merged later. Branch on `result` (`dispatched` is true only for `merged`). On `refused`/`merge_failed` with `can_ask_agent: true`, `--via-agent` sends the old merge prompt. After a merge a running agent gets a one-line notice that its branch is gone. GitLab keeps the prompt path.
- `refresh-tickets` awaits the poll, so a following `list-tickets` sees the new data. It returns `{"ok":true}` without polling when a refresh is already in flight or the provider is rate-limited.
- `create-manager --agent` is used as given — an unrecognized kind is not rejected, so a typo stamps the Manager with a kind no agent is registered for. Omit `--agent` to get the configured Manager default.
- `create-manager --workspace` tags the extra Manager with a workspace for life (CROW-1382): it launches with that workspace's gateway, or with none when the workspace has none (never `managerGateway`, CROW-1478), ships its transcripts per harness conversation when the workspace has `--upload-session-logs` on, and starts with the workspace's provider, repos and custom instructions. Every extra Manager needs one (CROW-1386): omitted, it comes from the calling tagged Manager (`$CROW_SESSION_ID`), then `defaults.managerWorkspace`, and if neither resolves the command fails — Crow never guesses. There is no `none`, no re-tag verb, and the primary Manager is never tagged. Pre-existing untagged extra Managers keep running and show an **untagged** badge. Removing a workspace clears a `defaults.managerWorkspace` that names it (`manager_default_cleared`); renaming one rewrites it. `get-session` reports a tagged Manager as `workspace_match: "workspace"`.
- `create-manager --prompt` / `--prompt-file` (CROW-1474) give the new Manager its first prompt the way `todo explore` does: the text goes to a brief file and the agent launches with it as argv, after the workspace brief. Nothing is pasted, so there is no readiness wait and no `crow send`. `--prompt-file -` reads stdin. Pass one or the other; blank text, or more than 64 KiB, is refused (put a long brief in a file and pass `--prompt "Read and follow the instructions in <path>"`). The 64 KiB covers only your prompt: the workspace brief, including its `customInstructions`, is prepended and the whole thing is one argv string, which Linux caps at 128 KiB. `seeded` checks the brief file and the pane, not that the agent started, so keep briefs well under the limit. `seeded` is `true` only when the prompt was written and the pane came up; `false` with a prompt adds a `warning`. Without a prompt `seeded` is `false`.
- `create-manager --runtime` (crow#1634) picks how the Manager's agent runs; omitted, `agents set --manager-runtime` decides. `sdk` needs the SDK runtime on and Claude Code, or Codex or OpenCode where this host can start it; an explicit `sdk` the Manager can't use is refused and nothing is created. An SDK Manager has no terminal (`list-terminals` is empty): it opens in the web session view, and its prompt is its first message, so `seeded` means its runner acknowledged that message (the call waits up to 40s for it). Send it more with `crow send --session <id> "..."` (no `--terminal`). `work-on-issue`, `todo work`/`talk`/`explore` and `crow:auto` reach an SDK Manager the same way, as queued turns.
- `create-manager --name` names the Manager at creation, with `rename-session`'s rules (non-blank, ≤256 characters, no control characters). It is not checked against existing names. A named Manager is not `Manager <N>`, so the Manager context's rename step skips it. The name is set before the agent launches, so no `/rename` is pasted into its pane afterwards.

## Notification Commands

Reads and writes `AppConfig.notifications` — the same settings as Settings → Notifications.

```
crow notifications get [--event <name>]                → {"notifications":{globals, events, available_sounds, custom_sounds, config_readable}}
crow notifications set [--global-mute|--no-global-mute] [--sound-enabled|--no-sound-enabled]
                       [--system-notifications-enabled|--no-system-notifications-enabled]
crow notifications set --event <name> [--event-enabled|--no-event-enabled]
                       [--event-sound-enabled|--no-event-sound-enabled]
                       [--event-system-notification-enabled|--no-event-system-notification-enabled]
                       [--event-sound-name <Sound>]     → {"notifications":{...},"saved":true}
crow notifications set [--voice-enabled|--no-voice-enabled] [--voice-name NAME] [--voice-rate 0.5-2]
                       [--voice-volume 0-1] [--chime-before-voice|--no-chime-before-voice]
crow notifications set --event <name> [--event-voice-enabled|--no-event-voice-enabled]
                       [--event-voice-template "{session} needs you"]
crow notifications add-sound <path> [--name NAME]      → {"sound":{name,file,url},"saved":true}
crow notifications remove-sound <name>                 → {"removed":true,"name":"..."}
crow notifications devices                             → {"public_key","this_device":null,"devices":[{id,name,events,service,created_at,last_sent_at,last_error}]}
crow notifications set-device <id> --events needs_you|all → {"device":{...},"saved":true}
crow notifications remove-device <id>                  → {"removed":true,"id":"..."}
crow notifications test-push [--device <id>]           → {"sent":true|false,"devices":[...]}
```

Push devices are phones and browsers that get notifications with Crow closed (web push). A device turns itself on in Settings → Notifications → Push; no verb can. `needs_you` leaves out finished turns, merges, branch updates and new workspaces. `test-push` is sent while muted too; `sent` is false when any device failed, with the reason in its `last_error`.

```
crow webhook list [--session <uuid>]                   → {"enabled","webhooks":[{name,host,format,headers,created_at,last_sent_at,last_error}],"routes":{default,workspaces,repos,sessions},"resolved":{webhook,from}}
crow webhook set <name> [--format auto|json|slack|discord] [--header NAME]… [--stdin] → {"webhook":{...},"saved":true}   (local-only; the operator runs it)
crow webhook route <name|off|inherit> --default | --workspace <name> | --repo <owner/repo> | --session <uuid> → {"saved":true,"to":"..."}
crow webhook test <name>                               → {"sent":true|false,"name","error"}
crow webhook remove <name>                             → {"removed":true,"name":"..."}   (refused while a route uses it)
```

Webhooks: crowd posts a session's last reply to Slack, Discord or a bot when its agent finishes a turn (`session.done`), and what it waits for when it begins to need the operator (`session.needs_you`), while the trial `session.webhooks` is on. The nearest route wins: session, repo, workspace, default. A Manager follows only its own. An address is a secret: never ask the operator for one or run `set` for them, tell them to run `crow webhook set <name>` or use Settings → Notifications → Webhooks. Then `route` and `test` are yours to run when they ask.

Events: `taskComplete`, `agentWaiting`, `reviewRequested`, `changesRequested`, `checksFailing`, `autoWorkspaceCreated`, `autoMergeEnabled`, `autoMergeBlocked`, `autoRebasePushed`, `autoRebaseConflicts`, `autoRebaseStuck`, `claudeOutsideReadsBlocked`, `configReloaded`. Sounds: the 14 built-ins listed under `available_sounds`, plus any custom files in `~/Library/Application Support/crow/sounds/` (`.wav` / `.mp3` / `.aiff`, 2 MB cap). `--event-sound-name` accepts either, case-insensitively. `add-sound` is local-only (it copies a host path); Settings → Notifications uploads via HTTP instead. Removing a custom sound keeps the name in config; playback falls back to a default if the file is gone.

Spoken notifications are a third category beside sound and system notifications, off by default (`--voice-enabled`). The client speaks each event's template through the Web Speech API; placeholders are `{session}`, `{repo}`, `{pr}`, `{event}`, `{title}`, `{body}`. `""` for `--voice-name` / `--event-voice-template` resets to the default. When an event speaks, the voice replaces its chime unless `--chime-before-voice`.

Notifications cascade — one fires only if `globalMute` is off, the global category toggle is on, **and** the per-event toggle is on. Omitted flags leave their stored value alone; every `--event-*` flag requires `--event`.

## Skin Commands

Web UI skins (CROW-1334). Built-ins ship with `crowd`; custom skins are JSON in `~/Library/Application Support/crow/skins/` (format + token list: `docs/web-skins.md`). Writes reach open browsers within ~10s — no restart.

```
crow skin list                                   → {"skins":[{id,name,builtin,modes:["dark","light"]}],"default":"corveil","store":"…"}
crow skin get --id ID                            → {"skin":{...every token, resolved...},"builtin":bool,"warnings":[...]}
crow skin create --from ID --name NAME [--id ID] [--set TOKEN=VALUE ...] [--set-light TOKEN=VALUE ...]
                                                 → {"skin":{...},"path":"…","warnings":[...],"saved":true}
crow skin add <file.json> [--id ID]              → validate + copy into the store (local-only, like `notifications add-sound`)
crow skin export --id ID [--out FILE]            → the skin file, every token resolved (stdout unless --out)
crow skin remove --id ID                         → {"removed":true,"id":"…","default_cleared":bool}
crow skin default set ID                         → {"default":"…","saved":true}
crow skin default clear                          → {"default":"corveil","saved":true}
```

- `TOKEN` may drop its dashes (`--set accent=#7AA2F7` sets `--accent`). `--id` defaults to the name slugged.
- **Blocks:** an unknown token, a non-color where a color is required, `var()` in a `--term-*` token, an id that shadows a built-in (built-ins can't be removed either), or an existing custom id.
- **Warns, doesn't block:** text on a background below 4.5:1, or the terminal scroll thumb below 3:1. Each warning reports the measured ratio; the CLI also echoes them to stderr.
- The default applies to browsers that haven't picked a skin in Settings → General; a per-browser choice wins. Removing the default skin clears the default.

## Page Commands

The decision-page registry (CROW-1712): every decision page this machine published, in `{devRoot}/.claude/pages.json`. `/crow-triage`, `/crow-backlog-brief` and `/crow-release` register on every publish; `/crow-control-room` publishes the list as one page.

```
crow page register --surface SKILL --url URL [--items published/items.json] [--decisions raw/decisions] [--session UUID] [--title "..."]
                                                 → {"page":{...},"created":bool,"registry":"…/.claude/pages.json"}
crow page list [--surface SKILL] [--session UUID] → {"pages":[{url,surface,title,last_run,session,session_name,items,decisions,
                                                     run_id,run_at,item_count,waiting,waiting_ids,decisions_at,problem}],"registry":"…"}
crow page get --url URL                          → {"page":{…as list…},"items":[{id,waiting,decision,item}]}   items null: no readable items.json
crow page remove --url URL                       → {"removed":true,"url":"…"}   registry only; the page itself is untouched
```

- **The URL is the key.** Registering it again updates in place: `last_run` = now, passed flags replace, omitted flags keep. Run it after every publish.
- `--items` must be a `decision-page/1` `items.json` (docs/decision-pages.md); anything else is refused. `--decisions` is where the skill reads decisions back and may not exist yet. Relative paths resolve against the current directory. `--session` defaults to `$CROW_SESSION_ID`.
- `waiting` counts items whose decision doc is missing, or has no `status` the item offers and no note, in the last read-back (`decisions_at`). It is read on every `list`, so a read-back moves it with no new register. No `--items`: null counts. An unreadable `items.json`: null counts and a `problem`.
- `get` shows one page's items in page order: `item` as `items.json` holds it, `decision` the doc from the last read-back (`{status, note, by, at}`, plus `ticket`/`result`/`corveil` once Claude acted) or null, and `waiting` by the same rule as `list`.
- `register` is local-only (it records host paths the daemon reads). MCP reads `list` and `get` as `list_pages` and `get_page` (`sessions:read`).

## Release Commands

One record per release and one recipe per repo (crow#2015, docs/releases.md). They plan and record, and `crowd` follows a planned release by itself, from its tag to what is live. **No verb tags, approves or deploys**: the operator does that. With the trial `release.approvals` on (`crow flag list`), they approve on the release's card and `crowd` pushes the tag: never push one yourself then.

```
crow release plan --release owner/name@v1.2.0 [--commit SHA|tag|branch] [--since SHA|tag|branch] [--move] [--session UUID] [--page URL] [--read "a read-only check it needs"]… [--no-tag "22:00-06:00"|"sat,sun 00:00-24:00"|none]…
                                                 → {"created":bool,"warnings":[…],"release":{id,commit,since,since_chosen,changes,holds,questions,after,blockers,recipe,…}}
crow release changes --repo owner/name [--commit …] [--since …]  → {commit,since,changes:[{id,pr,title,url,author,merged_at,commits}],warnings}   records nothing
crow release hold --release R --reason "..." [--change 123]      → {"release":{…}}
crow release ask --release R --question "..." [--change 123]     → {"release":{…}}
crow release clear --release R --id h1|q1 [--note "..."]         → {"release":{…}}   a question needs --note, its answer
crow release order --release R --after OTHER [--remove]          → {"release":{…}}   R waits until OTHER is live
crow release watch --release R                   → {"release":{…,watch:{state,reason,detail,tag,red_jobs,problem,history,…},run,live,watching},"warnings":[…]}   looks at GitHub now; only reads
crow release add-read --release R --check "..."  → {"release":{…,reads:[{id,check,from_recipe,added_after_plan,…}]}}   lists it, runs nothing
crow release note --release R --kind risk|check|baseline|test|finding|object --name "..." [--result ...] [--note "..."] [--does "..."] [--effect none|writes|spends|reaches_people]… [--remove]  → {"release":{…,notes,tests,findings,card}}   for the release's card; runs nothing
crow release note --release R --kind later --name "..." --result open --test "<test name>" --when deploy+1d [--by session|person] [--note "what to look at"]   a check that waits; Crow keeps the clock and starts a session for it. Never make a job for one
crow release note --release R --kind later --name "..." --result passed|failed|skipped|not_needed --note "evidence, or why"   where each stands: .release.card.later
crow release rollback --release R (--command "..."… | --result done|failed | --remove) [--note "..."]  → {"release":{…,rollback:{commands,note,approval}}}   writes them down, runs nothing
crow release urls [--repo owner/name]            → {"urls":[{repo,url,in_recipe,allowed,allowed_at}],"unreadable":[…]}
crow release list [--repo owner/name]            → {"releases":[{id,state,commit,since,change_count,blockers,recipe_version,live_at,session,page,…}],"unreadable":[{what,name,reason}]}
crow release show --release R                    → {"release":{…}}
crow release recipe set --repo owner/name --file recipe.json|-   → {version,status:"draft",saved,recipe,lane_shared_with,warnings,…}
crow release recipe show --repo owner/name [--recipe-version N]  → the same, without saved
```

- `plan` needs a local clone in a workspace folder. It fetches `origin` and pins its default branch. Planning again lists the changes again and keeps the pin, holds and order; another `--commit` needs `--move`. Branches mean `origin`'s.
- A release is blocked while `blockers` isn't empty: an open hold, an open question, or a release it waits for that isn't live. A hold blocks the whole release, even with `--change`.
- **Read `watch.state` instead of the run's color**: `planned`, `tagged_elsewhere`, `tagged`, `running`, `failed_before_deploy`, `deploy_failed`, `live`, `live_with_failed_check`, `published`, `published_with_failed_check`, `publish_failed`, `nothing_to_deploy`, or `cant_tell` with a `reason`. `cant_tell` is not a failure. With `no_live_check` you have to look what is live yourself.
- `note` results: a `check` is passed or failed, a `baseline` taken or missing, a `test` open, passed, failed or skipped, a `finding` open or filed, an `object` (what a test made in production) left or cleaned. A `risk` has none: `--name` is a change and `--note` says why. The same kind and name replaces it. A plan reads "Ready to tag" only with a passed check at its commit; note each check again after moving the plan to another commit. `card` in `show` is what the operator sees: `headline`, `steps`, `production`, `waits_on_you`.
- `card.approvals` is there only while `release.approvals` is on: `offers` (with `locks`), `choices`, `push`, `report`, `given`, `stopped`. List each test with `--effect` (and `--does`), end the turn, and wait for the card's message. Run only the reads, tests and findings whose `approval` in `show` isn't null. Changed words, or another commit, need a new approval.
- **After a failure the operator chooses on the card.** Never run a workflow again, cancel it or roll back yourself, and don't push the tag again. Asked to roll back: write the exact commands with `rollback --command`, end the turn, and run them only while `rollback.approval` isn't null, in order, once. Then `rollback --result`. A release that is `closed`, `replaced` or `stopped` gets no more tests; one that has `moved_to` is noted on the release it names.
- A `locks` entry "Waits for R" is another release of the repo or its lane that goes first. Don't work around it.
- `url_not_allowed`: only the operator can allow a version URL, in the web UI under Settings → Integrations → Releases. Ask them to.
- **A recipe is JSON with six fields** (`tag_starts`, `deploy`, `live`, `known_red`, `publish`, `lane`) and three kinds of check: `github_job` {workflow, job}, `version_url` {url, field, reports} and `release_files` {files}. A command or an unknown field is refused with a reason. A change is a new version and a draft again.
- A damaged file is moved to `….json.corrupt` and stays in `unreadable`; tell the operator, and don't delete it yourself.

## Workspace Commands

Manage `AppConfig.workspaces` — the Settings → Workspaces tab as CLI verbs. `--workspace` takes a name (case-insensitive) or a workspace UUID.

```
crow workspace list                                      → {"workspaces":[...],"config_readable":bool}
crow workspace get --workspace <name|uuid>               → {"workspace":{...}}
crow workspace repos --workspace <name|uuid>             → {"workspace","workspace_id","path","repos":[{name,path}]}: clones only, no worktrees
crow workspace add --name NAME [field flags]             → {"workspace":{...},"saved":true}
crow workspace edit --workspace <name|uuid> [flags]      → patch; {"saved":false} when nothing changed (no write)
crow workspace remove --workspace <name|uuid> [--force]  → {"removed":true,"gateway_discarded":bool,...}
```

Field flags (shared by `add`/`edit`): `--provider github|gitlab`, `--host`, `--task-provider github|gitlab|jira`, `--jira-site`, `--jira-project-key`, `--jira-jql`, `--jira-status-{backlog,ready,in-progress,in-review,done}`, `--custom-instructions[-file]`, `--review-instructions[-file]`, `--always-include`, `--auto-review-repo`, `--exclude-review-repo`, `--merge-without-review-repo` (a repo whose PRs on Ship may merge without a review), `--self-review-repo` (a repo where Crow reviews your own PRs: a comment review plus a `crow/review` status that gates a merge-without-review merge), `--default-merge ship|ask|hold` (the merge setting this workspace's sessions start with; `ask` when unset), `--ship-repo` (a repo whose ticketless sessions start as Ship), `--cross-model-review true|false` (review a PR with the other model family from its work session's agent: Claude Code ↔ Codex), `--review-blocking-severity red|yellow|green`, `--session-env KEY=VALUE`, `--upload-session-logs true|false`, `--pr-update-strategy rebase|merge`, and `--clear-{always-include,auto-review-repos,exclude-review-repos,merge-without-review-repos,self-review-repos,default-merge,ship-repos,jira-status-map,session-env,review-blocking-severities,pr-update-strategy}`.

- **Clearing:** optional scalars clear with an empty string (`--host ""`); lists/maps need their `--clear-*` flag. `--jira-status-ready ""` clears one entry.
- **Repeatable flags replace the whole list**, they don't append — but `--jira-status-*` patches per key.
- **`--review-instructions`** (CROW-1340) is standing guidance for this workspace's **review** sessions, kept separate from `--custom-instructions` (work sessions only) — neither reaches the other's prompts. It is resolved by repo slug at kickoff and rendered verbatim as a `### Workspace Review Instructions` section at the end of the `crow-review-pr` brief's Step 3 — for Claude through the copied `SKILL.md` its `/crow-review-pr` loads, for every other harness through the inlined brief — and restated on one line in `quick-action reReview` rounds. It adds to the review rubric; it never overrides the `--review-blocking-severity` verdict gate or the requirement to post `gh pr review`. Unset (or a repo no workspace claims) leaves the brief byte-identical. `""` clears.
- **`--review-blocking-severity`** picks which review findings force `--request-changes` (CROW-963). Unset means Crow's default, `red` + `yellow`; `--clear-review-blocking-severities` returns to it by **removing** the key, never writing a null or an empty list. At least one severity must block — a workspace where nothing blocks would approve every review (and, with the auto-merge watcher on, merge it), so an empty set is rejected. Non-blocking findings are still reported in the review body; only the verdict changes. This is **advisory**: the review agent runs `gh pr review` itself, so Crow renders the policy into the skill it hands over but cannot validate the verdict actually posted. `workspace get` echoes the effective list plus `review_blocking_severities_explicit`, which distinguishes "inheriting the default" from "pinned".
- **`--merge-without-review-repo`** (CROW-1763) lets Crow merge without an approval. By default a PR on Ship waits for an approval of its head. A listed repo (same `owner/*` globs as `--auto-review-repo`, matched against the PR's base repo) also merges with an empty review decision once every other gate is green and at least one check ran; changes requested, or any pending review request, still blocks. `workspace get` echoes `merge_without_review_repos`.
- **`--self-review-repo`** (CROW-1766) lets a Crow review of a PR the `gh` viewer wrote post its verdict, which GitHub refuses from a PR's author. For a listed repo (same globs, matched against the base repo) the review skill runs `review self-start` and `review post --self-review`: a comment review plus the `crow/review` commit status on the SHA it read (`success` = Approve, `failure` = Request Changes). The daemon also starts a review of each new head of your work sessions' open PRs there, holds a merge-without-review merge until `crow/review` is `success`, and prompts the work session on `failure` (CROW-1767). Only the operator changes it: `add`/`edit` from a work, review or job session is refused (crow#1916). `workspace get` echoes `self_review_repos`.
- **`--default-merge ship|ask|hold`** (crow#1977) is the merge setting this workspace's new sessions start with; `--clear-default-merge` goes back to Ask me. `workspace get` echoes `default_merge`. (`--hold-merge-for-self-review` is still accepted and does nothing: Ship always waits for the merge gate. `--full-send-repo` still works and means `--ship-repo`.)
- **`--pr-update-strategy`** (CROW-1544) overrides `crow automation set --pr-update-strategy` for sessions whose worktree is in this workspace; `--clear-pr-update-strategy` drops the override. `workspace get` echoes `pr_update_strategy` (`null` = follows the global setting).

```
crow workspace edit --workspace Acme --pr-update-strategy merge     → Acme's PRs are never rebased or force-pushed
crow workspace edit --workspace Acme --clear-pr-update-strategy     → back to the global setting
crow workspace edit --workspace Acme --merge-without-review-repo acme/tools   → acme/tools PRs merge on green without a review
crow workspace edit --workspace rm --self-review-repo dgershman/pndr     → reviews of your own pndr PRs post a comment + crow/review status
crow workspace edit --workspace rm --default-merge ship                  → new rm sessions start as Ship
crow workspace edit --workspace Acme --ship-repo acme/docs                → ticketless acme/docs sessions start as Ship
```

- **Renaming and removing are guarded.** Sessions are tied to a workspace only by their worktree path (`{devRoot}/{workspace}/...`) and jobs only by the name string, so both refuse while references exist; `--force` proceeds and reports `orphaned_sessions`/`orphaned_jobs`. Neither verb touches the filesystem — `remove` leaves the directory and returns `worktree_dir_kept`.
- A field the workspace never reads is rejected (`--host` on GitHub, `--jira-*` on a non-Jira workspace) rather than silently stored. `cli` is always derived from `--provider`.
- The per-workspace **AI gateway** is not settable here — it's local-only, so use `crow gateway` (below). Edits preserve it; `remove` discards it.

## Gateways & Secrets

Local-only (CROW-815) — these carry credentials, so the remote `/rpc` web path refuses them and only the local Unix socket works. Take exactly one target: `--manager` or `--workspace <name|uuid>`.

```
crow gateway get [--manager | --workspace <name|uuid>] [--reveal]        → {"gateway_set":true,"base_url":"...","headers":{...}}
crow gateway set --manager --base-url URL --header "Name: Value" ...     → {"saved":true,"gateway_set":true}
crow gateway clear --manager                                            → {"saved":true,"gateway_set":false}
crow web-password status                                                → {"password_set":true,"iterations":210000}
crow web-password set [--stdin]                                         → {"saved":true,"password_set":true}
crow web-password clear                                                 → {"saved":true,"password_set":false}
```

`gateway set --codex-upstream auto|chatgpt_codex|openai_api|off` opts **Codex** launches into the same Corveil gateway (CROW-1407, ADR 0030; default off — omitted keeps the stored value); the key is exported into the pane at paste time, never argv. `gateway get` blanks header values unless `--reveal`. A `--header` with a blank value (`--header "X-Api-Key:"`) keeps the stored secret — that's how to change a base URL without restating credentials. A header value must not be wrapped in literal quotes (`--header 'X-Api-Key: "Bearer sk-…"'`) — they'd be sent as part of the credential and the gateway would reject the request; quote the whole `Name: Value` pair in your shell, not inside it. `web-password set` prompts twice with echo off; pipe with `--stdin` for scripts. There is no `--password` flag on purpose (shell history / `ps`).

**Showing routing without leaking the key (CROW-1484).** `crow gateway get` (no `--reveal`) is the redaction-safe way to show which gateway a Manager or workspace uses. Don't print `ANTHROPIC_CUSTOM_HEADERS` or `CROW_CORVEIL_GATEWAY_KEY`, don't run `env` / `printenv` / `set` to look for them, and don't dump `settings.local.json`'s `env` block or `config.json`'s `workspaces[].gateway` / `managerGateway`: a printed key is in the transcript (uploaded by log sync) and in every later request body sent through the gateway. To check the variable is present, test it: `[ -n "$ANTHROPIC_CUSTOM_HEADERS" ] && echo set`. `crow workspace get` never includes the gateway. How Crow keeps the key out of tool subprocesses: Claude sessions behind a gateway get `CLAUDE_ENV_FILE` pointing at `crow-claude-tool-env.sh` in Crow's app-support dir, which unsets `ANTHROPIC_CUSTOM_HEADERS` before every Bash tool command (Claude itself keeps it), and the launch line no longer carries the headers. Log sync redacts the workspace's own key and anything shaped `sk-citadel-…` before upload.

## Session-Log Sync

The multi-harness session-log collector (CROW-1056). Uploads each opted-in workspace's coding-session transcripts to Corveil as session artifacts. **Default OFF**; best-effort — never blocks or fails a session. Since CROW-1070 the opt-in, destination and credential are all **per-workspace**: a workspace uploads iff its `--upload-session-logs` flag / Settings → Workspaces checkbox is on **and** it has an AI gateway, whose `baseURL` + `x-citadel-api-key` the upload reuses (no second key/host, no AWS creds on the laptop).

`crow logsync` tunes only **global collector behavior** — no credential, so **not** local-only; it also backs the web Settings → General → Session logs section.

```
crow logsync get                                                        → {"logsync":{retention_days,quiet_period_minutes,max_upload_bytes,configured}}
crow logsync set [--retention-days N] [--quiet-period-minutes N] [--max-upload-bytes N]   → {"logsync":{...},"saved":true}
```

- **Opt a workspace in elsewhere**: `crow workspace edit --workspace NAME --upload-session-logs true` (or the checkbox) + a gateway via `crow gateway set`. There is no `crow logsync` flag that opts a workspace in — CROW-1070 dropped the global master switch, base URL, API key and `enabledWorkspaces` list.
- **Security invariant**: the upload destination + credential come only from the workspace's **local-only** gateway (`{gateway.baseURL}/api/crow-sessions/{id}/artifacts` + `x-citadel-api-key`), never `--corveil-host` or any browser-writable field. A workspace with no gateway uploads nothing.
- `set` is a PATCH (only the flags you pass change; at least one required). Live within ~1 collector tick (~5 min); no restart.
- **Compressed cap** (CROW-1394): transcripts are gzipped before upload, and `--max-upload-bytes` (default 8,388,608 — Corveil's limit) applies to the **compressed** body. A transcript is truncated (oldest lines kept, `truncated=true`) only when it is still over the cap after compression.
- **Upload on delete** (CROW-1394): deleting a session (CLI, web UI, or the cleanup reaper) first uploads whatever it hasn't shipped — skipping the quiet period, before the worktree or Manager identity dir is removed. It is bounded at 10 s and never blocks the delete; a failure or timeout is recorded `failedTransient` and left for `crow backfill upload`. Every harness that wrote logs in a session's worktree uploads its own artifact, whatever the session's `agentKind` label says. The primary Manager is never uploaded.
- **Migration**: a legacy `crow logsync set --add-workspace` opt-in is carried over to `--upload-session-logs` on first boot (only when the old master switch was on). Claude Code, Codex, Grok Build, Cursor, OpenCode, and Muse Code transcripts are collected today (CROW-1089 / CROW-1098 / CROW-1095 / CROW-1096 / CROW-1106); other harnesses are wired as their log paths are confirmed.

## This Machine

This install's machine id (crow#1821): minted once into `machine.json` in Application Support, re-minted if the file was copied from other hardware. While the `machines.identity` trial flag is on, crowd sends a heartbeat every 30 s to each Corveil destination of the workspaces that upload session logs, and uploads carry `machine_id`.

```
crow machine show                               → {machine_id, label, label_source: host_name|custom, always_on, always_on_source: battery|custom, flag:{key, on}, interval_seconds, destinations:[{base_url, workspaces, last_ok_at, last_attempt_at, last_error, consecutive_failures, next_attempt_at, paused: null|feature_disabled|conflict}]}
crow machine label "<name>" | --clear           → same JSON; local-only; --clear goes back to the short host name
crow machine set --always-on true|false|auto    → same JSON; local-only; whether this machine stays up (auto: no battery = stays up)
crow machine fleet-preview [--destination <base URL>] [--workspace NAME]
                                                → the exact {sessions, pages, reviews} body the next live-state push sends there; sends nothing; local-only
crow machine doctor [--workspace NAME]          → {ok, failures, warnings, checks:[{check: config|build|heartbeat|dispatch|key|agent|sdk_runtime|workspace|clone|tailscale, status: ok|warn|fail, subject, text, fix}]}; problems and fixes also on stderr; exit 1 when one failed; changes nothing; local-only
```

- `doctor` says why this machine can't take work, before you send it some: run it on the machine that should do the work. `warn` is some work refused, or other machines that can't open this Crow; `fail` is no work at all, or none for that workspace or gateway. Run a `fix` only when the operator wants that setting changed.

- `destinations` is `[]` while the flag is off. A `paused` destination waits until the flag or its own workspaces' config changes, or crowd restarts; `feature_disabled` is also checked hourly.
- Live state (crow#1825): while `machines.fleet` (and `machines.identity`) is on, each destination gets its own workspaces' sessions within 15 s of a change and every 5 minutes. `machine show` adds `fleet:{flag, debounce_seconds, keep_alive_seconds, destinations:[{base_url, workspaces, last_ok_at, last_error, paused, sessions_sent, content_dropped, …}]}`. `fleet-preview` works with the flag off; with several destinations it needs `--destination` or `--workspace`.

## Dispatch

Send a session to another of your machines through Corveil (crow#1824), behind the `machines.dispatch` trial flag (and `machines.identity`). The receiving machine opts in and checks each run against its own allowlist; a run that didn't come from your own `crow dispatch` waits in its Inbox. `enable`/`disable` and `crow dispatch` are local-only.

```
crow machine dispatch enable --workspaces a,b --kinds work,explore,review,manager [--agents …] [--max-concurrent 2] [--per-hour 6] [--require-approval]
                                                → {machine_id, label, flag, enabled, settings, active, idle_reason, destinations, pending_approvals, in_flight, recent, warning?}
crow machine dispatch show                      → same JSON
crow machine dispatch disable                   → same JSON; keeps the lists for the next enable
crow machine dispatch approve <run-id>          → {ok, run_id, status: starting}: claims the waiting run and starts it
crow machine dispatch decline <run-id>          → {ok, run_id, status: declined}: fails it with "declined by the operator"
crow machines list                              → {machines:[{id, machine_uid, label, online, last_seen_at, workspaces, agent_kinds, dispatch, this_machine, base_url}], errors}
crow machines list --sessions                   → each machine adds sessions:[{id, name, kind, status, activity, stuck_reasons, repo, workspace, ticket_url, pr_url, last_seen_at, stale, …}] (null = couldn't be read); the reply adds {sessions_flag, sessions_errors}
crow dispatch --host <id|label|auto> --workspace <ws> (--url <issue|pr> | --prompt "…" [--repo o/r]) [--mode work|explore|review|manager] [--agent K] [--autonomy ship|ask|hold] [--no-wait]
                                                → {run_id, status, target, …, final:{status, output:{session_id, machine_uid, session_name, autonomy_error?, start_warning?}, error}, warning?}
crow dispatch-status <run-id>                   → {run_id, status, output, error, worker_id, expires_at, base_url}
```

- A pinned run that fails a check is failed with the check's name (`workspace`, `mode`, `requester`, `url`, `agent`, `autonomy`, `prompt`, `hourly-budget`, `ticketless`, `repo`, `request`); a `--host auto` run is left for another machine. A session that hasn't appeared 15 minutes after the claim fails the run. `--prompt` with `--repo` is ticketless work, started with `spawn-child` (the receiving machine needs the SDK runtime on for work sessions).
- `--sessions` shows what Corveil has, and is read only with `machines.fleet` and `machines.identity` on here. An empty list means none was reported: a machine with the flags off there looks the same as an idle one. It doesn't go with `--workspace`.
- `--max-concurrent` and `--per-hour` count each Corveil gateway (each org) on its own. `crow dispatch --workspace` must name a workspace configured here; the run goes only through its own gateway. `start_warning` means the session exists but its agent didn't start or the Manager didn't get its prompt.

## Other Crows on Your Tailnet

Your other Crows, found through Tailscale without an address or Corveil, behind the `machines.tailnet` trial flag (on at both machines, each behind `tailscale serve` on port 443).

```
crow machines peers [--refresh]                 → {version, flag, tailscale:{state, error, checked_at}, this_machine:{machine_id, label, build, protocol, node, web_url, hint}, peers:[{machine_id, label, build, protocol, web_url, node, node_id, os, owner, online, reachable, path: direct|relayed|null, last_seen_at, last_ok_at, last_error}], others:[{node, os, online, reason, error}]}
```

- `--refresh` asks every machine now; without it the answers are up to a minute old. `others` says why a machine of yours isn't a peer: `offline`, `not_asked`, `no_answer`, `not_crow` (or its trial is off), `duplicate_machine_id`, `this_machine_id`. `hint` says what keeps others from finding this one. With the flag off both lists are empty.

Each machine's Crow build (this one, those on the tailnet, those registered in Corveil) and how far behind `main` it is:

```
crow machines builds [--refresh]                → {version, machines:[{machine_id, label, this_machine, online, last_seen_at, sources:[this|tailscale|corveil], version, sha, commit_date, state: up_to_date|behind|unknown, behind_by, stale, compare_url, reason}], unknown:[{node, online, reason}], errors, checked_at}
```

- `stale`: behind, and more than a week old. `unknown`: tailnet machines whose build can't be read; `not_crow` is also what a too old Crow looks like.

## Updating Crow

On this machine only, and only when the operator asks: crowd restarts. Sessions keep running.

```
crow update status                              → {running, can_update, cannot_update_reason, can_roll_back, cannot_roll_back_reason, previous, last:{id, kind: update|rollback, automatic, phase, from, to, reason, notes, started_at, updated_at}, log, log_line}
crow update start [--commit SHA | --build DIR] [--wait]   → the same plus id; builds newest main (minutes), tries it, keeps it or goes back by itself
crow update rollback [--wait]                   → the same plus id; back to the build before the last update, keeping what happened since. With crowd down it waits for the next start
```

- `phase`: `building` → `stopping` → `snapshotting` → (`preparing`) → `trial` → `watching` → `done`, or `failed` (nothing changed), `rolled_back` (the trial failed). `--wait` exits 1 on those two.
- `--build` takes a folder with a finished build. A Crow app from a release can't be updated this way.

## Picking the Machine

Pick which machine a new Manager runs on, or let Crow pick the least-loaded one (crow#1832), behind the `machines.picker` trial flag. Heartbeats then carry each machine's cores, one-minute CPU and memory. Score = weight × cores × (1 − CPU) × free memory; Automatic skips a machine that is offline, lacks the workspace or agent (or, this machine, whose own dispatch policy would refuse the run: `refused_here`), is over 95% CPU, has ≤5% memory free, is Manual only, whose sample is over 90 s old, or whose dispatch opt-in Corveil doesn't report (`dispatch_unconfirmed`: today every other machine's). A machine that stays up beats one that doesn't; a tie goes to this machine.

```
crow create-manager --workspace NAME --host this|<id|label>|auto [--prompt "…" | --prompt-file PATH]
                                                → here: the usual reply + host:{machine_uid, label, this_machine, automatic}; another machine: {run_id, status, dispatched: true, base_url, workspace_name, host, warning?}
crow machines list [--workspace NAME] [--agent K] [--mode work|explore|review|manager]
                                                → each machine adds {cores, cpu, free_memory, sampled_at, weight, weight_value, always_on, score, skip, skip_text, pickable, dispatch_confirmed}; --workspace adds auto (Automatic's pick) or auto_error; --mode work|explore|review scores as dispatch does (auto_routing: corveil = left to Corveil)
crow machines weight <id|label|this> prefer|normal|less|manual
                                                → {machine_uid, label, weight, weight_value, weights}: 100/50/25/0, this crowd's own
crow machines picks [--days 7]                  → {total, landed, automatic, manual, no_fit, corveil_routed, failed, others_unasked, machines:[{label, picks, share, …}], log}
crow dispatch --host auto …                     → with the trial on, pinned to the scorer's pick (reply adds host); an unconfirmed machine ranking first (or unsampled, so it might) → not pinned: routing: corveil, best_unconfirmed, warning
crow spawn-child --host this|<id|label>|auto --workspace NAME --repo R --task "…"
                                                → here: the usual reply + host; another machine: {run_id, status, dispatched: true, base_url, workspace_name, repo (owner/repo), host, warning}
```

- Another machine gets the Manager through dispatch: it must take dispatch for the workspace, and it needs `--prompt` of up to 16 KB (without one, another machine can't take it). Its line breaks (CRLF, a lone CR, U+2028, U+2029) are sent as newlines; any other control character is refused before sending. `--name` and `--runtime` aren't sent. Picked by hand with its opt-in unknown, the reply's `warning` names the run for `crow dispatch-status`. Another machine or `auto` is local-only; `--host` is refused over MCP and with the trial off.
- Another machine named by hand that can't take it is refused with the reason; Manual only, a missing sample, and this machine's own load don't block a pick by hand. No fit: the error lists each machine's skip reason and nothing starts. Every pick is logged to `{devRoot}/.claude/machine-picks.jsonl`.
- `spawn-child --host` (crow#1941; the web UI's New has the same Host select) is for a session with no parent: refused with `--parent` or `--pr`, and `$CROW_SESSION_ID` isn't made its parent. Another machine gets a ticketless `work` dispatch run pinned to it (the repo as `owner/repo` from its clone's origin here, or as given; the task as its prompt; `--name`/`--base-branch` not sent). It needs the SDK runtime for work there, the repo tracked by the workspace, and a clone of it in the workspace's folder, which it doesn't advertise: the `warning` says so and names `crow dispatch-status <run_id>`. So `auto` keeps it here (`ticketless_unconfirmed` on the others) and never asks the gateway. `machines-list` RPC params `route: local` and `ticketless: true` score it that way.

## Session Backfill

The historical session backfill (CROW-1075) — reconcile the coding-session transcripts already on disk (predating the live path, or reaped from Crow's store) and upload the ones you choose as real, fully-linked Corveil session artifacts. Claude Code, Codex, Grok Build, Cursor, OpenCode, and Muse Code for v1 (CROW-1089 / CROW-1098 / CROW-1095 / CROW-1096 / CROW-1106).

```
crow backfill scan [--output PATH]                                       → {"summary":{total,uploaded,linkable,repo_only,orphan},"rows_file":"<path>","row_count":N}
crow backfill upload --workspace NAME (--session UID … | --all-high-confidence | --all) [--allow-orphans] [--allow-manager-transcripts]   → {"results":[{uid,result,linked,owner_repo,ticket_number,reason}],"summary":{...}}
```

- `scan` writes the rows to a 0600 file — `{"sessions":[{uid,harness,workspace,repo_name,owner_repo,ticket_number,confidence,upload_status,...}],"summary":{...}}` — at `--output`, else `$TMPDIR/crow-backfill-scan-<timestamp>.json`; stdout is the summary only (CROW-1462). Filter with `jq '.sessions[] | …' <rows_file>`.
- `scan` is disk- and git-only (no provider calls) — fast over hundreds of sessions. Reconstructs each session's workspace/repo/ticket from the transcript's own `cwd`/`gitBranch` (authoritative, not the lossy slug) plus live git remotes; `confidence` is `high` (repo + ticket) · `medium` (repo only) · `low` (orphan).
- `upload` reuses the **live path** and is **idempotent** (local ledger + server write-once 409). `--workspace` names the workspace whose local-only gateway supplies the destination + credential (same security invariant as the live collector). Choose exactly one selection mode; `--all-high-confidence`/`--all` scope to that workspace's sessions. Orphans and Manager transcripts (workspace `.crow`) are refused — returned as `skipped` with a reason — unless `--allow-orphans` / `--allow-manager-transcripts` is passed (CROW-1382).
- A reconstructed ticket becomes a **REFERENCE only when the provider (`gh`/`glab`) confirms it exists** — otherwise the session uploads repo-only, and a true orphan uploads attributed but unlinked. Never automatic or unbounded — the user always chooses.

## MCP

Crow's MCP surface (CROW-1004) — nine read tools over ten read RPCs, plus `add_todo` under `todos:write` (CROW-1491), so an MCP client can read the board and capture Scratch items without a Crow-launched session. `get_session_activity` (a session's recent transcript events, open tool call and pending question) needs `transcripts:read`, which no other scope implies (CROW-1559). `send_prompt` and `answer_question` under `sessions:prompt` (CROW-1562) type into a running session's agent, behind crowd's guards: a `[via MCP: …]` marker, a `[MCP write]` line in crowd.log, rate limits, the session's opt-out (`set-mcp-writes-blocked`) and an agent-in-pane check. `approve_request` and `interrupt_session` (crow#1623, same scope and guards) answer an SDK session's approval (never "always allow") and stop its turn (never `--force`); on an SDK session all four need an attached runner. `set_session_status` under `sessions:status` (CROW-1564) sets a work session to `active`, `paused` or `inReview` (`move_ticket` calls `mark-in-review`), refuses `completed`, `archived`, Managers and opted-out sessions, and is audited but not rate limited. `retry_auto_merge` (CROW-1793, same scope and guards) is `crow retry-auto-merge` for a session `list_stuck_sessions` reports as `auto_merge_stuck`. `set_merge_setting` under `sessions:merge` is `crow set-autonomy` with `ship`, `ask` or `hold`, so it also answers a `merge_ask`; it is audited and rate limited, and no older grant has the scope. `create_manager`, `start_work` and `start_review` under `sessions:spawn` (CROW-1563) start a new agent, behind the same guards, 3 starts an hour per grant, and only issue and PR URLs in repos a workspace tracks. `explore_todo` and `ticket_todo` (#1496) are `todo explore` / `todo ticket` under the same scope and budget, with the item's text marked in the brief; on an item's live Manager they also check its opt-out and agent pane. No other writes (`todo work` / `todo talk` stay unexported). See `docs/mcp.md` and ADR 0019.

```
crow mcp serve [--scope sessions:read] [--scope board:read] [--scope todos:read] [--scope todos:write] [--scope transcripts:read] [--scope sessions:prompt] [--scope sessions:status] [--scope sessions:spawn] [--scope sessions:merge]
                                                              → speaks MCP on stdin/stdout; for a LOCAL client, no token
crow mcp connect                                              → {"http":{host,port},"public_url","seen_origin","web_password_set","active_tokens",
                                                                 "base","base_source":"setting|seen|placeholder","docs_url",
                                                                 "cases":[{id:"local_stdio|local_http|remote_token|claude_connector",title,summary,
                                                                 ready,missing:["token","public_url","web_password"],url?,header?,claude_add?,snippet?,prompt?,steps?,docs}]}
crow mcp public-url set https://crow.example.ts.net           → {"saved":true,"public_url":"https://crow.example.ts.net"}
crow mcp public-url clear                                     → {"saved":true,"public_url":null}
crow mcp token list                                           → {"tokens":[{id,name,prefix,scopes,created_at,expires_at,expired}],"count":N,
                                                                 "grants":[{id,kind:"oauth",client_name,client_id,redirect_uris,scopes,created_at,last_refreshed_at,refresh_expires_at,expired,active_access_tokens}],"grant_count":N}
crow mcp token mint --name N --scope S [--expires-in 90d | --no-expiry]
                                                              → {"saved":true,"token":"crow_mcp_…","warning":"…","record":{…}}
crow mcp token revoke --id <uuid> | --name N                  → {"revoked":true,"kind":"token|oauth","id":"…","name":"…","remaining":N,"remaining_grants":N}
```

- **Two transports, two trust models.** `crow mcp serve` bridges stdio to the Unix socket with **no token** — a caller who can run it can already run every other `crow` verb. Off-box clients POST to `/mcp` with `Authorization: Bearer <token>`.
- **Where to connect:** `mcp connect` answers it per case. A client on this machine that can launch a command uses `crow mcp serve` (no URL). `local_http` carries the port `crowd` actually bound. Remote URLs use `<base>`: the `public-url` setting, else the last origin seen through a trusted proxy, else `<your-public-url>`. Each case's `prompt` is ready to paste into the agent being connected. `mcp connect` is local-only on `/rpc`; `public-url set` takes an `https` origin with no path.
- `mcp serve` is the one verb whose **stdout is not a single JSON object**: it streams framed JSON-RPC. Diagnostics go to stderr.
- The three `token` verbs are **local-only** (like `gateway`/`web-password`) — a remote peer must not mint the credential that gates remote access. Settings → Web access has the same controls, local browser only.
- Scopes are `sessions:read`, `board:read`, `todos:read`, `transcripts:read`, and the writes `todos:write` (`add_todo`), `sessions:prompt` (`send_prompt`, `answer_question`, `approve_request`, `interrupt_session`), `sessions:status` (`set_session_status`, `retry_auto_merge`), `sessions:merge` (`set_merge_setting`) and `sessions:spawn` (`create_manager`, `start_work`, `start_review`, `explore_todo`, `ticket_todo`, `spawn_child`). `tools/list` is filtered **by the token**, so a `board:read` client never learns the session tools exist.
- `mcp serve` serves every scope **but `sessions:prompt`, `sessions:spawn` and `sessions:merge`** by default; name them with `--scope` (naming any scope replaces the default set).
- Expiry defaults to **90 days**; `--no-expiry` must be typed, and is refused with `sessions:prompt`, `sessions:spawn` and `sessions:merge`. `--expires-in` needs a unit (`90d`, `12h`, `2w`) — a bare `90` is rejected as ambiguous.
- The token is printed **once** and stored as a SHA-256 hash; there is no `--reveal`. A lost token is replaced, not recovered.
- **OAuth grants** (CROW-1465) are the third credential: Claude's connectors (web, Desktop, mobile) register at `/oauth/register` and the operator approves them on `/oauth/authorize`, which **always requires the web password** and refuses when none is set. No verb creates a grant. `token list` shows grants under `grants`; `token revoke --id <grant id>` (or `--name <client name>`) removes the grant and its access tokens.

## Automation Commands

Settings → Automation as a CLI verb. Every `set` flag is a patch; passing none is an error.

```
crow automation get                                                     → {"automation":{toggles, auto_respond, context_compaction, auto_kickoff, defaults, config_readable}}
crow automation set [--remote-control-enabled true|false]
                    [--manager-auto-permission-mode true|false]         → needs `crow restart-manager`; returns "manager_restart_required"
                    [--review-auto-permission-mode true|false]
                    [--coder-view-auto-permission-mode true|false]
                    [--jobs-auto-permission-mode true|false]
                    [--attribution-trailers true|false]
                    [--attribution-model true|false]                    → model in `crow attribution` footers (default true)
                    [--auto-create-watcher-enabled true|false]
                    [--auto-merge-watcher-enabled true|false]
                    [--review-in-progress-label true|false]            → crow/reviewing status while a review runs
                    [--respond-to-changes-requested true|false]
                    [--respond-to-failed-checks true|false]
                    [--auto-re-request-review true|false]
                    [--auto-rebase-and-resolve-conflicts true|false]
                    [--pr-update-strategy rebase|merge]                → how behind/conflicting PRs are updated (default rebase)
                    [--modernize-after-days N]                          → 0–365, default 7; 0 = off. Old PRs go to /crow-catch-up instead of being updated
                    [--auto-compact true|false]                         → /compact idle, large Claude Code sessions before their cache expires
                    [--auto-compact-min-context-tokens N]               → 10000–10000000, default 200000
                    [--auto-compact-idle-minutes N]                     → 1–1440, default 50
                    [--auto-kickoff-enabled true|false]                 → /crow-backlog-brief labels crow:auto on tickets that pass its litmus (default false)
                    [--auto-kickoff-daily-limit N]                      → 1–25 in any 24 hours, across every brief, default 3
                                                                        → {"automation":{...},"restart_required":false,"manager_restart_required":bool}
```

Booleans take an explicit `true`/`false` — a bare flag can't express "leave alone", and seven of these default to **on** (`manager`/`review`/`jobs` auto permission mode, `attribution-trailers`, `attribution-model`, `respond-to-changes-requested`, `auto-re-request-review`). `--jobs-auto-permission-mode` lives here even though the web UI puts it under the Jobs tab, so all five permission modes read and write as one group.

`--auto-re-request-review` (CROW-921) is the one auto-respond toggle that types nothing into a terminal: when a changes-requested PR's fix has landed and no review request is pending, the daemon runs `gh pr edit --add-reviewer` itself. It does the same for the approvers of a PR on Ship the merge gate holds only on `approval-stale`, once per head. That's deliberate — the PRs it rescues are exactly the ones no prompt can reach.

`--pr-update-strategy` (CROW-1544) decides how auto-rebase updates a behind or conflicting PR and what the conflict prompt tells the agent. `rebase` (default): rebase onto base and push with `--force-with-lease`; on conflicts the agent is asked to rebase while the PR has no reviews, and to merge once it has one; a branch the base was merged into is merged again, not rebased. `merge`: never rewrite history. A PR GitHub reports as BEHIND with no conflicts is updated with `gh pr update-branch`; anything else gets `git merge origin/<base>` and a plain push; conflicts are aborted and handed to the agent with "merge, resolve, push normally, do not rebase or force-push". A workspace's `--pr-update-strategy` wins. `automation get` reports it as `auto_respond.pr_update_strategy`.

```
crow automation set --pr-update-strategy merge
```

`--modernize-after-days` (crow#1811) applies while auto-rebase is on. A Crow PR that has gone more than N days without its base's newer commits isn't rebased or merged: Crow types one prompt per PR head asking the session's agent to run `/crow-catch-up <pr-url> --strategy rebase|merge`, which reports MODERNIZE (update per the strategy), REWORK or CLOSE (push nothing, close nothing). A new head resumes auto-rebase. `0` turns it off. `automation get` reports it as `auto_respond.modernize_after_days`.

```
crow automation set --modernize-after-days 14
```

Everything applies within ~1 board poll (no `crowd` restart) — permission modes and `--remote-control-enabled` to newly launched sessions, `--attribution-trailers` to newly created worktrees. `--manager-auto-permission-mode` is the exception: it's baked into the Manager terminal's stored command, so a change returns `manager_restart_required: true` and needs `crow restart-manager`.

`--auto-compact` (CROW-1493, off by default) types `/compact` into a Claude Code session whose `context.tokens` (see `get-session`) is at least the threshold, once it has been idle `--auto-compact-idle-minutes` since its last model call and while its prompt cache is still warm. It never sends into a session whose `agent_state` isn't `idle` or whose composer holds unsent text. Compaction keeps a summary, not the conversation, so the agent loses detail; see `docs/context-compaction.md`.

`--auto-kickoff-enabled` (#1608, off by default) lets a `/crow-backlog-brief` round label `crow:auto` on up to `--auto-kickoff-daily-limit` tickets in any 24 hours that pass the brief's written litmus. It starts nothing unless `--auto-create-watcher-enabled` is on too, since that watcher starts the sessions. Crow never applies the label itself; `automation get` reports both as `auto_kickoff.enabled` and `auto_kickoff.daily_limit`.

### Attribution footers

```
crow attribution --kind review|created [--session <uuid>] [--no-model]
                                                                        → one plain-text line, e.g.
                                                                          [🐦‍⬛ Reviewed by Crow via Claude Code · claude-opus-5-5](https://github.com/corveil/crow)
```

Prints the Crow footer for a review (`review`) or an issue / PR description (`created`), naming the session's harness and its current `context.model` (CROW-1533). `--session` defaults to `$CROW_SESSION_ID`. Paste the output verbatim as the body's last line; never inline it as `$(crow attribution …)`. The model is left out (exit 0 regardless) when `--attribution-model false` is set, `--no-model` is passed, the session is unknown, the harness reports no model (only Claude Code and Codex do), or the id isn't `^[A-Za-z0-9._-]{1,64}$`.

The Automation tab's three board-filter lists are `AppConfig.defaults` fields, so **`crow defaults set` writes them** (above) — one writer, one set of list semantics. `crow automation get` echoes them read-only under `defaults`, including the derived `effective_exclude_review_repos` (the global list unioned with every workspace's own, which is what the review board actually filters on), so the tab still reads as a whole from one call.

## CI Queue Commands (experimental)

The CI queue controller (crow#1787): `crowd` keeps at most one queued session PR per CI Gate repo carrying `ci:full`, and labels the next ready PR when the holder merges, with no agent turn. Off by default. Queued = open PR of an `active`/`inReview` work session, on the session's branch, set to Ship (it carries `crow:merge`, unless Ship was chosen while it had `ci:full`), in a repo that follows the CI Gate convention. Its review must pass the merge gate's review rule (`crow merge-gate`, `review`): approved, or, in a repo on both `--merge-without-review-repo` and `--self-review-repo`, a passing `crow/review` on the head with no change request or review request outstanding.

```
crow ci-queue status [--repo owner/name]        → {"enabled", "auto_merge_watcher_enabled", "repos":[{repo, stopped, holder, next, queue[], let_run[], manual_merge[], foreign_labeled, advancing, decisions[], events[]}], "ignored":[...], "decisions":[...]}
crow ci-queue set --enabled true|false          → {"ci_queue":{"enabled":bool}}; off = no more queue writes, PRs left as they are
crow ci-queue hold     --repo owner/name --pr N → never labeled; stripped if it carries ci:full ("Skip")
crow ci-queue release  --repo owner/name --pr N → off hold / let-run, back in the queue
crow ci-queue order    --repo owner/name --pr N → move it to the front
crow ci-queue let-run  --repo owner/name --pr N → ci:full back on, outside the queue: never stripped or labeled
crow ci-queue ack      --repo owner/name --pr N → keep waiting 45 more minutes on the holder's failed suite
crow ci-queue relabel  --repo owner/name --pr N → re-add ci:full and make it the holder ("Re-add")
crow ci-queue leave    --repo owner/name --pr N → sets the PR to Hold ("Hold"): never merged, updated or queued
crow ci-queue stop     --repo owner/name        → no more queue writes in that repo; PRs left as they are
crow ci-queue start    --repo owner/name        → resume a stopped repo
```

Each action verb is one `ci-queue-control` call and prints `{"ok":true, "summary":...}`. Every `decisions[]` entry lists its buttons under `actions`, each with the `cli` that answers it. The queue leaves the repos where the merge train acts alone. Controls persist in `{devRoot}/.claude/ci-queues/{owner}-{name}.json`. See `docs/ci-queue-controller.md`.

## Merge Train Commands

The merge train (crow#1978, crow#1983): one per repo, for the Ship PRs. In a repo in `acting_repos` it alone updates branches for being behind, adds `ci:full` and merges, so don't do any of these there yourself. Elsewhere it only plans, while the trial flag `merge.trainShadow` is on, and changes nothing on GitHub: never tell the operator that a planned step was taken. Turn it on for a repo only when the operator asks.

Who adds `ci:full`: the train where it acts, else the CI queue while it is on and takes the PR, else the auto-merge watcher, each for Ship PRs whose review passes. No review adds it. For a PR no session here owns, a person does, or you when the operator asks: `gh pr edit <url> --add-label ci:full`.

```
crow merge-train set --repo owner/name --acting true|false  → {"merge_train":{repo, acting, acting_repos[]}, "restart_required":false}  whether it acts there; effective at once
crow merge-train status [--repo owner/name]     → {"enabled", "shadow", "acting_repos":[], "repos":[{repo, acting, turn, cars:[{place, number, title, url, state: queued|ready|updating|testing|merging|needs_you, stop: conflict|red_checks|stale_approval|null, next_step, reasons[], session}], merged[], unreadable[], log[]}]}
crow merge-train compare [--repo owner/name] [--days 1-14]  → {"since", "repos":[{repo, merged, compared, target_suites_per_pr, planned:{suites_per_pr, forced_suites, merges, merges_refused}, happened:{suites_per_pr, merged_out_of_turn}, prs:[{number, outcome, planned_suites, suites, planned[], happened[]}]}]}
```

## Trial Flag Commands

Trial flags (crow#1810): a new behavior runs for a week behind a flag defined in Crow's code, with an owner (GitHub handle) and a metric, then gets a keep-or-kill verdict. Past expiry with no verdict a flag **stays on** and reads `needs_verdict`. Gate code only through `ExperimentFlags.isOn(.someFlag, session:, in: config)`.

```
crow flag list                                  → {"now", "waiting", "needs_verdict", "config_readable", "flags":[{key, summary, owner, metric, scope: global|perSession, issue, issue_url, state: off|on|needs_verdict|kept|killed, enabled, started_at, expires_at, days_left, expiring_soon, waiting, verdict, verdict_at, verdict_by, note, overrides:[{session_id, session_name, on}], earlier_verdicts:[{started_at, expires_at, verdict, verdict_at, verdict_by, note}]}]}
crow flag on <key> [--days 1-30]                → start or restart a trial (7 days by default; an earlier verdict moves to earlier_verdicts)
crow flag on|off <key> --session <uuid>         → per-session override of a perSession flag
crow flag clear <key> --session <uuid>          → drop that session's override: it follows the global state again
crow flag off <key>                             → off, and the trial ends (a verdict already given moves to earlier_verdicts)
crow flag verdict <key> keep|kill [--note "…"] [--by "name"]  → kill turns it off; keep leaves it on
```

Each write prints `{"flag": {…}}`, the flag as `list` shows it. An unknown key is refused with the known keys. Dates are ISO 8601 UTC and null while off. `earlier_verdicts` (oldest first, up to 20) are verdicts on trials a restart or `off` replaced; they never change whether the flag is on, and they are still recorded in Corveil. `waiting` is true past expiry with no verdict, or within 2 days of expiry; the control room lists those as waiting on a person and follows the decision-page reference (`.claude/skills/crow-decision-pages/REFERENCE.md`, the `crow-flags` surface) to copy each verdict into Corveil. See `docs/trial-flags.md`.

## Web UI Diagnostics

The web UI logs counts, ids and timings to `~/.local/share/crow/web-diag.jsonl` (crow#1801): a `snapshot` about every 60 s per open page, and `webgl_context_lost`, `visibility`, `pagehide` / `pageshow`, `online` / `offline`, `ws` and `conn_cover` events. Use it when the operator reports a web UI glitch on a device with no inspector (an iPad): ask when it happened, then read around that time.

```
crow web-diag tail [--client ID] [--since 10m|ISO] [--type T] [--limit N]
                                                → {"file", "count", "matched", "truncated", "clients":[{client_id, ua, events, first_received_at, last_received_at}], "events":[{type, client_id, ua, ts, t, received_at, ...}]}
```

`--since` filters on `received_at` (crowd's clock); `t` is ms since that page loaded; `--client` takes an id prefix. A `snapshot` holds `dom`, `chat_log`, `agent_log`, `sidebar_rows`, `animations`, `canvases`, `brand_marks`, per-interval `sidebar_renders` (renders that changed the sidebar's DOM) / `sidebar_rows_rebuilt` (rows made as new nodes; one updated in place isn't counted) / `chat_pages` / `chat_resets` / `chat_events` / `agent_renders`, `stalls` / `stall_max_ms` (rAF gaps over 250 ms), `memory` (Chromium only) and `view`. A `webgl_context_lost` carries `source` (`brand` + `host`, or `xterm`) and a `snapshot`; compare it with the snapshots before it.

