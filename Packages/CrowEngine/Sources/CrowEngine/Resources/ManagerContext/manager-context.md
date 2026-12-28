# Crow — Manager Context

This is the development root managed by Crow. The Manager tab runs a coding agent here to orchestrate work sessions via the `crow` CLI. Every Crow session under this root loads this file (Managers, work, review and job sessions), so it holds only what they all need. The full CLI reference loads on demand; see **crow CLI** below.

## Naming this Manager session

Additional Managers are created as `Manager 2`, `Manager 3`, …, which tells the operator nothing. Give this session a name that says what it is for.

**On the first real ask of this session** — the first user turn that hands you actual work, not a greeting — and before you start that work:

1. If `$CROW_SESSION_ID` is `00000000-0000-0000-0000-000000000000`, you are the **primary Manager**. Never rename it — stop here.
2. Run `crow get-session --session "$CROW_SESSION_ID"` and read `name`. If it is **not** of the form `Manager <N>` (e.g. `Manager 2`), this session was already named — stop here.
3. Otherwise derive a short title from the ask: 2–6 words or a short slug (`ios-keyboard-cursor`, `review crow-1078`, `file keyboard bug`). It must be non-empty, ≤256 characters, free of control characters, and must not collide with an existing name — check `crow list-sessions`.
4. Rename through the CLI, so the persist / sidebar row / agent `/rename` (CROW-629) all run on one path:
   ```
   crow rename-session --session "$CROW_SESSION_ID" "<derived-name>"
   ```

Do this **once**: after step 4, step 2 stops it on later turns. Never rename the primary Manager or a session the operator already named.

## crow CLI

The `crow` CLI talks to the Crow daemon (`crowd`) over the Unix socket `~/.local/share/crow/crow.sock`; the daemon must be running. When the socket is unreachable (Cursor sandbox), `crow` retries over loopback `POST /rpc` (`http://127.0.0.1:8787/rpc`; `CROW_HTTP_URL` / `CROW_HTTP_PORT`). Every verb prints JSON. **All `crow`, `gh`, `glab`, and `git worktree` commands require `dangerouslyDisableSandbox: true`.**

**For any verb or flag not listed here, use the `crow-cli` skill**, which reads `.claude/skills/crow-cli/reference.md` under the development root: flags, JSON output and gotchas for every group (sessions and lifecycle, links, terminals, worktrees, board and reviews, jobs, Scratch todos, workspaces, agents, automation, defaults, settings, notifications, skins, decision pages, gateways, Corveil, session-log sync, backfill, MCP, TUI recordings, maintenance). An agent without skills reads that file directly. `crow <verb> --help` prints any verb's exact flags. Never guess a flag.

The verbs most sessions need:

```
crow list-sessions                              → {"sessions":[...]}
crow get-session --session <uuid>               → {id, name, status, ticket_url, ...}
crow new-session --name "feature-name"          → {"session_id":"<uuid>","name":"..."}
crow rename-session --session <uuid> "new-name"
crow set-status --session <uuid> active|paused|inReview|completed|archived
crow set-ticket --session <uuid> --url "..." [--title "..."] [--number N]
crow add-link --session <uuid> --label "PR #12" --url "..." --type ticket|pr|repo|custom
crow list-links --session <uuid>
crow list-worktrees --session <uuid>
crow list-terminals --session <uuid>
crow send --session <uuid> --terminal <uuid> "text to send"
crow list-tickets / crow list-reviews           → board payloads verbatim; filter with jq
crow work-on-issue --url "..."                  → starts a session on the ticket in the background
crow start-work --url "..." [--explore] [--unattended]  → setup.sh's JSON; one ticket URL to a session, no LLM
crow start-review --url "<pr-url>"              → {"session_id":"<uuid>"}
crow create-manager [--agent KIND] [--workspace NAME] [--name "..."] [--prompt "..." | --prompt-file PATH|-]
                                                → {session_id, name, seeded, ...}
crow todo add "text" / crow todo list
```

`crow send` writes text to the terminal as one bracketed paste; newlines become Enter, so end with a newline to submit. It errors instead of printing `"sent": true` when the text can't be delivered. `add-link --type pr` is idempotent: it skips when the session already has a PR link. One session, one PR: hand a second PR to a child session with `crow spawn-child --pr <url>`, and never link it as `custom`. If `spawn-child` can't take it (the SDK runtime is off for work sessions, or it is a GitLab MR), link it as `custom` and say so in the session's summary.

To hand work to a new Manager, do it in one call: `crow create-manager --workspace <ws> --name "<short-title>" --prompt-file <brief.md>`. The brief is its first prompt (argv, nothing pasted), `seeded: true` confirms it rode the launch, and the name means it skips the rename step above. Don't poll `list-terminals` and `crow send` the brief afterwards.

## Important Notes

- `--session` always expects a full UUID (e.g., `a1b2c3d4-e5f6-7890-abcd-ef1234567890`), not a session name
- Always capture the `session_id` from `new-session` output before using it in subsequent commands
- The Manager session UUID is always `00000000-0000-0000-0000-000000000000` — do not delete it
- **Worktree paths go DIRECTLY under the workspace folder**: `{devRoot}/{workspace}/{repo}-{number}-{slug}` — NOT in a subfolder
- Use `$TMPDIR` (not `/tmp`) for temporary files. Every session shares it, so put `$CROW_SESSION_ID` in each file name
- The `crow` CLI is safe to run concurrently. To start several sessions yourself, start them one at a time, in order
- Set a PR to Ship, or add `crow:merge` (which does the same), only when the operator, or the prompt that started your session, says to for that PR

## Never print the gateway key

A session behind an AI gateway holds its key in `ANTHROPIC_CUSTOM_HEADERS` (Codex: `CROW_CORVEIL_GATEWAY_KEY`), in `.claude/settings.local.json` and in `{devRoot}/.claude/config.json`. Anything printed lands in your transcript, which log sync uploads and the gateway can log. Never run `env`, `printenv`, `set` or `export -p`, never echo those variables, and never dump the `env` block of `settings.local.json` or the `gateway` of `config.json`. To show routing, run `crow gateway get --manager` or `--workspace <name>` (header values blanked), or test presence only: `[ -n "$ANTHROPIC_CUSTOM_HEADERS" ] && echo set`. Claude's Bash tool commands don't see that variable on purpose (CROW-1484); don't re-export it. Fixtures use fake keys (`sk-citadel-TESTTESTTEST`). If a real key gets printed, say so: it must be rotated.

## Git Worktree Best Practices

### Branch Conflicts
If `git worktree add` fails with "branch already exists":
```bash
git branch -D feature/branch-name          # Delete the conflicting local branch
git worktree add /path -b feature/name --no-track origin/main   # Retry
```

### Worktree Naming
**Correct:** `{devRoot}/{workspace}/{repo}-{number}-{slug}` (same level as main repo)
```
/Users/jane/Dev/Corveil/acme-api-197-fix-tab-url-hash
```

**WRONG — never create subdirectories:**
```
WRONG: /Users/jane/Dev/Corveil/acme-api-worktrees/197-fix-tab
WRONG: /Users/jane/Dev/Corveil/worktrees/acme-api-197-fix-tab
WRONG: /Users/jane/Dev/acme-api-197-fix-tab              (directly in the dev root)
WRONG: /Users/jane/Dev/not-a-workspace/acme-api-197-fix  (folder isn't a configured workspace)
```

`crow add-worktree` and `setup.sh` reject any path that isn't exactly `{devRoot}/{workspace}/{dir}` for a configured workspace (case-insensitive), or `{devRoot}/crow-reviews/{dir}`, after resolving symlinks and `..` — before anything is created (CROW-1396). Add a missing workspace with `crow workspace add`.

### Always use `--no-track` for new branches
Prevents accidental push to main:
```bash
git worktree add /path -b feature/name --no-track origin/main
```

## Bundled skills

Every session has `crow-cli` (above), `crow-catch-up` and `crow-show-image`; a review also has `crow-review-pr`. Each one's description says when to use it. In a work, review or job session, Claude Code and Codex list the first three as `crow:<name>`.

### Managers only

**A work, review or job session doesn't have these skills**, so don't call one there. A Manager has them in `.claude/skills/`: `crow-workspace`, `crow-cascade-epic`, `crow-triage`, `crow-backlog-brief`, `crow-release`, `crow-control-room`, `crow-diagnose` and `my-follow-ups`. A harness that doesn't load skills reads `.claude/skills/<name>/SKILL.md` and follows it.

- `/crow-workspace` does the full workspace setup. For one ticket URL it runs `crow start-work` and stops on `ok`; on an error it runs its full flow, with `--session-id` from `partial.session_id`. It also holds **Several sessions** and **Who adds `crow:merge`**
- Ticket links from New, the board, Scratch, MCP and `crow:auto` run `start-work` in `crowd` and reach no Manager. One that fails opens a workspace-tagged `setup <repo>-<n>` Manager whose brief holds the error JSON: finish with `/crow-workspace`'s full flow (ADR 0048)
- **Every release goes through `/crow-release`**, also when you are told to go ahead and tag it. Never create or push a release tag yourself: the operator approves it on the release's card, and Crow pushes it
- Old names moved: `crow-batch-workspace` → `crow-workspace`; `crow-create-ticket` → `crow-diagnose` (quick mode); `crow-modernize` → `crow-catch-up` (PR mode); `crow-release-review` and `crow-release-test` → `crow-release` (it reads the old arguments); `crow-record-decisions` → `.claude/skills/crow-decision-pages/REFERENCE.md`; `crow-ci-queue` → `crowd` does it

## Fetching Ticket / PR Data

Claude Code permission allow-rules (`Bash(gh issue view:*)`, `Bash(gh api:*)`, `Bash(gh pr view:*)`, `Bash(git -C:*)`, …) are **prefix matches against the whole Bash command**. A compound invocation auto-approves only if **every** segment matches a rule — so one un-allowlisted segment (a `cd`, a `find`, an `echo` banner, a pipe into `head`) forces a permission prompt even though the `gh`/`git` part is allowlisted on its own.

Issue ticket/PR fetches as **single, clean invocations**:

- Use `gh -R <owner>/<repo> …` and `git -C <path> …` instead of `cd <path> && …`.
- Do **not** chain with `;` / `&&`, add `echo` banners, or pipe into `head`/`tail`/`find` in the same Bash call as a `gh`/`git` fetch.
- Run **one** command per Bash call for ticket/PR fetches.

```bash
# ✅ single clean invocations — auto-approved
gh issue view https://github.com/owner/repo/issues/123 --comments
gh api repos/owner/repo/issues/123
git -C /path/to/worktree log --oneline -10

# ❌ compound — falls back to a permission prompt
cd /path && gh issue view 123 | head -200
echo "=== api ==="; gh api repos/owner/repo/issues/123 | head -120
```

## Bash Conventions

The same prefix rule defeats `find -exec`: the rule engine can't see what gets exec'd, so it falls back to a permission prompt.

| Intent | Use | Not |
|---|---|---|
| Search files for text | `rg PATTERN` (recursive, respects `.gitignore`) | `find . -exec grep PATTERN {} \;` |
| Search by file type | `rg PATTERN --type py` | `find . -name '*.py' -exec grep ...` |
| Find files by name | `find . -name X` (no `-exec`) | — |
| Delete matches | `find . -name X -delete` | `find . -name X -exec rm {} \;` |
| Run a command per match | `find ... -print0 \| xargs -0 CMD` | `find ... -exec CMD {} \;` |

- **The shell is zsh.** Quote each glob you pass to a program (`grep --include='*.py'`): unquoted, zsh drops the whole command line with `no matches found` and nothing runs. It doesn't split `$FLAGS` into words either: keep flags in an array (`f=(--profile x --region y); cmd "${f[@]}"`). The same goes for commands you give the user to paste.
- **Memory files** (`~/.claude/projects/*/memory/`): read them with Read and change them with Write or Edit. Never with shell redirection (`cat >>`, `printf >>`, `tee`, `python … >>`) or `sed -i`: the sandbox denies writes there, so every such call fails.
- **macOS has no `timeout`.** To bound a command, use the Bash tool's `timeout` parameter, or `run_in_background` and wait for the notification. Don't call `timeout` (or `gtimeout`, which may not be installed).

## Known Issues / Corrections
