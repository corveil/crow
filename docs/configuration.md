# Configuration

This page covers where Crow stores data, how workspaces are configured, the on-disk directory layout it expects, and runtime behavior you can tune via environment variables.

## File Locations

All persistent state lives under `~/Library/Application Support/crow/` (see `Packages/CrowPersistence/Sources/CrowPersistence/AppSupportDirectory.swift`). On first run, if a legacy `rm-ai-ide` directory exists in the same parent, its contents are copied over automatically.

| Path                                                                  | Purpose                                                       |
| --------------------------------------------------------------------- | ------------------------------------------------------------- |
| `~/Library/Application Support/crow/devroot`                          | Pointer file containing the development root path            |
| `~/Library/Application Support/crow/machine.json`                     | This install's machine id, hardware hash and label, mode 0600 ([machine identity](#machine-identity)) |
| `~/Library/Application Support/crow/aws-sign-in.json`                 | The AWS profiles you added, each with its account number, and the sessions waiting for a sign-in, mode 0600. No credentials ([AWS sign-ins](automation.md#aws-sign-ins)) |
| `~/Library/Application Support/crow/bin/corveil/<version>/corveil` | Managed `corveil` CLI downloads (CROW-1210; only when auto-update is on) |
| `~/Library/Application Support/crow/releases/`                         | One file per release record, per repo's release recipe and per repo's allowed version URLs, mode 0600 ([releases](releases.md#the-files)) |
| `~/.local/share/crow/crow.sock`                                       | Unix socket for CLI ↔ server IPC (owned by `crowd` by default) |
| `{devRoot}/.claude/config.json`                                       | Workspace configuration (see below)                          |
| `{devRoot}/.claude/CLAUDE.md`                                         | Manager context, loaded by every session; ≤12KB, no per-verb CLI reference |
| `{devRoot}/.claude/settings.local.json`                               | Crow-managed pre-approved permissions, merged on every launch  |
| `{devRoot}/.claude/settings.json`                                     | The user's own file — Crow never reads or writes it            |
| `{devRoot}/.claude/prompts/`                                          | Prompt files used by the `/crow-workspace` skill              |
| `{devRoot}/.claude/skills/crow-workspace/SKILL.md`                    | Workspace setup skill invoked via `/crow-workspace`           |
| `{devRoot}/.claude/skills/crow-workspace/setup.sh`                    | Deterministic setup script called by the skill                |
| `{devRoot}/.claude/skills/crow-review-pr/SKILL.md`                    | PR review skill invoked via `/crow-review-pr`                 |
| `{devRoot}/.claude/skills/crow-cascade-epic/SKILL.md`                 | Epic cascade skill: an epic's cascade session follows it (`crow start-work --cascade`) |
| `{devRoot}/.claude/skills/crow-cascade-epic/cascade.sh`               | Wave planner + merge-gate watcher called by the cascade skill |
| `{devRoot}/crow-cascades/`                                            | What an epic's cascade writes: its plan file, and the prompts and comments it hands on (reserved name) |
| `{devRoot}/.claude/skills/crow-triage/SKILL.md`                       | Triage decision-page skill invoked via `/crow-triage`         |
| `{devRoot}/.claude/skills/crow-triage/page.html`                      | Page template that `triage.sh build` fills from `items.json`  |
| `{devRoot}/.claude/skills/crow-triage/triage.sh`                      | Page builder + decisions readback called by the triage skill  |
| `{devRoot}/.claude/triage/`                                           | Per-triage `items.json`, built page, its `published/items.json` ([decision-page contract](decision-pages.md)), URL, and read-back files |
| `{devRoot}/.claude/ci-queues/`                                        | Optional per-repo queue files (`add` / `order` / `hold`), each running watcher's `.watch-*.pid` lock, and a `.convention-*` marker per repo that a read found following the CI Gate convention |
| `{devRoot}/.claude/skills/crow-backlog-brief/SKILL.md`                | Backlog brief loop skill invoked via `/crow-backlog-brief`    |
| `{devRoot}/.claude/skills/crow-backlog-brief/page.html`               | Page template that `brief.sh build` fills from `brief.json`   |
| `{devRoot}/.claude/skills/crow-backlog-brief/brief.sh`                | Scope, compose, card check, publish guards, readback          |
| `{devRoot}/.claude/backlog-brief/`                                    | Per-brief config, URL, built page, its `published/items.json` ([decision-page contract](decision-pages.md)), and each round's files |
| `{devRoot}/.claude/skills/crow-release/SKILL.md`                      | Release skill invoked via `/crow-release`, from the plan to the last test ([docs](releases.md#the-release-skill)) |
| `{devRoot}/.claude/skills/crow-release/page.html`                     | The release page's template, which `release.sh build` fills |
| `{devRoot}/.claude/skills/crow-release/release.sh`                    | Crow's record as facts, what is new, write-up check, page build, read-back onto the record, report, `adopt` for the older skills' folders, shared-job `state` |
| `{devRoot}/.claude/release/`                                          | One folder per release, `{name}-{version}`: Crow's record as last read, write-ups, cases, results, built page, its `published/items.json` ([decision-page contract](decision-pages.md)), URL, page db dump, findings |
| `{devRoot}/.claude/release-review/`, `release-test/`                  | Folders the skills `/crow-release` replaced left behind. Crow never deletes them; `/crow-release` can take one over |
| `{devRoot}/.claude/pages.json`                                        | Decision-page registry: every page this machine published, written by `crow page register` ([docs](decision-pages.md#the-page-registry)) |
| `{devRoot}/.claude/machine-picks.jsonl`                               | One line per machine pick while `machines.picker` is on: the machine chosen and every candidate's score or skip reason; kept to its newest 2,000 lines past 4 MB ([docs](dispatch.md#picking-the-machine)) |
| `{devRoot}/.claude/skills/crow-control-room/SKILL.md`                 | Control room skill invoked via `/crow-control-room`           |
| `{devRoot}/.claude/skills/crow-control-room/page.html`                | Page template that `control-room.sh build` fills from `crow page list` |
| `{devRoot}/.claude/skills/crow-control-room/control-room.sh`          | Reads the registry and builds the control room page          |
| `{devRoot}/.claude/control-room/`                                     | The control room's built page, last `crow page list` snapshot, and URL |
| `{devRoot}/.claude/skills/crow-diagnose/SKILL.md`                     | Diagnose skill invoked via `/crow-diagnose`                   |
| `{devRoot}/.claude/skills/crow-diagnose/diagnose.sh`                  | Source, repos, scratch clones, duplicates, standard check, file |
| `{devRoot}/.claude/diagnose/`                                         | Per-observation source, plan, bodies, and `filed.json`        |
| `{devRoot}/.claude/skills/crow-release/tests.sh`                      | A release's tests: sources, case check, the card's lines and what may run, results merge and tally, carry-over (`gaps`), ops checks, sign-ins |
| `{devRoot}/.claude/skills/crow-release/references/`                   | Read when their step comes: studying, testing, the daily check, taking over an old folder, gotchas |
| `{devRoot}/.claude/skills/crow-release/*-brief.md`                    | Briefs for the case writers, the Chrome Manager and the ticket drafters |
| `{devRoot}/.claude/skills/crow-release/profiles/`                     | Bundled product profiles (`corveil-corveil.md` and its scripts, including `local_stack.sh`, a local build of the tag for test-org cases) |
| `{devRoot}/.claude/skills/crow-decision-pages/REFERENCE.md`           | Not a skill: the publish, hand-over, read-back, write-back and record-in-Corveil steps every decision-page skill follows ([decision-page contract](decision-pages.md)) |
| `{devRoot}/.claude/skills/crow-decision-pages/record.sh`              | Plans each Corveil Decision, its links and the card's `corveil` write-back |
| `{devRoot}/.claude/skills/crow-catch-up/SKILL.md`                     | Catch-up skill invoked via `/crow-catch-up`: is an idle session, or an old PR, still worth it? Auto-rebase hands it old PRs ([docs](automation.md#old-prs-go-to-crow-catch-up-crow1811)) |
| `{devRoot}/.claude/commands/crow-{batch-workspace,create-ticket,modernize,record-decisions}.md` | One line each: where the skill of that name went |
| `{devRoot}/.claude/skills/my-follow-ups/SKILL.md`                     | Corveil follow-ups skill invoked via `/my-follow-ups` ([docs](my-follow-ups.md)) |
| `{devRoot}/.claude/skills/my-follow-ups/page.html`                    | Page template that `intake.sh build` fills for `/my-follow-ups page` |
| `{devRoot}/.claude/skills/my-follow-ups/intake.sh`                    | FollowUp collect, page build, decisions readback, job state   |
| `{devRoot}/.claude/my-follow-ups/`                                    | The follow-up page's config, recommendations, URL, built page, its `published/items.json` ([decision-page contract](decision-pages.md)), and each run's reads |
| `{devRoot}/.claude/skills/crow-cli/SKILL.md`                          | `crow-cli` skill: tells agents how to look up a verb          |
| `{devRoot}/.claude/skills/crow-cli/reference.md`                      | The per-verb `crow` reference, read on demand (CROW-1443)     |
| `{devRoot}/.claude/session-plugin/`                                   | The Crow skills work, review and job sessions get (`crow:crow-cli`, `crow:crow-catch-up`, `crow:crow-show-image`), named on each launch. Rewritten at every launch, and anything else in it is deleted ([ADR 0044](adr/0044-session-skills-plugin.md)). Codex reads a copy in `$CODEX_HOME/plugins/cache/crow-sessions/` |
| `{devRoot}/crow-reviews/`                                             | Temporary clones for PR reviews and `/crow-diagnose` (reserved name) |

## Workspace Configuration

`{devRoot}/.claude/config.json` describes the workspaces Crow manages and the defaults used when scaffolding new worktrees:

```json
{
  "workspaces": [
    {
      "id": "uuid",
      "name": "Corveil",
      "provider": "github",
      "cli": "gh",
      "host": null,
      "customInstructions": "Always run npm test before committing",
      "reviewInstructions": "Flag any schema change that ships without a migration",
      "reviewBlockingSeverities": ["red"],
      "sessionEnv": {
        "AWS_PROFILE": "dev"
      },
      "gateway": {
        "baseURL": "https://corveil.io",
        "customHeaders": {
          "x-citadel-api-key": "op://Spotlight Prod/Citadel/api_key"
        }
      }
    },
    {
      "id": "uuid",
      "name": "MyGitLab",
      "provider": "gitlab",
      "cli": "glab",
      "host": "gitlab.example.com"
    }
  ],
  "defaults": {
    "provider": "github",
    "cli": "gh",
    "branchPrefix": "feature/",
    "excludeDirs": ["node_modules", ".git", "vendor", "dist", "build", "target"],
    "excludeReviewRepos": ["zarf-dev/zarf", "bmlt-enabled/yap"],
    "excludeTicketRepos": []
  }
}
```

- **`provider`** — `github` or `gitlab`. Determines which CLI and which issue-tracker code path runs.
- **`cli`** — `gh` or `glab`. The binary that Crow shells out to.
- **`host`** — set for self-hosted GitLab; exported as `GITLAB_HOST` when invoking `glab`.
- **`branchPrefix`** — used by the `/crow-workspace` skill when creating new branches.
- **`excludeDirs`** — ignored when scanning repos for git worktrees.
- **`excludeReviewRepos`** — repos to hide from the review board (e.g., `["zarf-dev/zarf"]`). Supports `*` wildcards (e.g., `"zarf-dev/*"`). Matching reviews are filtered out from the board, sidebar badge count, and notifications. Editable in Settings → Automation → Reviews.
- **`excludeTicketRepos`** — repos to hide from the ticket board (e.g., `["zarf-dev/zarf"]`). Supports `*` wildcards (e.g., `"zarf-dev/*"`). Matching issues are filtered out from the board, pipeline counts, and auto-create candidates. Editable in Settings → Automation → Tickets.
- **`customInstructions`** — optional free-text instructions appended to the session prompt as a `## Custom Instructions` section. Use this for workspace-specific conventions, e.g., "Always run `npm test` before committing" or "Use the auth middleware in `src/middleware/auth.ts` as a pattern."
- **`reviewInstructions`** — optional free-text guidance for this workspace's **review** sessions (CROW-1340), e.g. "Flag any schema change without a migration" or "Force-unwraps are fine in tests". Separate from `customInstructions` on purpose: `customInstructions` reaches work sessions only and `reviewInstructions` reaches review sessions only. At review kickoff Crow resolves the PR's repo to a workspace by slug (the same lookup `reviewBlockingSeverities` uses) and renders the text **verbatim** as a `### Workspace Review Instructions` section at the end of the `crow-review-pr` brief's Step 3 — through the copied `SKILL.md` that Claude's `/crow-review-pr` loads, and through the inlined brief Cursor/Codex/OpenCode/Grok/Antigravity/Muse receive. An in-place **Re-review** round restates it on one line. The section says the instructions add to the rubric: they do not change the verdict rule, the grading discipline, or the requirement to post `gh pr review`. Absent or blank (and any repo no workspace claims) leaves the brief byte-identical. Editable in Settings → Workspaces → Instructions and with `crow workspace edit --review-instructions`.
- **`reviewBlockingSeverities`** — which `crow-review-pr` finding severities force `gh pr review --request-changes` for this workspace. Any subset of `["red", "yellow", "green"]`; **absent means Crow's default, `["red", "yellow"]`**, not "nothing blocks". At least one severity is required — a workspace where nothing gates the verdict would approve every review, and with the auto-merge watcher on, merge it — so `crow workspace edit` and the Settings form both reject an empty set; `--clear-review-blocking-severities` removes the key to restore the default. Non-blocking findings are still written into the review body; only the verdict changes. Crow renders the policy into the review skill on every launch path (the copied `SKILL.md` for Claude, the inlined prompt for Cursor/Codex/OpenCode/Grok/Antigravity), but this is **advisory**: the agent invokes `gh pr review` itself, so Crow cannot validate that the posted verdict matches. Editable in Settings → Workspaces → Review verdict.
- **`defaultMergeSetting`** — `"ship"`, `"ask"` or `"hold"`: [the merge setting](automation.md#the-merge-setting) this workspace's sessions start with (crow#1977). Absent means Ask me. Editable in Settings → Workspaces → New sessions start as, and with `crow workspace edit --default-merge` / `--clear-default-merge`.
- **`fullSendRepos`** — repos whose ticketless sessions in this workspace start as Ship (e.g. `["acme/docs"]`, `*` wildcards allowed). `crow workspace edit --ship-repo` / `--clear-ship-repos`.
- **`holdMergeForSelfReview`** — no longer does anything (crow#1896, replaced by crow#1977): a PR on Ship always waits for the merge gate, whatever GitHub reports. An existing value is kept and ignored.
- **`prUpdateStrategy`** — optional `"rebase"` or `"merge"` (CROW-1544). Overrides `autoRespond.prUpdateStrategy` for sessions whose worktree is in this workspace: how auto-rebase updates their behind or conflicting PRs, and what the conflict prompt tells the agent. Absent follows the global setting. Editable in Settings → Workspaces → PR updates and with `crow workspace edit --pr-update-strategy` / `--clear-pr-update-strategy`.
- **`sessionEnv`** — optional `KEY: VALUE` map exported into every agent launched in this workspace. Read by the `/crow-workspace` skill's setup script as one `KEY=VALUE` per line, split at the first `=` — so neither a key nor a value may contain a newline, a key may not contain `=` (a value may), and a key may not contain whitespace or control characters. `crow workspace` rejects all of these on write; existing config is never re-validated on read. Unlike `gateway`, these values are **not** treated as credentials: they are stored in plain `config.json` and are not stripped from the web Settings payload, so put tokens in a gateway header instead. A `CLAUDE_CONFIG_DIR` here is a separate Claude account: Agent SDK work sessions in the workspace run with it (Managers, tagged or not, keep the default account), and `crow agents auth-status` and Settings → Integrations → Claude Code list it (by workspace name) so it can be signed in on its own (#1616).
- **`gateway`** — optional AI gateway for this workspace's `claude` launches. See [AI Gateway](#ai-gateway) below.
- **`ignoreReviewLabels`** — PR labels that hide a review from the board. Exact match, case-insensitive, no wildcards. Editable in Settings → Automation → Reviews.
- **`binaries`** — absolute-path overrides keyed by tool name, e.g. `{"corveil": "/opt/corveil/bin/corveil"}`. Serves both agent binary discovery (keyed by agent kind: `claude-code`, `codex`, `cursor`, …) and external tool installers. Read at startup only, and each key becomes a symlink at `{devRoot}/.claude/bin/<name>` — so a change needs a `crowd` restart. Settings → General exposes only the `corveil` slot, and only from a local browser. When `corveilAutoUpdate` is on, Crow owns `binaries["corveil"]` and rewrites it to a managed install under `~/Library/Application Support/crow/bin/corveil/`. Turn auto-update off to keep an operator path.
- **`corveilAutoUpdate`** — boolean, default `true`. When true, Crow downloads the host-platform `corveil` CLI from the public [`corveil/corveil-releases`](https://github.com/corveil/corveil-releases) repo (checksum-verified), stores it under Application Support, and hot-swaps `{devRoot}/.claude/bin/corveil`. A missing key decodes as on. A leftover `false` plus a non-managed `binaries["corveil"]` (the #1228 default-off) is one-shot onto the downloader; after that, an explicit `false` is a real opt-out and leaves an operator path, including `out/`, alone. Failures keep the last-good binary (previous path or last managed tag) and never break startup. Checked at daemon start and on the `versionUpdate` interval. Editable in Settings → General and `crow defaults set --corveil-auto-update`.
- **`corveilVersion`** — `"latest"` (default) or a pin like `"v0.4.32"`. Which `-releases` tag to keep linked when auto-update is on. The public mirror can trail source by a day.

The `defaults` block is also editable from the CLI with `crow defaults get|set` — see the [CLI reference](cli-reference.md#crow-defaults-get--set). The three list fields are edited incrementally there (`--add-…` / `--remove-…` / `--clear-…`) rather than by replacement, and `--binary` is local-only.

Everything above except `gateway` is editable from the CLI with [`crow workspace`](cli-reference.md#workspace-commands) as well as Settings → Workspaces; the gateway is local-only and lives behind [`crow gateway`](cli-reference.md#gateway-commands).

For the full set of automation toggles backed by this config, see [automation.md](automation.md).

## Agent Selection

Crow can drive five coding agents. Which one a session launches is resolved from `config.json`
(all keys optional; existing configs decode unchanged):

```json
{
  "defaultAgentKind": "claude-code",
  "agentsByKind": {
    "work": "opencode",
    "review": "claude-code"
  },
  "defaults": {
    "binaries": {
      "opencode": "/Users/me/.opencode/bin/opencode",
      "cursor": "/opt/homebrew/bin/agent"
    }
  }
}
```

- **`defaultAgentKind`** — the agent used for newly created sessions when no override applies. One of `claude-code`, `codex`, `cursor`, `opencode`, `antigravity`, `grok`, `muse`. Defaults to `claude-code`.
- **`agentsByKind`** — per-session-kind overrides, keyed by session kind (`work`, `review`, `job`, `manager`). When a key is present, sessions of that kind use the mapped agent; when absent they fall back to `defaultAgentKind`. Resolution: `agentsByKind[<kind>] ?? defaultAgentKind ?? claude-code`. A session persists the resolved kind and can be overridden per-session at creation time (Create-Session picker or the `crow new-session --agent` / RPC `agent_kind` param). Mid-session switches use `crow handoff-agent` / the web “Switch agent…” control (CROW-627 / [ADR 0009](adr/0009-agent-handoff-preserves-session-not-chat.md)) — session identity and worktree stay; chat history does not transfer.
- **`sdkRuntime`** — the experimental [SDK runtime](agent-runtime.md) flag (#1614), in two layers: a global opt-in, then the runtime new sessions of each kind get while it is on. Off by default; while off, every session runs its agent in a terminal, whatever `byKind` says. `byKind` takes `work` (new coding sessions), `review` (new PR reviews; see [Reviews on the SDK](agent-runtime.md#reviews)), `job` (scheduled job runs whose job has no `agentRuntime` of its own; see [Scheduled jobs on the SDK](agent-runtime.md#scheduled-jobs)) and `manager` (new Managers; see [Managers](agent-runtime.md#managers)). Read with `crow agents list` (the `sdk_runtime` block) and written with `crow agents set --sdk-runtime true|false`, `--work-runtime terminal|sdk`, `--review-runtime terminal|sdk`, `--job-runtime terminal|sdk` and `--manager-runtime terminal|sdk`, or in Settings → Experimental. It is separate from `chatView`, which only changes how a terminal session's transcript is shown. Live within about 2 s of a write; no restart. `openCodeJobsWithoutAsking` and `openCodeManagersWithoutAsking` (both `false` by default; `crow agents set --opencode-jobs-without-asking` / `--opencode-managers-without-asking true|false`) let OpenCode's jobs, or its Managers, on the SDK runtime run every command and edit without asking you. OpenCode has no sandbox, and the auto permission mode settings don't turn these on ([OpenCode without asking](agent-runtime.md#opencode-without-asking)).

  | Key       | Default | Range                                  | Description |
  | --------- | ------- | -------------------------------------- | ----------- |
  | `enabled` | `false` | boolean                                | The global opt-in. Off: every session kind resolves to `terminal` |
  | `byKind`  | `{}`    | session kind → `terminal` \| `sdk`     | The runtime new sessions of that kind get while `enabled` is on; an absent kind is `terminal`. `work`, `review`, `job` and `manager` can be set in this release, each running on the SDK only with Claude Code as its agent |
  | `continueAfterRestart` | `true` | boolean                  | After an SDK session's runner exits mid-turn and Crow resumes the conversation, ask the agent to continue the cut turn (at most 3 times in 5 minutes, and never with an approval or question open on it). Off: the session waits for your next message. Written with `crow agents set --sdk-continue-after-restart true\|false` (#1625) |
  | `promptSuggestions` | `true` | boolean                     | After each reply in an SDK session, Claude Code suggests your next message, shown grayed out in the message box ([Suggested next message](agent-runtime.md#the-composer)). Each suggestion is a small extra model call. Read when a session's runner starts, so it applies to runners started after a change; off also hides a suggestion already shown at once. Written with `crow agents set --sdk-prompt-suggestions true\|false` or Settings → Experimental's **Suggest your next message** (#1734) |

  The block is read tolerantly: a missing block, a wrong-typed value, an unknown session kind or an unknown runtime decodes to the defaults or is dropped, so a hand edit never stops `config.json` from loading. Each session records its own runtime as `agentRuntime` (`terminal` for every session created before this setting existed), reported as `agent_runtime` by `crow list-sessions`, `crow get-session` and MCP `list_sessions`.
- **`defaults.binaries.<kind>`** — absolute-path override for an agent's CLI binary, keyed by agent kind (`claude-code`, `codex`, `cursor`, `opencode`, `antigravity`, `grok`, `muse`). Consulted before Crow walks `PATH`, so it pins discovery for non-standard installs (nvm/Volta/asdf) or when a token collides with another binary (e.g. Cursor's CLI resolves as `cursor-agent`, with a legacy `agent` alias that collides with grok-build; `grok` collides with `superagent-ai/grok-cli`; `muse` collides with Muse Sequencer). The same map also accepts **`crow`** — pins the Crow CLI used by `/crow-workspace`'s `setup.sh` when it runs outside a Crow terminal (e.g. from Cursor or Codex, which inherit a minimal `PATH`). Crow also symlinks every configured entry into `{devRoot}/.claude/bin/<name>` (CROW-487); `setup.sh` consults that farm before walking `PATH`.
- **`defaults.mirrorClaudeMCPToCodex`** — boolean, default `true`. When true, Crow mirrors the root-level `mcpServers` from `~/.claude.json` into Codex's `~/.codex/config.toml` (`[mcp_servers.*]`) on daemon boot, so Codex sessions get the same MCP tools (e.g. `jira`) a Claude session inherits ([#830](https://github.com/corveil/crow/issues/830)). This copies each server's `env` values — often **API tokens** — into a second on-disk file (written `0600`). Set to `false` to opt out if you deliberately keep credentials in one place. The mirror is append-only (it never overwrites a server you've hand-tuned in `config.toml`) and HTTP servers whose auth lives in `headers` are skipped rather than mirrored auth-less.

| Kind | Display name | CLI binary | Remote control | Notes |
| --- | --- | --- | --- | --- |
| `claude-code` | Claude Code | `claude` | yes (`--rc --name`) | Always registered; the default. Supports OTEL telemetry and the AI gateway. |
| `codex` | OpenAI Codex | `codex` | yes (via `crow send`) | Registered when the binary resolves. Global `config.toml` in `~/.codex` (`jira` MCP mirrored there from `~/.claude.json`); per-worktree `.codex/hooks.json`. Native `codex remote-control` stays unwired — the badge rides the `crow send` paste path (CROW-1001). |
| `cursor` | Cursor | `cursor-agent` | yes (via `crow send`) | Registered when the binary resolves and passes the identity probe (the legacy `agent` alias collides with grok-build). Per-worktree `.cursor/hooks.json` (#829); any global `~/.cursor` config a prior Crow installed is migrated off. `agent persist` stays unwired — it is Cursor's own tmux wrapper and no-ops inside Crow's panes (CROW-1175). |
| `opencode` | OpenCode | `opencode` | yes (via `crow send`) | Registered when the binary resolves. Per-worktree state-bridge plugin `.opencode/plugins/crow-hooks.js` with the session UUID baked in (the global `~/.config/opencode/plugins/` plugin is a self-suppressing fallback); `jira` MCP mirrored from `~/.claude.json` into `opencode.json` (CROW-831). Unattended `job`/`review` dispatch runs `opencode run "$(cat …)"; opencode --continue` so the initial prompt is consumed headlessly and the TUI stays open for follow-up input; auto-approve flags are probed from `opencode run --help` / `opencode --help` only for auto-permission jobs. It can run on the [SDK runtime](agent-runtime.md#opencode) with OpenCode 2.6.7 or newer, where it goes through the workspace's gateway (crow#2037, crow#2039). |
| `antigravity` | Antigravity | `agy` | yes (via `crow send`) | Registered when the binary resolves. Tier-2 / experimental ([#860](https://github.com/corveil/crow/issues/860)) — closed-source, Google sign-in as Crow runs it, hooks-only state detection. |
| `grok` | Grok Build | `grok` | yes (via `crow send`) | Registered when the binary resolves and passes the identity probe (`grok` collides with `superagent-ai/grok-cli`). Its coding sessions can run on the [SDK runtime](agent-runtime.md#grok-build) with Grok Build 1.0.122 or newer on 1.x, or 2.0.31 or newer, where they go through the workspace's gateway (crow#2042). |
| `muse` | Muse Code | `muse` | yes (via `crow send`) | Registered when the binary resolves and passes the identity probe (`muse` collides with Muse Sequencer). Tier-2 / experimental ([#1033](https://github.com/corveil/crow/issues/1033)) — closed-source, Meta sign-in or `META_API_KEY` as Crow runs it. Bounded auto-perm is `--disable-approval` (never `--yolo`). |

Codex, Cursor, OpenCode, Antigravity, Grok, and Muse are registered only when their CLI binary is found (via `defaults.binaries.<kind>`, then `PATH`, then known install locations) and — for collision-prone tokens (`grok`, `muse`, Cursor's legacy `agent`) — passes the identity probe. Off-PATH / failed-probe agents still **surface disabled** in the pickers (#879). Claude Code is always available.

Configure the default and per-kind overrides in **Settings → General**, or from the CLI with `crow agents list` / `crow agents set` (see [cli-reference.md](cli-reference.md#agent-commands)). Note that both surfaces only offer the agents this daemon registered **at startup**, so a newly installed agent needs a `crowd` restart before it can be selected.

## AI Gateway

A workspace can route its Claude Code sessions (its [OpenCode](agent-runtime.md#opencode) and [Grok Build](agent-runtime.md#grok-build) sessions on the SDK runtime too and, opt-in, its [Codex sessions](#codex-sessions-opt-in)) through a proxy/gateway (e.g. an internal LLM gateway) instead of the vanilla Anthropic API, with its own API key. This replaces setting `ANTHROPIC_BASE_URL` / `ANTHROPIC_CUSTOM_HEADERS` globally in your shell — which would force *every* `claude` on the machine through one gateway — with a per-workspace setting Crow manages.

> **Using a Corveil gateway?** The hand-entered `x-citadel-api-key` gateway below is the **manual** path — it still works and is the right tool for any non-Corveil proxy. But for Corveil, the recommended path is the first-class **[Corveil connection](#corveil-connection-first-class)**: connect once (OAuth), pick an org, and Crow provisions and injects the gateway key for you. If you already have manual `x-citadel-api-key` gateways, [migrate them](#migrating-manual-gateways-to-the-connection) with `crow corveil detect-gateways` / `link-gateway`. See [ADR 0020](adr/0020-first-class-corveil-integration.md).

```jsonc
"gateway": {
  "baseURL": "https://corveil.io",
  "customHeaders": {
    // op:// reference — resolved at launch via the 1Password CLI; kept out of config.json
    "x-citadel-api-key": "op://Spotlight Prod/Citadel/api_key"
    // or a plaintext value (stored in config.json — see the security note)
    // "x-citadel-api-key": "Bearer sk-citadel-…"
  }
}
```

- **`baseURL`** — exported as `ANTHROPIC_BASE_URL` for the session's `claude` launches.
- **`customHeaders`** — a `Name: Value` map exported as `ANTHROPIC_CUSTOM_HEADERS` (newline-separated). Both fields must be set together; a `baseURL` with no headers (or vice versa) is rejected when the config is loaded.
- **`machineKey`** — optional: the [machine key](dispatch.md#the-key-it-uses) crowd sends on Corveil's dispatch calls in place of the key in `customHeaders`, as the key or an `op://` reference. It is never exported to an agent, and no read returns it. Set it with `crow gateway machine-key set` ([ADR 0057](adr/0057-machine-key-for-dispatch.md)). The Manager gateway doesn't use one.
- **`machineKeyOrg`** — the id of the Corveil org this gateway's own key belongs to, confirmed with `crow gateway machine-key confirm-org`. Only needed beside a `machineKey` on a gateway that Connect didn't make: without it, dispatch takes and sends nothing there. Changing the gateway's key or base URL removes it.

> **Also reused for session-log upload (CROW-1070):** when a workspace opts in to Corveil transcript upload (the Settings → Workspaces "Upload session transcripts to Corveil" checkbox / `crow workspace edit --upload-session-logs true`), the collector reuses **this same gateway** — POSTing to `{baseURL}/api/crow-sessions/{id}/artifacts` with the gateway's `x-citadel-api-key`. No second key or host is needed, and because the gateway config is local-only (see [Gateways & Secrets](cli-reference.md#gateways--secrets)) the upload destination can never be a browser-writable field. See [session-log-collector.md](session-log-collector.md).

When a session resolves to a workspace with a `gateway`, Crow injects these vars two ways so they apply on the initial launch *and* survive manual `claude` re-runs:

1. **Launch line** — the `claude` invocation is prefixed with `export ANTHROPIC_BASE_URL=…`, overriding any global `~/.zshrc` export for that launch. The headers never go on the line, because it is typed into a terminal and would land in shell history and scrollback (CROW-1484). The line `unset`s any inherited `ANTHROPIC_CUSTOM_HEADERS` instead, so the gateway's `baseURL` is never paired with stale global headers.
2. **`settings.local.json`** — the resolved values are written to the worktree's `.claude/settings.local.json` `env` block (gitignored, mode `0600`), which Claude Code reads on every run. This is the only place `ANTHROPIC_CUSTOM_HEADERS` comes from.

#### Keeping the key out of tool subprocesses

Claude Code needs `ANTHROPIC_CUSTOM_HEADERS` in its own environment, and the commands it runs inherit that environment, so a routine `env | grep ANTHROPIC` in a tool call used to print the gateway key into the transcript (CROW-1484). The same `env` block therefore also sets `CLAUDE_ENV_FILE` to `crow-claude-tool-env.sh` beside `store.json` in Crow's app-support dir (`~/Library/Application Support/crow/` on macOS, `~/.local/share/crow/` on Linux), a static script (no secret in it) that Claude Code runs before every Bash tool command. It `unset`s `ANTHROPIC_CUSTOM_HEADERS`, so tool commands, and anything they start, don't see the key, while Claude's own requests still carry it. Clearing a gateway removes the entry; a `CLAUDE_ENV_FILE` you set yourself in `settings.local.json` is left alone, but for a gateway session Crow's value replaces one exported from your shell.

This guards against accidental printing, not a determined agent: the agent runs as you, so it can still read `settings.local.json`. Hooks and MCP servers that Claude Code starts directly don't run the script and still inherit the variable. Claude Code's own `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1` strips it everywhere, but as of Claude Code 2.1.329 it also forces the permission mode to `default`, which would break `--permission-mode auto` sessions, so Crow doesn't set it. Log sync also redacts the workspace's key, and anything shaped `sk-citadel-…`, from transcripts before upload ([session-log-collector.md](session-log-collector.md)).

To check routing without printing the key, use `crow gateway get --workspace <name>` (header values blanked) or test for presence: `[ -n "$ANTHROPIC_CUSTOM_HEADERS" ] && echo set`.

When no workspace claims the session — or the one that does has **no** `gateway` — Crow instead prefixes the launch with `unset ANTHROPIC_BASE_URL ANTHROPIC_CUSTOM_HEADERS` so a global shell export, or a sibling workspace's gateway, can't bleed into it. Edit a workspace's gateway in **Settings → Workspaces**.

#### Crow version header

Whenever a gateway applies, Crow also sends `X-Crow-Version: <version>+<short sha>` (for example `0.2.0+8e32cc67`, or `0.2.0+dev` for an unstamped build) with every request, so a team behind one gateway can see which Crow build each person runs (CROW-1458). For Claude Code it is one more line of `ANTHROPIC_CUSTOM_HEADERS`, after the gateway's own headers, carried by `settings.local.json` as described above. For [Codex](#codex-sessions-opt-in) it is an `env_http_headers.X-Crow-Version=CROW_GATEWAY_CROW_VERSION` override, with the value exported next to the key at paste time. The value comes from the daemon's build info (`crow version get` → `crow_version_header`) and holds only `[A-Za-z0-9._+-]`: no path, hostname or user data. A gateway that configures its own `X-Crow-Version` header (any case) keeps it, and Crow adds none. No gateway, no header. Settings are rewritten at every launch, so a relaunched agent reports a new build.

To check a worktree, without printing the credential:

```bash
jq -r '.env.ANTHROPIC_CUSTOM_HEADERS' <worktree>/.claude/settings.local.json | grep -i '^x-crow-version:'
```

#### Crow session header

Next to `X-Crow-Version`, Crow sends `X-Crow-Session: <crow session uuid>` with every gateway request (CROW-1476), so a request in the gateway's log maps back to the Crow session that made it, not only to the agent's own conversation id. The value is only the session's UUID, the same one `crow get-session --session` takes: no name, path or ticket. It follows the version header's rules: one more `ANTHROPIC_CUSTOM_HEADERS` line for Claude Code (workers, handoffs, Managers, and `setup.sh` for new workers), and for [Codex](#codex-sessions-opt-in) an `env_http_headers.X-Crow-Session=CROW_GATEWAY_CROW_SESSION` override whose value is exported next to the key at paste time. A gateway that configures its own `X-Crow-Session` header (any case) keeps it, and Crow adds none. No gateway, no header. The other direction, from an agent conversation id to the session, is `crow find-session --agent-session <id>`; `crow get-session` lists a session's conversations as `agent_conversations`.

```bash
jq -r '.env.ANTHROPIC_CUSTOM_HEADERS' <worktree>/.claude/settings.local.json | grep -i '^x-crow-session:'
```

> **Precedence note:** Claude Code applies its `settings.local.json` `env` block on top of the environment it inherited, so a value in that block wins over the launch line and over a `~/.zshrc` export (checked against Claude Code 2.1.322: a variable set in both reads the settings value inside the agent). Crow writes the same gateway to both places, so they agree on a normal launch; the launch line still matters for a variable the block doesn't set, such as an inherited `ANTHROPIC_CUSTOM_HEADERS` it `unset`s. The intended end state is still to delete the global `~/.zshrc` exports once per-workspace gateways are configured, leaving `config.json` the single source of truth. The debug-mode recording indicator ([Telemetry, Cleanup & UI](#telemetry-cleanup--ui)) records the launch by the same rule.

> **Applied at launch:** the gateway env is resolved and written when the agent **starts** (or is handed off to another agent). A session that was already running when you edited a gateway keeps the environment it launched with — relaunch it, or hand it off, to pick up the change.

### Codex sessions (opt-in)

By default a gateway applies to **Claude Code only**; Codex sessions and Managers in the same workspace talk to OpenAI directly. A Corveil gateway can opt Codex in too (CROW-1407, [ADR 0030](adr/0030-codex-through-the-workspace-gateway.md)):

```bash
# Blank header value keeps the stored key; only the Codex setting changes.
crow gateway set --workspace corveil --base-url https://corveil.io \
  --header "x-citadel-api-key:" --codex-upstream auto
crow gateway get --workspace corveil        # → "codex_upstream": "auto"
```

```jsonc
"gateway": {
  "baseURL": "https://corveil.io",
  "customHeaders": { "x-citadel-api-key": "op://…" },
  "codexUpstream": "auto"   // auto | chatgpt_codex | openai_api; absent = Codex not routed
}
```

- **What changes** — Codex launches through Corveil's `/v1/responses` passthrough using per-run `-c` overrides (a `crow-corveil` model provider). Your `~/.codex/config.toml` is never edited. Codex keeps its own ChatGPT sign-in or API key; the gateway's `x-citadel-api-key` is sent as `X-Corveil-Key`, never in `Authorization`.
- **Upstream** — `auto` reads how Codex is signed in (`$CODEX_HOME/auth.json`): ChatGPT → `chatgpt_codex`, API key → `openai_api`, unknown → `chatgpt_codex`. Pin it with `chatgpt_codex` / `openai_api`. `--codex-upstream off` stops routing.
- **Why opt-in** — `chatgpt_codex` forwards your ChatGPT subscription token, which OpenAI does not document; Corveil asks for an org banner before customers enable it.
- **Requirements** — the gateway must carry an `x-citadel-api-key` (or `X-Corveil-Key`) header; any other gateway is not a Corveil gateway and Codex is not routed. A base URL with shell-special characters is also refused (logged).
- **Which gateway** — the same rules as Claude, below; a tagged Codex Manager uses its workspace's gateway and isn't routed when that workspace has none. Only the primary and untagged Managers use `managerGateway`.
- **The key** — never in argv, a stored terminal command, `config.toml`, or `settings.local.json`: Crow types `export CROW_CORVEIL_GATEWAY_KEY='…' && ` into the pane right before the command. `op://` values are resolved at that moment.
- **Restarts after toggling** — Codex threads belong to the provider they were recorded under (`crow-corveil` when routed). A Codex work, job or review session restarts into its own thread only when that thread was recorded under the provider the restart uses, so the first restart after you turn routing on (or off) opens a fresh thread. A Codex Manager resumes its thread by id only when that thread was recorded under the provider this launch uses; otherwise it starts a fresh thread (Codex 0.166+ refuses a cross-provider resume and would drop the pane to a shell). The same applies to a thread you started by hand in the Manager pane with your own provider.
- **Observability** — routed requests appear in Corveil's request log (`corveil control observability logs-list`, path `/v1/responses`, `upstream: chatgpt_codex|openai_api`). Corveil's `sessions-list` currently derives gateway sessions for Claude Code only.

The launch log names the outcome for any session with a gateway:

```
[SessionService] Codex gateway for session <uuid>: routed via https://corveil.io/v1 (X-Corveil-Upstream: chatgpt_codex)
[SessionService] Codex gateway for session <uuid>: not routed — the gateway has not opted Codex in (…)
```

### Which gateway applies

Crow resolves a session's workspace two ways, in order:

1. **By worktree location** — work and job worktrees live at `{devRoot}/{workspace}/{repo}-{n}-{slug}`, so the folder directly under the dev root names the workspace. Matched case-insensitively. Crow-owned dev-root directories are skipped rather than looked up, so `crow-reviews` is reserved and cannot be a workspace name.
2. **By repo** — review sessions clone to `{devRoot}/crow-reviews/{repo}-pr-{N}`, which sits outside any workspace folder, so there's no path to read a workspace from. Crow instead takes the PR's `owner/repo` and finds the workspace that claims it: a slug matching `alwaysInclude` or `autoReviewRepos` (the same `org/*` glob syntax those lists use elsewhere). Before CROW-891 this step didn't exist, so **every** review silently ran with `ANTHROPIC_*` unset regardless of its workspace's gateway.

Notes on the repo lookup:

- **`excludeReviewRepos` is not consulted.** It controls what the review board *shows*, not which workspace a repo belongs to — a repo you've hidden from the board still gets its workspace's gateway when you review it manually.
- **Ambiguity is deterministic.** If two workspaces claim the same repo, one naming it exactly (`acme/widget`) beats one matching only through a glob (`acme/*`); among equals, the earlier workspace in `config.json` wins.
- **A `"*"` pattern claims everything**, making that workspace the fallback owner for any repo no other workspace names.
- **No match means unset, not inherit.** A PR in a repo no workspace claims runs against the vanilla Anthropic API and logs `No workspace claims repo …`. The Manager's gateway is never inherited by other sessions — see [Manager gateway](#manager-gateway).

Both membership lists are editable from **Settings → Workspaces** or with `crow workspace edit --workspace NAME --always-include acme/widget --auto-review-repo 'acme/*'` (note those flags replace the whole list rather than appending — see [cli-reference.md](cli-reference.md#workspace-commands)). So a review that resolved to no gateway is usually fixed by adding its repo to the owning workspace.

Because the two lookups are independent, a repo cloned under one workspace's folder but claimed by *another* workspace's membership list resolves **differently depending on session kind** — a work session by path, a review of that repo's PR by slug. That is intended (the slug fallback exists precisely because review clones have no workspace folder), but it means "reviews fail and work sessions don't" can be a workspace-binding symptom rather than an agent one. To see which applied, either read the launch line in the daemon log:

```
[SessionService] Gateway for session <uuid>: workspace 'Corveil' (matched by repo_slug)
    -> https://gw.example.com, headers: x-citadel-api-key
```

or ask before launching, with `crow get-session --session <uuid>` — its `workspace_name` / `workspace_match` fields report the same decision (see [cli-reference.md](cli-reference.md#crow-get-session)). Header **names** appear in the log line; values never do.

### Secret storage

A header value can be either:

- **An `op://` reference** (recommended) — resolved at session launch via the 1Password CLI (`op read`). The secret is **never written to `config.json`**. Requires `op` installed and signed in; a failed lookup drops that header and logs a redacted warning (the gateway then rejects the request rather than silently falling back to the vanilla API).
- **A plaintext value** — stored as-is in `config.json` (mode `0600`). Convenient for local dev, but **anyone with read access to the file can see the key**. The Settings UI shows a warning. Prefer an `op://` reference for production keys.

Either way, the value must not carry **literal surrounding quotes** — a `"` or `'` at both ends. Values are stored and transmitted verbatim, so the quotes become part of the credential and the gateway rejects the request, which the agent reports only as "API error". Worse, quotes around an `op://` reference stop it from being recognized as one, so it is never resolved and the literal string is sent instead. Every write path now rejects this shape.

A value stored *before* that check still launches — Crow warns rather than editing a credential it can't verify. Look for:

```
[GatewayResolver] Header 'x-citadel-api-key' has a value wrapped in quote characters; …
```

Re-set it with `crow gateway set` (no inner quotes) to clear the warning.

`op://` keeps secrets out of `config.json` — but note it does **not** mean "no secret on disk." The *resolved* value is written into the worktree's `.claude/settings.local.json` `env` block (so manual re-runs inherit it) and cached there for the worktree's lifetime. That file is gitignored and written `0600` (owner-only), the same protection `config.json` gets. Resolved secret values are never logged.

Since CROW-891 this also applies to **review clones**, which contain code from the PR's author. The file is still `0600` and Crow never executes the clone, but the resolved header now lives inside a directory of untrusted code — so an agent in a review session can read it if a hostile PR talks it into doing so. If that matters for your gateway key, exclude those repos from the workspace's `alwaysInclude`/`autoReviewRepos` so reviews on them resolve to no gateway.

### Manager gateway

The primary Manager sits at the dev root and isn't bound to a single workspace, so it has its **own** top-level gateway rather than inheriting any one workspace's:

```jsonc
{
  "managerGateway": {
    "baseURL": "https://corveil.io",
    "customHeaders": { "x-citadel-api-key": "op://Spotlight Prod/Citadel/api_key" }
  }
}
```

Same shape, same secret-storage rules, same two-way injection (written to `{devRoot}/.claude/settings.local.json`). Configure it under **Settings → Automation → Manager AI Gateway**. Takes effect on the next app launch.

**It covers the primary Manager and untagged extra Managers only.** An extra Manager tagged with a workspace (`crow create-manager --workspace`) takes that workspace's gateway, and **no gateway** when the workspace has none or the workspace was removed, exactly like a work session in it (CROW-1478). It never falls back to `managerGateway`, so a workspace with no gateway keeps its Managers' traffic out of every Corveil org. To route a workspace's Managers through an org, set that workspace's gateway. The launch log says which applied:

```
[SessionService] Manager gateway for workspace tag <uuid>: workspace 'Personal' has no gateway; ANTHROPIC_* will be unset
```

In the web Settings, the org picker for both the Manager gateway and a workspace's gateway has an **Off** choice: no gateway. A gateway with nothing stored shows **Off**; an org-derived gateway opens on its org, named in the status line (`Routing through Corveil org "Acme" (https://corveil.io)`), because `get-config` reports which org each stored gateway was derived from (`gateway_orgs`, org id and name only).

## Corveil connection (first-class)

For a **Corveil** gateway, the recommended path is not a hand-entered `x-citadel-api-key` header but a first-class OAuth **connection** (CROW-1117, [ADR 0020](adr/0020-first-class-corveil-integration.md)). You **Connect** once under **Settings → Integrations → Corveil**; Crow self-registers with Corveil's authorization server (Dynamic Client Registration + PKCE, a `127.0.0.1` loopback callback), stores the resulting tokens in a top-level `corveilConnection` block, and keeps the access token fresh in the background (CROW-1125). From there the gateway editors show an **org dropdown** instead of a raw base-URL + header form: pick an org and Crow mints (or reuses) **one** `sk-citadel-…` gateway key for it and injects the derived gateway automatically.

```jsonc
{
  "corveilConnection": {
    "baseURL": "https://corveil.example",
    "clientID": "…",                    // from Dynamic Client Registration
    "connectedUser": { "id": "…", "email": "…", "name": "…" },
    "orgKeys": [                          // metadata only — never key material
      { "orgID": "org1", "orgName": "Acme", "keyID": "key1", "keyPrefix": "sk-citadel-AbC" }
    ]
    // oauth tokens + per-org key secrets live here too, stripped before any browser sees them
  }
}
```

- **The connection is the source of truth; the gateway is *generated* from it.** When a workspace (or the Manager) is bound to an org, the effective `WorkspaceGateway` is `baseURL` + `x-citadel-api-key: <that org's key>` — so [gateway resolution](#which-gateway-applies) and the [session-log collector](session-log-collector.md) consume it as an ordinary gateway, no special-casing.
- **One key per org, reused.** Every workspace bound to the same org shares its one key. The backend rotates the key on each mint, so Crow reuses the stored value and only re-mints on an explicit rotate.
- **Local-only, like every other credential.** The whole `corveilConnection` surface — Connect, org selection, and the migration verbs below — is authored only over the local Unix socket / a local-direct browser POST; a remote web session gets a read-only view (tokens and key values stripped). See [Gateways & Secrets](cli-reference.md#gateways--secrets).
- **No Corveil account yet?** Click **Start a free trial** beside Connect (CROW-1783). Crow opens Corveil's sign-up, `{base}/auth/signup?campaign=crow&utm_source=crow`, so Corveil records the trial as coming from Crow. The base URL is the one in the field, or `https://corveil.io` when it is empty. Sign up, open the emailed link in the same browser, then click **Connect to Corveil**: you are already signed in, so it goes straight to consent and ends connected as usual. The trial is a separate step because Corveil's OAuth authorize has no sign-up path, and its pending request can't wait for the emailed link.
- Drive it from the CLI with `crow corveil connect` / `status` / `list-orgs` / `select-org` (see the [CLI reference](cli-reference.md#the-corveil-connection)).

### Managed / design-partner workspace defaults

On an install we operate for a customer, the audit-plane claim must be true *by default* — so a **newly created** workspace defaults both the org **gateway binding** and **session log-sync** on (CROW-2841, [ADR 0023](adr/0023-managed-workspace-defaults.md)). This is derived from the connection, not a separate flag:

- **When it applies:** the install has a connected `corveilConnection` with **exactly one** provisioned org whose gateway can be derived. That org's `baseURL` + `x-citadel-api-key` is bound as the new workspace's `gateway`, and `uploadSessionLogs` is turned on — so harness traffic routes through the org's gateway and transcripts upload as session artifacts, feeding the [Builder evidence ledger](https://github.com/corveil/corveil/issues/2838), with nothing to configure.
- **Self-hosted OSS is unchanged.** No Corveil connection ⇒ no managed org ⇒ today's opt-in (off) defaults, untouched.
- **Conservative and reversible.** Zero provisioned orgs, or **more than one** (ambiguous — we won't guess which org a workspace belongs to), fall back to no default. Only *new* workspaces are affected — an existing one is never re-flipped, `crow workspace add --upload-session-logs false` is honored (the gateway still binds — a distinct audit item), and you can always untick the box / `crow gateway clear` afterward.

### Migrating manual gateways to the connection

If you configured Corveil the old way — a `gateway` with a hand-entered `x-citadel-api-key` header — you can bring that key under the connection without disrupting the running session (CROW-1126):

```bash
crow corveil detect-gateways                          # list manual x-citadel-api-key gateways, classified
crow corveil link-gateway --workspace Acme --org org1 # adopt one workspace's key into the connection
crow corveil link-gateway --manager --org org1        # …or the Manager gateway
```

- **`detect-gateways`** scans the Manager and every workspace gateway for the `x-citadel-api-key` header and classifies each: **`managed`** (already equals the connection's derived gateway for a provisioned org), **`linkable`** (a plaintext key on the connection's base URL — adopt it), or **`manual`** (not linkable yet, with a `reason`: no connection, an `op://` value, or a base URL that doesn't match the connection). Key material is never printed — only a redacted prefix.
- **`link-gateway`** *adopts* the target's existing plaintext key as the named org's key in the connection. It is **non-disruptive** (the running key is unchanged) and **offline** — because the Corveil backend has no key→org lookup, you supply the org. The adopted key is stored with **no key id** (it was entered by hand, not minted by Crow), which is also the upgrade path: a later `crow corveil select-org --org <id>` mints a real, revocable managed key in its place. Only a gateway on the **connection's own base URL** is adopted (`op://` references are not); and if the org already has a *provisioned* key, `link-gateway` refuses rather than orphan it — retire it with `crow corveil deselect-org --org <id>` first (that revokes it on Corveil), then link.

## Machine identity

Each install of Crow has a stable **machine id** (crow#1821), minted once and kept in `~/Library/Application Support/crow/machine.json` (mode 0600) as `{machine_id, hw, label}`. `hw` is the SHA-256 of the platform UUID (`IOPlatformUUID` on macOS, `/etc/machine-id` on Linux): the raw platform UUID is never stored or sent. On every start crowd checks `hw` against this machine, so a copied Application Support folder or a Mac migration gets a new id instead of sharing one. The id is not in `config.json`, so copying a config doesn't copy it.

- **Label.** The short host name until `crow machine label "<name>"` sets one; `crow machine label --clear` goes back. Local-only.
- **Heartbeat and upload tag.** Only while the `machines.identity` [trial flag](trial-flags.md) is on (off by default): every 30 s crowd registers the machine with each Corveil destination of the workspaces that have `uploadSessionLogs` on, and each session-log upload carries `machine_id`. What the heartbeat sends, its backoff and the `feature_disabled` pause are in the [session-log collector](session-log-collector.md#machine-identity-and-heartbeat-crow1821) doc.
- **Live state.** Only while the `machines.fleet` trial flag is on (off by default; it needs `machines.identity` on): crowd sends each of those destinations a snapshot of its own workspaces' live sessions, for Corveil's Crows page, within 15 s of a change and every 5 minutes. Sessions of any other workspace, and the primary Manager, are never sent. `crow machine fleet-preview` prints the exact body without sending it. Every field is listed in the [session-log collector](session-log-collector.md#live-state-crow1825) doc.
- **Read it** with `crow machine show` or Settings → Integrations → This machine.
- **Dispatch opt-in.** `crow machine dispatch enable` (crow#1824) stores this machine's dispatch allowlists in `machine.json` too, as `dispatch: {enabled, workspaces, kinds, agents, max_concurrent, per_hour, require_approval}`, so they never travel with a copied `config.json`. A file copied to other hardware gets a new id and loses them. The runs it claimed are kept in `dispatch-runs.json` beside it. See [Dispatch](dispatch.md).
- **Always on and weights.** `crow machine set --always-on true|false` (crow#1832) stores `always_on`, which the heartbeat sends instead of the battery rule (a machine with no battery stays up); `auto` removes it. `crow machines weight <machine> prefer|less|manual` stores this machine's weight for another (or itself) in `weights: {"<machine id>": "prefer"|"less"|"manual"}`; `normal` is the default and isn't stored. Both stay with the machine id, so a copy to other hardware loses them. See [picking the machine](dispatch.md#picking-the-machine).
- **Other Crows on your tailnet.** Only while the `machines.tailnet` trial flag is on (off by default): crowd finds your other Crows through Tailscale (`crow machines peers`), and answers `GET /.well-known/crow/machine` with this machine's id, label and build, with no sign-in. Nothing is stored. See [Your other Crows on Tailscale](tailnet.md).
- **The Machines page.** With the `machines.map` trial flag on (off by default), the sidebar has **Machines**: a map or a list of this window, your machines and Corveil, with the sessions on each. It shows what the other `machines.*` flags collect and turns none of them on. See [The Machines page](machines-map.md).

## Jira MCP

For workspaces with `taskProvider: "jira"`, Crow drives the **agent-side** Jira flow (create-with-assignee, assign/reassign, transition, fetch, comment) through the **`jira` MCP server** (`sooperset/mcp-atlassian`, Docker stdio) using the `jira_*` tools instead of `acli`. `acli` cannot set an assignee at create time, so every ticket it filed landed unassigned; the MCP `jira_create_issue` tool sets the assignee in one step. (Crow's in-app issue-board polling and auto-complete still use `acli` — only the agent flow moved.)

The `jira` server lives **globally** in `~/.claude.json`'s top-level `mcpServers`, so it is auto-loaded and trusted in every Claude Code session. Crow injects **nothing** — no per-session `.mcp.json` and no `enabledMcpjsonServers` entry (CROW-528):

```jsonc
// ~/.claude.json (user-global) — not written by Crow
{ "mcpServers": { "jira": {
    "type": "stdio",
    "command": "docker",
    "args": ["run","-i","--rm","-e","JIRA_URL","-e","JIRA_USERNAME","-e","JIRA_API_TOKEN",
             "ghcr.io/sooperset/mcp-atlassian:latest","--transport","stdio"],
    "env": { "JIRA_URL": "https://<site>.atlassian.net",
             "JIRA_USERNAME": "you@example.com",
             "JIRA_API_TOKEN": "${JIRA_API_KEY}" } } } }
```

- **Auth** is a **personal API token** (from <https://id.atlassian.com>) passed to the container via the `JIRA_*` env vars. The same global config serves worktree sessions, the Manager, and cron jobs.
- **`gh`/`glab` GitHub/GitLab task paths are unaffected.**

> **In-app status fetch.** The "Fetch from Jira" status-map button (below) is the one Jira feature that runs in the **crowd process**, which can't use the MCP. It uses a separate small credential under **Settings → Automation → Jira (status fetch)**, stored top-level in `config.json` as `jiraCredential` (`username` + an `op://`/plaintext `tokenRef`, same secret rules as gateway keys). Crow builds `Authorization: Basic base64(username:token)` on demand to call Jira's REST API directly; it is never written to a launched session.

### Jira status mapping

Jira workflow **status names are configurable per project**, so a project that renames a status (e.g. "In Development" instead of "In Progress") would otherwise make Crow's transitions silently fail. Each Jira workspace can map Crow's pipeline states to that project's concrete Jira status names via the per-workspace **`jiraStatusMap`** field:

```jsonc
{
  "workspaces": [
    {
      "name": "MyOrg",
      "taskProvider": "jira",
      "jiraProjectKey": "PROPS",
      "jiraStatusMap": {
        // Crow pipeline state (TicketStatus raw value) → this project's Jira status name
        "Ready": "To Do",
        "In Progress": "In Development",
        "In Review": "Code Review"
      }
    }
  ]
}
```

- **Keys** are Crow's pipeline states: `Backlog`, `Ready`, `In Progress`, `In Review`, `Done`. **Values** are the exact Jira workflow status names for that project (case- and spelling-sensitive).
- **A missing or blank entry falls back to the built-in default:** `Ready` → `To Do`; every other state uses its own name verbatim (`In Progress`, `In Review`, `Done`, `Backlog`). An entirely unset `jiraStatusMap` keeps today's behavior.
- Both status surfaces consult the map: the in-app **"Mark in review"** transition (`acli`) and the **agent-side** `jira` MCP flow — the `/crow-workspace` skill reads `jiraStatusMap` from `config.json`, then resolves the mapped status name to a `transition_id` via `jira_get_transitions` before calling `jira_transition_issue`.

Edit it under **Settings → Workspaces → (a Jira workspace) → Jira Status Mapping**. Each pipeline state gets a field whose placeholder is the current default — leave it blank to keep the default. If a **Jira (status fetch)** credential is configured (Settings → Automation), **Fetch from Jira** populates per-row dropdowns from the project's live workflow (`GET /rest/api/3/project/{key}/statuses`); otherwise the fields are free-text.

## Manager Terminal

The Manager tab runs Claude Code at the dev root and drives workspace orchestration. Its behavior is controlled by these top-level keys in `{devRoot}/.claude/config.json`:

- **`managerAutoPermissionMode`** (default: `true`) — passes `--permission-mode auto` to the Manager's `claude` launch so it can run `crow`, `gh`, and `git` commands without per-call approval. Requires Claude Code **v2.1.83+**, a **Max / Team / Enterprise / API** plan, the **Anthropic** API provider (not Bedrock / Vertex / Foundry), and a supported model (**Sonnet 4.6**, **Opus 4.6**, or **Opus 4.7**). On Team/Enterprise plans an admin must enable auto mode in Claude Code admin settings. On Claude Code **2.1.257–2.1.338** auto mode could stall once on the first file Read outside `{devRoot}` (CROW-1176); 2.1.339 removed that prompt (#1673). Crow does not emit a bypass for such prompts, and `--permission-prompts none` is print-mode only so it is not wired (CROW-1215). Turn this off via **Settings → Automation → Manager Terminal** if your account reports auto mode as unavailable. Worker sessions and CLI-spawned terminals are unaffected by this setting.
- **`remoteControlEnabled`** (default: `false`) — launches new Claude Code sessions with `--rc` so you can control them from claude.ai or the Claude mobile app.
- **`managerGateway`** — optional AI gateway for the Manager's `claude` launch, with its own API key. See [Manager gateway](#manager-gateway).

Changes take effect on next app launch — the Manager's stored command is rebuilt on hydration, or on demand with `crow restart-manager`. `crow automation set --manager-auto-permission-mode …` returns `"manager_restart_required": true` on a real change to say so.

## Automation

The settings behind **Settings → Automation**, editable there or from the CLI (`crow automation get|set` — see the [CLI reference](cli-reference.md#automation-commands)). Most are top-level booleans in `{devRoot}/.claude/config.json`; the auto-respond toggles live under `autoRespond`, and context compaction under `contextCompaction`.

| Key                                          | Default | Applies to                                                       |
| -------------------------------------------- | ------- | ---------------------------------------------------------------- |
| `remoteControlEnabled`                       | `false` | Newly launched sessions (adds `--rc`)                            |
| `managerAutoPermissionMode`                  | `true`  | The Manager terminal, on rebuild — see above                     |
| `reviewAutoPermissionMode`                   | `true`  | Newly launched review sessions                                    |
| `coderViewAutoPermissionMode`                | `false` | Newly launched work coder views                                   |
| `jobsAutoPermissionMode`                     | `true`  | The next scheduled job run (Settings renders it on the Jobs tab) |
| `attributionTrailers`                        | `true`  | Newly created worktrees (installs the commit-trailer hook), and each Manager at its next launch |
| `attributionModel`                           | `true`  | The next `crow attribution` call (adds `· <model>` to Crow footers) |
| `autoCreateWatcherEnabled`                   | `false` | The `crow:auto` / `crow:explore` issue watcher                    |
| `autoMergeWatcherEnabled`                    | `false` | Whether Crow merges PRs set to Ship (once the merge gate passes)  |
| `reviewInProgressLabelEnabled`               | `false` | The `crow/reviewing` status while a Crow review is in progress    |
| `autoKickoff.enabled`                        | `false` | Whether `/crow-backlog-brief` labels `crow:auto` on tickets that pass its litmus (#1608) |
| `autoKickoff.dailyLimit`                     | `3`     | The most tickets it labels in any 24 hours, across every brief (1–25) |
| `autoRespond.respondToChangesRequested`      | `true`  | Changes-requested reviews                                         |
| `autoRespond.respondToFailedChecks`          | `false` | Failed CI checks                                                  |
| `autoRespond.autoRebaseAndResolveConflicts`  | `false` | Behind or conflicted PRs (updated per `prUpdateStrategy`; [some that are only behind are left alone](automation.md#prs-auto-rebase-leaves-alone-crow1972)) |
| `autoRespond.autoReRequestReview`            | `true`  | Changes-requested PRs whose fix has landed (re-adds the reviewers), and PRs set to Ship held only on a stale approval (re-adds the approvers) |
| `autoRespond.prUpdateStrategy`               | `"rebase"` | How auto-rebase and the conflict prompt update a PR: `"rebase"` (rebase + `--force-with-lease`; the prompt has the agent merge instead once the PR has a review) or `"merge"` (never rewrites history) |
| `autoRespond.modernizeAfterDays`             | `7`     | PRs that have gone more than this many days without their base's newer commits go to `/crow-catch-up` instead of being updated; `0` turns it off (0–365) |
| `contextCompaction.autoCompact`              | `false` | Idle, large Claude Code sessions (types `/compact` before the prompt cache expires) |
| `contextCompaction.minContextTokens`         | `200000` | Which sessions count as large (compaction, the sidebar's debug-mode context badge, and `crow:auto` routing away from a cold primary Manager) |
| `contextCompaction.idleMinutes`              | `50`    | How long after its last model call a session is compacted          |

**Live — no `crowd` restart.** The daemon re-reads `config.json` rather than holding a snapshot: `applyConfigToAppState` runs each board tick, the watcher gates are closures that reload config on every call, and `AutoRespondCoordinator` takes a settings closure. So a change is picked up within about a minute. The "applies to" column is about *scope*, not latency — a permission-mode change reaches the next session you launch, not the ones already running.

Seven of the booleans default to **on**, which is why `crow automation set` takes explicit `true`/`false` values rather than bare flags: a bare-flag design could never turn one off.

**PR update strategy (CROW-1544).** `autoRespond.prUpdateStrategy` is `"rebase"` unless set, so an existing config keeps rebasing. When that rebase conflicts, the agent is asked to rebase only while the PR has no reviews, and to merge the base in once it has one. Once the base was merged into a branch this way, auto-rebase merges it again on later updates and pushes without force, because a rebase would drop the merge and bring the resolved conflict back. `"merge"` is for teams that don't allow a reviewed branch's history to be rewritten: a PR GitHub reports as BEHIND with no conflicts is updated with `gh pr update-branch` (a server-side merge commit) and no prompt; any other PR gets `git merge origin/<base>` and a plain push; a conflicting merge is aborted and handed to the agent with instructions to merge, resolve and push normally, never rebase or force-push. A workspace's `prUpdateStrategy` overrides it (see [Workspace Configuration](#workspace-configuration)). An unknown value reads as unset rather than failing to load the file; `crow automation set` and `crow workspace edit` reject it.

**Modernize old PRs (crow#1811).** While `autoRebaseAndResolveConflicts` is on, a Crow PR that has gone more than `autoRespond.modernizeAfterDays` days without its base's newer commits isn't rebased or merged. Crow asks the session's agent, once per PR, to run `/crow-catch-up` on the PR, which decides MODERNIZE, REWORK or CLOSE before anything is pushed; the branch's next commit resumes auto-rebase. Fork PRs are updated as before. `0` turns the check off, and auto-rebase then behaves as it did before. A missing or non-integer value reads as `7`, and a value outside 0–365 reads as the nearest end; `crow automation set` rejects both. See [Automation](automation.md#old-prs-go-to-crow-catch-up-crow1811).

**Hand-editing note.** `autoRebaseAndResolveConflicts` replaced a pre-CROW-551 top-level `autoRebaseWatcherEnabled`. That legacy key is still honored on read as a one-way opt-in (a stored `true` forces the new field on) but is dropped on the next write, so an opt-out through Settings or the CLI sticks. If you are editing the file by hand, delete the legacy key rather than setting it to `false`.

**Context compaction loses detail.** `contextCompaction.autoCompact` trades the agent's full conversation for a summary to avoid paying for a large cache rebuild later. Read [Context size and compaction](context-compaction.md) before turning it on.

The Automation tab also carries three board-filter lists (`defaults.excludeReviewRepos`, `defaults.ignoreReviewLabels`, `defaults.excludeTicketRepos`). Those live in the `defaults` block above and are written by `crow defaults set`; `crow automation get` echoes them read-only alongside the derived `effective_exclude_review_repos`. The tab's `managerGateway` and `jiraCredential` blocks are documented elsewhere on this page.

## Telemetry, Cleanup & UI

Three top-level blocks in `{devRoot}/.claude/config.json`, editable from **Settings → General** or from the CLI (`crow telemetry`, `crow cleanup`, `crow ui` — see the [CLI reference](cli-reference.md#settings-commands)). Their take-effect semantics differ, which is the part worth knowing before you script them.

**`telemetry`** — session analytics via Claude Code's OpenTelemetry exporter.

| Key             | Default | Range          | Description                                                     |
| --------------- | ------- | -------------- | --------------------------------------------------------------- |
| `enabled`       | `false` | boolean        | Runs the OTLP HTTP receiver                                     |
| `port`          | `4318`  | 1024–65535     | Receiver port                                                    |
| `retentionDays` | `180`   | ≥ 0            | Days of telemetry to keep; `0` disables pruning (keep forever)   |

**Requires a `crowd` restart.** `enabled` and `port` are read once at startup, and the port is baked into every agent launch's `OTEL_EXPORTER_OTLP_ENDPOINT`, so a running daemon cannot adopt a change. `retentionDays` drives a prune that runs once at startup, so it also applies at the next start. `crow telemetry set` returns `"restart_required": true` when `enabled` or `port` actually changed.

**`cleanup`** — automatic deletion of finished sessions.

| Key              | Default | Range   | Description                                            |
| ---------------- | ------- | ------- | ------------------------------------------------------ |
| `enabled`        | `false` | boolean | Arms auto-cleanup                                      |
| `retentionHours` | `24`    | ≥ 1     | Hours to keep completed/archived sessions before deletion |

**Live — no restart.** The board poll re-reads config from disk every cycle, so a change is picked up within about a minute. Deletion includes the session's worktree and branch. Review rounds of one PR share a clone, so the folder goes only with the last session using it (crow#1921); Manager, virtual, and locked sessions are never eligible. The `≥ 1` floor is enforced because the cutoff is `now - retentionHours`: `0` would delete a session the moment it completes, and a negative value would push the cutoff into the future and sweep every completed and archived session at once.

**`sidebar`** — view preferences (the `ui` CLI group's first block).

| Key                  | Default | Range            | Description                                              |
| -------------------- | ------- | ---------------- | -------------------------------------------------------- |
| `hideSessionDetails` | `false` | boolean          | Hides ticket title and repo/branch lines in sidebar rows |
| `brandmarkColor`     | `gold`  | `gold` \| `pink` | Color of the particle crow: the animated sidebar and empty-state mark, and the static `/brand.svg` behind the favicon, login card, manifest and About. The UI accent and the desktop app icon stay gold. An unknown value reads as `gold` |
| `moveIdleToLater`    | `true`  | boolean          | Moves a session to [Later](automation.md#snooze) by itself once it has been idle for 7 days (crow#1987). Read on every 30 s check; no restart |

**`ciQueue`** — the experimental [CI queue controller](ci-queue-controller.md) (crow#1787): serialize the label-gated `ci:full` suite across session PRs, one holder per CI Gate repo, with no agent in the loop. Read with `crow ci-queue status`, written with `crow ci-queue set --enabled true|false` or Settings → Experimental → CI queue. Read fresh every poll; no restart. Per-repo controls (hold, order, let-run, stop) live in `{devRoot}/.claude/ci-queues/{owner}-{name}.json`, not here.

| Key       | Default | Range   | Description                                                                 |
| --------- | ------- | ------- | --------------------------------------------------------------------------- |
| `enabled` | `false` | boolean | Runs the queue. Off: no queue reads or writes; every PR is left as it is     |

**`mergeTrain`** — where the [merge train](merge-train.md) acts instead of only planning (crow#1983). Written with `crow merge-train set --repo owner/name --acting true|false` or the buttons on the Merge train page; saving the Settings dialog leaves it as it is. Read fresh on every pass and before each write; no restart.

| Key           | Default | Range                  | Description                                                                 |
| ------------- | ------- | ---------------------- | --------------------------------------------------------------------------- |
| `actingRepos` | `[]`    | `owner/name`, any case | The repos where the train alone updates branches, adds `ci:full` and merges. A damaged value reads as none |

**`experiments`** — trial flags' state (crow#1810), keyed by flag key. The flags themselves are defined in Crow's code (`ExperimentRegistry`), each with an owner, a metric and a scope; see [Trial flags](trial-flags.md). Read with `crow flag list`, written with `crow flag on|off|verdict` or Settings → Experimental → Trials. A Settings save (`set-config`) keeps the stored block, so an open modal can't roll a trial back. Absent, or malformed, means every flag is off; a malformed entry never fails the config. State for a key this build doesn't register is kept and ignored. A `threads` block an older Crow wrote is ignored too. Per-session overrides live on the session (`crow flag on|off|clear <key> --session <uuid>`), not here.

| Key (per flag) | Default | Range                 | Description                                                                                       |
| -------------- | ------- | --------------------- | ------------------------------------------------------------------------------------------------- |
| `enabled`      | `false` | boolean               | The global switch. `kill` sets it false; `keep` leaves it true                                    |
| `startedAt`    | —       | ISO 8601 UTC          | When the current trial started. Absent while off                                                  |
| `expiresAt`    | —       | ISO 8601 UTC          | `startedAt` plus the trial's days (7 unless `--days`, 1–30). Past it with no verdict the flag stays on and reads `needs_verdict` |
| `verdict`      | —       | `keep` \| `kill`      | The trial's verdict. A verdict wins over `enabled`                                                |
| `verdictAt`    | —       | ISO 8601 UTC          | When the verdict was given                                                                        |
| `verdictBy`    | —       | string                | Who gave it, as a display name                                                                    |
| `note`         | —       | string (≤ 2000 chars) | Why                                                                                               |
| `earlierVerdicts` | `[]` | array (≤ 20)         | Verdicts on earlier trials that `crow flag on` (a new trial) or `crow flag off` replaced, oldest first, each with `startedAt`, `expiresAt`, `verdict`, `verdictAt`, `verdictBy` and `note`. Kept so the control room still records them in Corveil; they never change whether the flag is on. An entry with no `startedAt`, `verdict` or `verdictAt` is dropped |

**`chatView`** — the experimental [web Chat view](web-chat-view.md) (`crow ui set --chat-view`, Settings → Experimental).

| Key       | Default | Range   | Description                                                                 |
| --------- | ------- | ------- | --------------------------------------------------------------------------- |
| `enabled` | `false` | boolean | Shows the Terminal \| Chat toggle in session headers. Off: no toggle, no transcript polling |

**`sdkRuntime`** — not a view setting: it decides whether a work session, review, scheduled job or Manager on Claude Code, Codex or OpenCode, or a work session on Grok Build, runs its agent in a terminal or on the [SDK runtime](agent-runtime.md), which has its own view. Its keys (`enabled`, `byKind`, `continueAfterRestart`, `promptSuggestions`, `openCodeJobsWithoutAsking`, `openCodeManagersWithoutAsking`) are under [Agent Selection](#agent-selection). The two flags are independent.

**`debugMode`** — diagnostic features (`crow ui set --debug-mode`, Settings → About → Debug mode).

| Key       | Default | Range   | Description                                                                 |
| --------- | ------- | ------- | --------------------------------------------------------------------------- |
| `enabled` | `false` | boolean | Turns on the sidebar recording indicator (per-session gateway and transcript glyphs, plus a Corveil request-log read, at most every 5 min, to verify gateway traffic), the sidebar [context badge](context-compaction.md) (e.g. `704k · cold`), and the PR rounds badge (e.g. `R3 · F2`). Off: no glyphs, no badges, no `recording` field on `list-sessions` / `get-session`, no request-log reads. The `context` field, context compaction and the per-PR round counts work either way |

The **PR rounds badge** says how much back-and-forth a PR took, on the rows of the work and review sessions that link it. `R` is the review rounds Crow started on the PR. `F` is its fix rounds: the distinct change requests and failed self-reviews Crow gave the work session a prompt for. The tooltip adds the agent turns on each side, which only [SDK runtime](agent-runtime.md) sessions report. A count Crow has no record of, such as the fix rounds of a PR from before Crow counted them, is left out of the badge and reads "not recorded" in the tooltip. Crow records the counts whether or not debug mode is on and keeps them after the sessions are deleted (`prRoundHistory` in `store.json`).

The **recording indicator** answers "is Corveil recording this session?" on every sidebar row. Hover a glyph for the reason, request count, when it was last seen and the org names, or tap it on a phone to expand the same text under the row. The same data is on `list-sessions` / `get-session` as `recording`: base URLs, key ids and names, org names and text only, never a header or a key.

| Glyph | States |
| ----- | ------ |
| Gateway | `verified` (this session's requests are in the gateway's request log, under its own org and key) · `mismatch` (requests landed under another org or key) · `silent` (the agent was active inside the log window, the org's requests around that moment were stored with their bodies, and none carried its conversation id) · `routed` (launched through the configured gateway, not yet proven) · `drift` (launched with something other than what is configured now) · `unverified` (a gateway is configured, but the launch predates launch recording) · `direct` / `off` (no gateway) · `unsupported` (a harness Crow doesn't route) |
| Transcripts | `uploaded` · `waiting` · `retrying` · `rejected` · `not_opted_in` (the configuration says this session never uploads) · `skipped` (opted in, but the collector couldn't upload; the reason is in the detail). Managers also show uploaded/total conversations, e.g. `1/2` |

How it is proven: Corveil's request log (`GET /api/logs`) stamps each Claude Code request with the conversation id, which is also the transcript's file name, so `crowd` joins the two. It reads each [Corveil connection](#corveil-connection-first-class) org's log with that org's own stored key (an org admin's key sees the org, a member's sees their own requests), and falls back to your `corveil` CLI login for a gateway the connection doesn't manage. Only Claude Code stamps a conversation id, so other harnesses show their launch state only. The id is read from the stored request body, so a request Corveil stored without its body (`metadata.body_capture_skipped`, e.g. the org is over its daily body budget) carries none; when the agent's last activity falls in such a span, the session keeps its launch state (usually `routed`) and its detail names the span and the reason instead of reporting `silent`. With debug mode on, the first check runs within 30 seconds (or when `crowd` starts), then every 5 minutes.

**Live in the browser — no restart, no reload.** The daemon watches `config.json`'s mtime and pushes a `configReloaded` event on change, so connected clients re-read the view-affecting slice within a couple of seconds regardless of who wrote it (Settings modal, `crow ui set`, or a hand edit).
## Notifications

The `notifications` block in `{devRoot}/.claude/config.json` controls when Crow chimes and posts a system notification. Edit it from **Settings → Notifications**, from the CLI with [`crow notifications get|set`](cli-reference.md#notification-commands), or by hand.

Notifications cascade — one fires only if `globalMute` is off, the matching global category toggle is on, **and** the per-event toggle is on.

```json
{
  "notifications": {
    "globalMute": false,
    "soundEnabled": true,
    "systemNotificationsEnabled": true,
    "eventSettings": [
      "checksFailing",
      {
        "enabled": true,
        "soundEnabled": true,
        "systemNotificationEnabled": true,
        "soundName": "Sosumi"
      }
    ]
  }
}
```

- **`globalMute`** (default: `false`) — master mute; suppresses every sound and system notification.
- **`soundEnabled`** (default: `true`) — global sound-playback toggle.
- **`systemNotificationsEnabled`** (default: `true`) — global system-notification toggle.
- **`eventSettings`** — per-event overrides, holding only the events you've actually changed. Any event you omit follows the current defaults, so leaving events out is the way to stay on Crow's defaults as they evolve. Neither Crow nor `crow notifications set` will backfill the rest.

The seventeen events are `taskComplete`, `agentWaiting`, `reviewRequested`, `changesRequested`, `checksFailing`, `autoWorkspaceCreated`, `autoMergeEnabled`, `autoMergeBlocked`, `autoRebasePushed`, `autoRebaseConflicts`, `autoRebaseStuck`, `claudeOutsideReadsBlocked`, `agentExited`, `agentRuntimeFallback`, `ciQueueDecision`, `reviewFailed`, and `configReloaded`. `reviewFailed` (crow#1921) fires when a review's checkout was deleted before it posted a verdict; Crow marks the session failed and completes it, so a new round can start. `ciQueueDecision` (crow#1787) fires when the experimental [CI queue controller](ci-queue-controller.md) needs a decision; the buttons that answer it are on the [Merge train page](merge-train.md#where-it-shows), each also a `crow` verb. `agentExited` (CROW-1540) fires once when a work session's agent exits and its terminal falls back to a shell, or a relaunch brings no agent up within 60s; Crow then holds auto-respond prompts until the agent is relaunched by hand. `agentRuntimeFallback` (crow#1618) fires when an SDK-runtime session's runner, or the Claude Code it starts, fails three times in ten minutes: Crow stops the runner and moves the session back to the terminal runtime, where a new terminal resumes the same conversation (crow#1624). It also fires when the SDK runtime flag is off and Crow can't finish moving a session to the terminal: its runner won't stop (Crow retries), or no terminal could be opened (run `crow relaunch-agent`). The 14 built-in sounds are `Basso`, `Blow`, `Bottle`, `Frog`, `Funk`, `Glass`, `Hero`, `Morse`, `Ping`, `Pop`, `Purr`, `Sosumi`, `Submarine`, and `Tink`. Custom sounds live as files in `~/Library/Application Support/crow/sounds/` (`.wav` / `.mp3` / `.aiff`, 2 MB); their names appear in `available_sounds` next to the built-ins. Per-event `soundName` stores that name as a reference — never the file bytes. A missing custom file falls back to a default at playback. Add via Settings → Notifications → Upload sound, `crow notifications add-sound <path>`, or by dropping a file into that directory.

Three things to know before hand-editing:

- **`eventSettings` must be the flat alternating array shown above** — event name, settings object, event name, settings object, … — and *not* a JSON object. That falls out of how Swift encodes a dictionary keyed by an enum, and the decoder accepts only that form. Writing `"eventSettings": {"checksFailing": {…}}` fails with `Expected to decode Array<Any> but found a dictionary`, which takes the **whole** `config.json` down with it: Crow falls back to defaults on every read, and writes refuse until you fix the file. If you'd rather read it as an object, use `crow notifications get`, which presents it that way.
- **An omitted `soundName` inside an event entry becomes `Glass`, not that event's default.** Decoding an entry can't see which event keys it, so there is no per-event fallback at that level. Writing `{"enabled": false}` for `checksFailing` silently changes its sound from Sosumi to Glass; same for `autoRebaseConflicts` / `autoRebaseStuck` / `autoMergeBlocked` (Basso), `agentWaiting`/`changesRequested` (Funk), `autoWorkspaceCreated` (Hero), `autoRebasePushed` (Bottle), `configReloaded` (Tink). Either spell `soundName` out in a partial entry, or edit through `crow notifications set`, which always writes a complete entry seeded from the event's real default.
- **The global key is `systemNotificationsEnabled` (plural); the per-event key is `systemNotificationEnabled` (singular).** The CLI flags mirror the same split.

Every other key you leave out — of `notifications` or of an individual event entry — falls back to its documented default rather than failing the load, so a partial hand edit won't break config parsing.

### Push to a phone

Sounds and system notifications need an open Crow page. Push reaches a phone or browser with Crow closed.

1. Open Crow over HTTPS. Put a proxy such as `tailscale serve` in front of `crowd` and set a web password first (see the [README](../README.md)).
2. On an iPhone or iPad (iOS 16.4 or newer), tap **Share → Add to Home Screen** and open Crow from there. Safari has no push for a normal tab.
3. In **Settings → Notifications → Push**, choose **Turn on for this device** and allow notifications. **Test** sends one.

Each device gets **Only what needs me** (an agent waiting, a review request, changes requested, failing checks, a blocked merge or rebase) or **Everything** (also finished turns, merges, branch updates and new workspaces). `globalMute`, `systemNotificationsEnabled`, and an event's `enabled` and `systemNotificationEnabled` apply to push as well. `soundEnabled` doesn't: the device decides how a push sounds.

`crowd` encrypts each push for the device and sends it to the browser maker's push service (Apple, Google, Mozilla or Microsoft), which can't read it. The devices are in `web-push.json` in Crow's Application Support folder, not in `config.json`. The Mac that runs `crowd` has to be awake and online. From the CLI: [`crow notifications devices`](cli-reference.md#crow-notifications-devices).

### Webhooks

`crowd` can post an agent's last reply to Slack, Discord or a bot each time the agent finishes a turn, and say so when a session begins to wait on you. The agent isn't told: `crowd` sends the message itself, and ignores what the webhook answers except for its status code.

It is a [trial](trial-flags.md), off until you turn it on:

```bash
crow flag on session.webhooks
crow webhook set team-slack          # asks for the address without showing it
crow webhook test team-slack
crow webhook route team-slack --default
```

Or use **Settings → Notifications → Webhooks**, and **Webhook…** in a session's menu.

**Routes** say which webhook a session uses. The nearest one wins and replaces the wider ones: the session's, its repo's, its workspace's, then the default. The route `off` sends nothing, and `inherit` removes a route. A Manager follows only a route of its own. So one bot can get everything, with one repo or session sent elsewhere:

```bash
crow webhook route grok-bot --default
crow webhook route team-slack --repo corveil/crow
crow webhook route off --session a1b2c3d4-e5f6-7890-abcd-ef1234567890
```

A finished turn is the moment Crow shows the session as Done. An interrupted or failed turn sends nothing, unless its harness reports it as a finished one, as OpenCode's terminal sessions do.

The **format** follows the address: Slack's and Discord's webhooks get a chat message with the session's name, the reply and a link to its PR or ticket. Any other address gets JSON:

```json
{
  "event": "session.done",
  "delivery_id": "0F0C6D0E-7E0B-4B62-8E0E-0B7B6B0B5A11",
  "occurred_at": "2026-12-29T21:06:17Z",
  "session": {
    "id": "A1B2C3D4-E5F6-7890-ABCD-EF1234567890",
    "name": "crow-2069-record-screen",
    "kind": "work",
    "agent": "claude-code",
    "workspace": "Corveil",
    "repo": "corveil/crow",
    "ticket_url": "https://github.com/corveil/crow/issues/2069",
    "pr_url": "https://github.com/corveil/crow/pull/2072"
  },
  "response": "The recorder is in New. All tests pass.",
  "response_truncated": false
}
```

When a session begins to wait on you, the event is `session.needs_you`. It has the same fields, `response` is `null`, and `needs` lists what is new:

```json
"needs": [
  { "kind": "merge_ask", "message": "PR #2072 is approved. Ship it or hold it?", "since": "2026-12-29T21:06:17Z" }
]
```

`kind` is one of the [`needs_you`](automation.md#the-sidebars-four-sections) kinds, such as `question`, `approval`, `merge_ask` or `run_failed`. Each is sent once, when it appears. A snoozed session sends none, and what already waited when `crowd` started isn't sent. An agent that ends its turn with a question can send both events.

In `session.done`, `response` is `null` when the agent's harness doesn't report its reply. A session without a workspace, repo, ticket or PR leaves that field out. A test has the event `test`. A failed delivery (no connection, 408, 429 or 5xx) is retried after 2, 10 and 60 seconds with the same `delivery_id`, which is also in the `X-Crow-Delivery` header. A restart of `crowd` drops waiting retries.

The address must be `https://`, or `http://` to the same machine. Redirects aren't followed. Webhooks can only be added or changed on the machine that runs `crowd`. A signed-in browser elsewhere can choose routes, send a test, and remove one. Addresses and header values are in `webhooks.json` in Crow's Application Support folder, readable only by you, and Crow never shows them again. They aren't in `config.json`.

An agent's reply can quote code or anything it read, and it leaves your machine this way.

## Directory Structure

Crow expects repositories organized under workspace folders:

```
~/Dev/                             # Development root
├── Corveil/                       # Workspace (GitHub)
│   ├── acme-api/                   # Main repo checkout
│   ├── acme-api-134-sensor/        # Worktree for issue #134
│   └── acme-api-209-review/        # Worktree for issue #209
└── MyGitLab/                      # Workspace (GitLab)
    ├── my-project/
    └── overrides/
```

Worktrees are created **at the same level as the main repo**, not in a `worktrees/` subdirectory. The path convention is `{devRoot}/{workspace}/{repo}-{ticketNumber}-{slug}`.

## Environment Variables

| Variable              | Purpose                                                                                            | Default                        |
| --------------------- | -------------------------------------------------------------------------------------------------- | ------------------------------ |
| `CROW_SOCKET`         | Override the Unix socket path for CLI ↔ server IPC (also the `crowd` bind path). When set, the HTTP `/rpc` fallback is off unless `CROW_HTTP_URL`/`CROW_HTTP_PORT` is also set. | `~/.local/share/crow/crow.sock` |
| `CROW_HTTP_URL`       | Full URL for the CLI's loopback JSON-RPC fallback when `crow.sock` is unreachable (CROW-1220). Path defaults to `/rpc` if omitted. | `http://127.0.0.1:8787/rpc` |
| `CROW_HTTP_PORT`      | Port for that fallback when `CROW_HTTP_URL` is unset | `8787` |
| `TMPDIR`              | Temporary file directory (used by the terminal subsystem)                                          | System default                 |
| `GITLAB_HOST`         | GitLab instance hostname (set automatically per workspace from `host` in `config.json`)            | —                              |
| `CROW_HOOK_DEBUG`     | Set to `1` to enable `[hook-event]` debug logging                                                  | unset                          |
| `CROW_AGENT_SDK_NODE` | The `node` that `crowd` runs the [SDK runtime](agent-runtime.md) with, read from `crowd`'s environment. Use it when the right Node isn't first on your login shell's `PATH` | the login shell's `node` |

## Session Lifecycle

A session's stored `status`. Where the sidebar shows it is its [state](automation.md#the-sidebars-four-sections): Needs you, Working, Later or Done.

| Status      | Trigger                                                                    | Sidebar indicator                                             |
| ----------- | -------------------------------------------------------------------------- | ------------------------------------------------------------- |
| `active`    | Created from New, the board, `/crow-workspace` or `crow new-session`       | Green dot (or gray / yellow / blue during terminal init)      |
| `inReview`  | PR opened or manually marked in review                                     | A line about the PR on the row                                |
| `completed` | PR merged and its ticket, if any, not still open, or issue closed (auto-detected), or manual **Finish** | Gold checkmark                                                |
| `archived`  | Manual                                                                     | Gray archive icon                                             |
| `paused`    | An older name for a [snooze](automation.md#snooze) with no end time. Accepted, never stored | Under Later                                  |

## Terminal Readiness

`TerminalReadiness` (`Packages/CrowCore/Sources/CrowCore/Models/Enums.swift:41`) tracks how far each managed terminal has progressed through startup. The sidebar dot in `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/session-row.js` (`activityIndicator`) reflects the current state:

1. **Gray dot (`uninitialized`)** — `XTermSurfaceView` exists but `createSurface()` has not been called yet.
2. **Yellow dot (`surfaceCreated`)** — the xterm.js surface exists and the shell process (`PTYProcess`) is spawning.
3. **Blue dot (`shellReady`)** — Shell prompt detected (probe file appeared).
4. **Green dot (`claudeLaunched`)** — `claude --continue` has been sent. The dot shows:
   - Solid green when Claude is idle
   - Pulsing green when Claude is working
   - Pulsing orange when Claude is awaiting input

A loading overlay shows "Waiting for terminal..." or "Shell starting..." until `shellReady` is reached.

## Safe Deletion

Deleting a session whose worktree is on a protected branch (`main`, `master`, `develop`) only removes the session metadata — the repo folder and branch are preserved. The delete confirmation dialog reflects this by showing "Remove Session" instead of "Delete Everything".

Crow looks at what is in the folder, not at how its path is written. It removes only a linked git worktree, or a review's clone at `{devRoot}/crow-reviews/{repo}-pr-{N}`. A main clone stays however the path leads to it (a symlink, other letter case), and so does a submodule or a folder with no sign of git in it; the session goes without it. A folder that another session also uses stays until the last of them is deleted. A worktree you protected with `git worktree lock` is not deleted: the delete fails, and the session stays, until you run `git worktree unlock`.

When it may remove the folder, Crow renames it to `{devRoot}/{workspace}/.crow-trash/<UUID>` and removes its files in the background, one folder at a time, so the path and the branch are free at once and the disk space a little later. `.crow-trash` goes when it is empty. Files left by a crash go at crowd's next start. If a file can't be removed (its folder is read-only, or the file is locked), Crow says so in `crowd.log`, tries once more at the next start, then renames the leftover to `stuck-<UUID>` and leaves it for you to delete.

Crow removes a folder in place instead, and the delete waits for it, when it can't be sure of the rename: the folder isn't directly inside a folder of the dev root, a symlink leads to it, git doesn't have it registered as a worktree of that clone, or it can't be renamed. If a file can't be removed then, the delete fails with the reason, and the session and the branch stay. Fix the cause and delete the session again: Crow removes the rest.

The branch is deleted with its worktree, also when it has commits you never pushed. `crowd.log` then says `Deleted branch … (was <commit>)`; `git branch <name> <commit>` brings it back while git still has the commit. Changes that were never committed are gone.
