# 0015 — Harness capability tiers & phased parity

- **Status:** Accepted; terminal tier frozen 2026-12-10 ([below](#terminal-tier-frozen-2026-12-10)). What happens to the agents still in it: [ADR 0050](./0050-terminal-only-agents-verdicts.md)
- **Date:** 2026-07-23
- **Deciders:** @dgershman

## Terminal tier frozen (2026-12-10)

On 2026-12-10 the operator set Crow's direction: every session moves to the
SDK view, the Agent SDK runtime
([#1612](https://github.com/corveil/crow/issues/1612),
[ADR 0035](./0035-sdk-runtime-for-claude-sessions.md)), and terminal-only work
stops. The rest of this ADR was written for the terminal runtime, where a
harness runs as a TUI in a tmux pane, Crow reads its state from hook files and
drives it by pasting into the pane. That tier is **frozen** as of 2026-12-10.

**Why.** On the SDK runtime, approvals, questions, interrupts and status are
typed events in the session (ADR 0035's contract). Most of the gaps this ADR
tracks don't exist there: a TUI prompt that stalls an unattended session, a
hook file a harness doesn't load, remote control faked by a paste. Re-checking
them keeps producing tickets nobody will work on. The 2026-12-09 audit filed
[#1669](https://github.com/corveil/crow/issues/1669)–[#1674](https://github.com/corveil/crow/issues/1674),
and all six were closed on 2026-12-10 as terminal-only.

**What changes.**

- **Gaps get tickets only on the SDK path.** File one when a gap affects
  ADR 0035's runtime contract, or a harness that runs on it. Today that is
  Claude Code, driven through the Claude Agent SDK. Codex moves to the
  contract under epic [#1866](https://github.com/corveil/crow/issues/1866),
  through a per-session `codex app-server`
  ([ADR 0042](./0042-codex-on-the-sdk-runtime.md)), and joins this rule as
  that work lands.
- **Terminal-only gaps are recorded, not filed.** When one makes this ADR or
  the [matrix](../agent-harness-matrix.md) wrong, correct the text in a docs PR
  and mark the gap as known. No ticket and no code change.
- **A change that reaches both runtimes is an SDK gap.** The SDK runtime runs
  the same `claude` as a terminal session, so a Claude Code change to
  permission modes, settings loading or hooks can reach SDK sessions too.
  Judge it by its effect there.
- **Terminal pins are no longer re-check targets.** The matrix's
  [re-check rows](../agent-harness-matrix.md#version-pinned-reasons--re-check-targets)
  that cover only the terminal runtime stay as the record of their last check.
  "A stale pin is a bug" ([Consequences](#consequences)) now applies to pins on
  the SDK path.
- **Terminal sessions keep working.** The freeze stops new work on them; it
  removes nothing. It covers capability gaps only, and doesn't change how a
  security bug is handled in either runtime.

**What an audit checks now.** The weekly `crow-harness-gap-audit` job reads
this ADR, the matrix and the [gap audit](../agent-harness-gap-audit.md). On
the SDK path it should check:

1. **The Claude Agent SDK's changelog**, from the version Crow bundles
   (`@anthropic-ai/claude-agent-sdk` in
   `Packages/CrowDaemon/agent-runtime/package.json`; 0.3.332 at the freeze,
   0.3.348 since #1759, 0.3.357 since #1930).
   Look for changes to what the sidecar maps onto the contract: message types,
   `canUseTool` permission requests, `AskUserQuestion`, `interrupt()`,
   `setPermissionMode` and `setModel`, hooks, `settingSources`, resume by
   session id, and usage and rate-limit reports. An SDK message that the
   sidecar drops without a contract event is a gap.
2. **Claude Code's changelog**, for changes that reach SDK sessions:
   permission modes and auto mode, how approvals and questions are asked, what
   settings load (an SDK review must load nothing from the PR), resume by id,
   how an SDK run ends (2.1.337 made one end `is_error: true` when auto mode
   couldn't check an action), and Claude in Chrome. TUI-only changes, such as
   startup screens, pane prompts, `--rc` and the alt screen, are
   terminal-only.
3. **The contract** ([ADR 0035](./0035-sdk-runtime-for-claude-sessions.md#contract)).
   A capability flag the sidecar sets (`AgentRuntimeCapabilities`) that the
   SDK no longer backs is a gap, and so is an event type the sidecar can no
   longer fill.
4. **The host requirements** in
   [`docs/agent-runtime.md`](../agent-runtime.md#requirements): the Node floor
   (18.14.0, the SDK's own), the Claude Code floor (2.1.327 since #1759, the
   oldest that reads the runtime's settings over stdin) and the bundle's SDK
   version against the installed Claude Code (`crow agents runtime-status`).
5. **Other harnesses only once they run on the contract** (epic #1866 and
   [ADR 0042](./0042-codex-on-the-sdk-runtime.md) for Codex's app-server,
   [ADR 0050](./0050-terminal-only-agents-verdicts.md) and epic #2035 for the
   other five). Until then their matrix columns are frozen with the
   terminal tier. For Codex on the contract, check the Codex releases against
   ADR 0042's version floor and gates.

The honesty rules below still hold: an honest gap beats a faked capability,
and a bypass flag stays rejected. Changing the job's prompt is its owner's
call; this list is what it can follow.

**Two facts corrected at the freeze.** Both come from the 2026-12-09 audit,
whose tickets were closed as terminal-only. They are corrected here and in the
matrix so the record isn't wrong while terminal sessions still run.

- **Codex hooks don't load in Crow's worktrees**
  ([#1669](https://github.com/corveil/crow/issues/1669)). Since
  [openai/codex#21969](https://github.com/openai/codex/pull/21969) (merged
  2026-05-13), Codex in a linked git worktree swaps the worktree's project
  hooks for the main clone's `.codex/` layer, and keys hook trust on the main
  clone's path. Crow's `.work` and `.job` sessions run in linked worktrees, so
  the per-worktree `.codex/hooks.json` Crow writes (CROW-1060) and the trust
  hashes it seeds (CROW-1381) are never read there. Codex state detection in
  those sessions stays dark: no `Stop` → `.done`, no `Interrupt`, no async
  `PostToolUse`. If the main clone has its own `.codex/hooks.json`, its hooks
  fire for every worktree session of that repo, with the wrong session UUID
  baked in. Review clones are full `gh repo clone` checkouts, not linked
  worktrees, so they are unaffected. The audit reproduced this offline on
  codex-cli 0.166.0 and read the same code at `rust-v0.175.0`. Not fixed:
  Codex's terminal sessions stay frozen, and Codex moves to the contract under
  epic #1866 ([ADR 0042](./0042-codex-on-the-sdk-runtime.md)), where status
  comes from the app-server, not hooks. Decision item 7 and the matrix's
  Codex hook cells say so.
- **Claude's one-time outside-read question is gone**
  ([#1673](https://github.com/corveil/crow/issues/1673)). The Claude Code
  2.1.339 changelog: *"Removed auto mode's one-time question before its first
  read outside the working directories;
  `permissions.blockReadsOutsideWorkingDirectories` still blocks such reads."*
  The stall in the CROW-1176 amendment (≥ 2.1.257, once per host since
  CROW-1523) applied to 2.1.257 through 2.1.338 only. The block setting's
  stall (CROW-1523, item 3) and Crow's launch warning (CROW-1527) still apply.
  This comes from the changelog, not a live probe. The same release made auto
  mode ask instead of refuse when its safety check can't run, and added a
  warning that the built-in safety check is ending. Whether those arrive in
  the SDK view as requests, rather than blocking a turn, is for the SDK soak
  on #1612 to confirm.

**SDK-path re-checks.** Evaluations of SDK options since the freeze. Each
option has a row in the matrix's
[re-check targets](../agent-harness-matrix.md#version-pinned-reasons--re-check-targets).

- **`askWhenAutoModeCannotCheck`: known, not wired**
  ([#1760](https://github.com/corveil/crow/issues/1760), 2026-12-16). Agent
  SDK 0.3.339 can send a call to `canUseTool`, marked `autoModeUnchecked`,
  when auto mode's check *isn't available*. Without the option the call is
  refused. A check that fails or times out stays refused either way. Behind
  Corveil the check is always available: 14 days of the operator's
  transcripts (Claude Code 2.1.336–2.1.347) held 38,270 classifier decisions.
  Five were `unavailable` refusals, and each was a one-off "repeat the call"
  gap that the agent retried by itself, not a gateway that dropped the check.
  The option would never fire, so the runner doesn't set it. It is honest only
  where a person answers: `.work` and Manager runners in Auto, never `.job`
  or `.review`. When it is wired, the card must say that auto mode couldn't
  check the call, and it must not offer `accept_for_session`, because an allow
  covers that one call only. The matrix row lists when to re-check.

## Context

[ADR 0014](./0014-pluggable-coding-agent-adapter.md) established the
`CodingAgent` adapter and registered four harnesses: Claude Code, Cursor, OpenAI
Codex, OpenCode. They are **not at parity** — Claude Code is the reference
implementation with every capability wired; the other three ship with
deliberate, documented gaps (full grid in the
[capability matrix](../agent-harness-matrix.md)).

> **Amendment (2026-07-26, #860):** a fifth harness — **Antigravity** (Google's
> `agy` CLI) — joined as an explicit **Tier-2 / experimental** target: a real,
> driveable CLI that lands below the self-hostable harnesses and ships with
> honest, documented gaps (closed-source + Google-auth-locked ⇒ a *permanent*
> self-host ❌ [corrected 2026-12-27 — see below], hooks-only state detection, no review [closed #902 — see below],
> no MCP bridge, a supply-chain gate on its binary provenance). It is the first
> harness added under the tiering this ADR defines; its gaps live in the same
> [capability matrix](../agent-harness-matrix.md) column and are governed by the
> Tier-2 rationale below.

> **Amendment (2026-07-28, #890):** Cursor's `--trust` — omitted by the original
> gap audit as headless-only (§3a) under the "honest gap over faked capability"
> principle in **Alternatives considered** below — **went interactive in Cursor
> CLI 2026.07.20** ([changelog](https://cursor.com/docs/cli/changelog); since 2026-12 a 308 to `docs.grok.com`, CROW-1571), confirmed
> against `agent 2026.07.23` (its `--help` lists `--trust` as a general flag with
> no headless-only qualifier and no `--print` gating). So it is now wired as a
> bounded, per-launch **workspace-trust seed** (`CursorLaunchArgs.trustSuffix`,
> the analogue of `ClaudeTrustSeeder`), applied on auto-launch, the Manager, and
> the handoff one-shot — closing the "fresh worktree may prompt" residual. This
> does **not** relax the honesty principle: the flag is real and verified, so
> emitting it is honest rather than a papered-over gap, and it stays bounded to
> workspace trust — **not** `--yolo`/full-bypass, with auto-permission still
> supplied separately by `--force --approve-mcps`. "Bounded" also means *scoped*:
> workspace trust is the gate that governs whether repo-supplied agent config
> (`.cursor/rules`, MCP entries, repo instructions) is honored, so the seed is
> **withheld from `.review` sessions** — their working tree is an
> attacker-controlled `gh` clone at the PR author's head. This mirrors the
> `session.kind != .review` guard already on `CodexTrustSeeder` and is a
> deliberate **divergence from `ClaudeTrustSeeder`**, which is ungated on kind
> (`SessionService.launchAgent`): Cursor follows the Codex precedent, so review
> clones are not auto-trusted by Crow — the intent is they fall back to Cursor's
> folder-trust dialog rather than launching pre-trusted, though whether `--force`
> (review's default auto-permission) still surfaces that dialog is unverified;
> withholding `--trust` is never worse than emitting it (CROW-890 review, Red 1).
> **[Superseded by the 2026-08-10 amendment below — the `.review` carve-out is
> removed.]** Requires **Cursor CLI ≥
> 2026.07.20**; the seed is emitted on every non-`.review` path, so an older
> binary is out of support. Probed 2026.07.23 that the arg parser silently
> ignores a mode-gated flag used outside its mode (`agent --output-format json
> --version` exits 0, no error), so a pre-floor build recognizing `--trust`
> would no-op it and degrade to the old prompt rather than reject the launch.

> **Amendment (2026-08-10, CROW-954):** the `.review` carve-out in the #890
> amendment above is **removed** — Cursor now seeds `--trust` on every session
> kind, review included. The carve-out rested on one load-bearing claim, that a
> review clone would "fall back to Cursor's folder-trust dialog" as a *human gate*.
> Both halves of that failed in practice:
>
> 1. **The dialog gated nothing.** Review launches already carry `--force
>    --approve-mcps` (`reviewAutoPermissionMode` ships on), so the reviewer's only
>    meaningful choice at the prompt is to trust — after which every tool call runs
>    unapproved. It was a keypress, not a decision.
> 2. **`--force` does not suppress it** — the exact question the #890 amendment
>    left "unverified". Observed on `agent 2026.08.04`: a Crow review session
>    launched with `--force --approve-mcps` stops on "Workspace Trust Required" and
>    waits. So the carve-out's cost was not theoretical — it broke the unattended
>    dispatch that makes review sessions useful, which is precisely the failure the
>    trust seed exists to prevent.
>
> The security property the carve-out was reaching for is preserved, and moved to
> where it actually holds: `SessionService.stripCursorConfigFromReviewClone` removes
> the clone's committed `.cursor/` (`hooks.json`, `mcp.json`) and is now promoted
> from a creation-time + handoff strip to run on **every** launch path via
> `prepareWorktreeForAgentLaunch` (`shouldStripCursorReviewClone`). That promotion
> is load-bearing, not cosmetic: with no dialog behind it, the strip must re-fire
> after the review skill's `gh pr checkout` (or a head-advancing re-review) restores
> the attacker's config, and a warm `crowd` restart or `crow send` reopens the clone
> through neither the creation nor the handoff arm. This is the same
> **strip-not-trust** posture Grok (#861) and Antigravity (#902) reviews already
> rely on, and it re-converges Cursor with `ClaudeTrustSeeder`, which has always
> trusted `.review` (`shouldSeedFolderTrust` returns `true` for Claude on every
> kind) — so the #890 "divergence from Claude, follow the Codex precedent" framing
> is retired for Cursor. **Codex and Grok keep their `!= .review` guards**, and
> nothing about this change argues for touching them.
>
> *Rationale restated (CROW-959):* the reason is **not** blast radius. All three
> harnesses persist trust for the clone path beyond the session: Codex and Grok
> as an entry in a shared TOML (`~/.codex/config.toml`,
> `~/.grok/trusted_folders.toml`), Cursor as a per-workspace
> `.workspace-trusted` marker under `~/.cursor/projects/`. That is a difference
> in granularity, not scope, and it can't carry the decision. Two things do:
>
> 1. **For Codex and Grok, withheld trust still gates something.** Both load
>    project hooks only in a trusted folder (Grok on a release build), so an
>    untrusted review clone keeps a committed `.codex/` / `.grok/` hook inert
>    even if the strip misses it. That is defense-in-depth *under* the strip, not
>    a replacement for it. For Grok it is partial: trust cascades from a trusted
>    parent, so a Grok Manager's devRoot seed already covers
>    `{devRoot}/crow-reviews/`, and the strip stays the durable guard.
> 2. **The CROW-954 reversal rested on observed, Cursor-specific evidence.**
>    Cursor's dialog gated nothing, because `--force --approve-mcps` already
>    applied. It also stranded unattended review, because `--force` did not
>    suppress it. Nobody has shown either for Codex or Grok.
>
> Dropping either guard needs that harness's own version of the CROW-954
> evidence, observed on a real launch. A comparison of how much the trust record
> covers is not enough.
>
> Verified interactively (not just from `--help`) on `agent 2026.08.04`: running
> `agent --trust` under a pty in a fresh repo, with no `--print`, writes
> `~/.cursor/projects/<slug>/.workspace-trusted` containing `"trustMethod":
> "cli-flag"` — the same saved decision the dialog records on accept.

> **Amendment (2026-08-28, CROW-960):** the launch-path strip above still leaves
> a **current-session** window. The review skill's `gh pr checkout` (and a
> head-advancing re-review) restores the PR head *after* the agent is already
> up, so attacker-controlled `.cursor/` / `.grok/` / `.agents/` /
> `.claude/settings*.json` / `.mcp.json` (plus `.gemini/` / `.muse/` / `.codex/`)
> sit on disk and live until the *next* `prepareWorktreeForAgentLaunch`. That
> window is shared by every harness — not a CROW-954 regression; CROW-954 only
> made Cursor's half unattended from t=0. The close is **in the review skill**
> (and the re-review prompt), immediately after checkout: a working-tree `rm`
> of the union of every harness strip surface, one place rather than four
> per-adapter changes. The launch-path gate remains the next-process backstop
> if the agent skips that step. Inspect stripped paths that appear in the PR
> via `git show HEAD:<path>` / `gh pr diff` — they are gone from disk by design.

> **Amendment (2026-11-20, CROW-1492):** the CROW-960 close never worked on
> Claude, the harness most reviews run on. The agent ran the `rm` itself, inside
> its own sandbox, and Claude Code's sandbox denies writes to the project's
> `.claude/settings.json` and `.claude/settings.local.json`. `gh pr checkout`
> runs unsandboxed and restored both, and the `rm` that followed failed with
> `Operation not permitted` on every Claude review. The skill and the re-review
> prompt now call `crow review restrip --session "$CROW_SESSION_ID"`, and
> `crowd` removes the union (`ReviewCloneRestrip.paths`, the same list the
> per-agent launch strips cover) outside any agent sandbox. The daemon acts only
> on a `.review` session's own clone under `{devRoot}/crow-reviews/`, never
> follows a symlinked parent out of it, and re-checks every path. A failed or
> incomplete strip now stops the review rather than letting it continue.

> **Amendment (2026-12-29):** the Antigravity strip, and with it the
> `ReviewCloneRestrip.paths` union, also removes `.agent/`, `_agents/` and
> `_agent/`, the other names `agy` accepts for `.agents/`. The strip and the restore before
> `git pull` share one list (`antigravityReviewCloneStripPaths`), as Codex's do.

> **Amendment (2026-07-28, #902):** Antigravity's **review** gap — recorded as a
> Tier-2 deferral (its `autoLaunchCommand(.review)` returned `nil`, so a review
> session assigned to it never launched) — **closes**. Review now dispatches the
> **inlined `crow-review-pr` SKILL body** via `agy -p "$(cat …-review-prompt.md)"`,
> exactly the path Cursor/Codex/OpenCode already take (Antigravity has no Crow
> slash-command engine, so the terse `/crow-review-pr <URL>` form was never an
> option). The inlined SKILL runs `gh pr review` itself, so the posted-verdict
> path needs no extra plumbing; the footer names Antigravity via the threaded
> `agentKind`. The security posture that justified deferring — `agy` runs a
> committed `.agents/hooks.json` with **no approval gate** — is handled by the
> same **strip-not-trust** pattern the other review harnesses use: the review
> clone's committed config (`.agents/` **and**, defensively, the Gemini-derived
> `.gemini/` — #902 r7) is removed at creation (`prepareReviewClone`) **and on
> every launch path** (`prepareWorktreeForAgentLaunch` — the one gate `launchAgent`,
> `pasteDeferredLaunch`, `createManagerTerminal`, the `send` RPC, and handoff all
> route through), and review clones are never auto-trusted. The launch-path strip
> is load-bearing, not redundant: no trust gate stands behind the strip (`agy`
> has a folder-trust prompt as of 1.4.6, but the review's `-p` launch never shows it —
> CROW-1428), and a
> warm `crowd` restart or an operator `crow send "agy -c"` reopens the clone after
> the review skill's `gh pr checkout` may have restored a committed layer from
> the head — so a creation-only strip would be insufficient (#902 review r2/r3).
> Because the strip is Antigravity's *only* defense, it removes the whole
> plausibly-discovered surface rather than the native dir alone, matching
> `stripGrokConfigFromReviewClone`.
> With review wired, the old **`shouldRefuseReviewHandoff`
> refusal** (which gated both `crow agents set --review antigravity` and the
> review handoff) is retired — the predicate now refuses nothing, kept only as
> the single coupling point for a hypothetical future review-incapable harness.
> Antigravity's **self-host** axis gap remains **permanent** (closed-source,
> Google-auth-locked; *corrected 2026-12-27:* neither permanent nor locked to
> Google's sign-in, see the
> [matrix](../agent-harness-matrix.md#antigravity-tier-2--experimental)); this amendment closes only the review deferral, not the
> Tier-2 classification.

> **Amendment (2026-08-15, CROW-1037):** Grok's Crow Auto mapping is
> `--always-approve` + hard `--deny` on `.work` and `.job`, not `--permission-mode
> auto`. The earlier matrix/code posture treated Grok's classifier `auto` as the
> analogue of Claude's `--permission-mode auto` and declined `--yolo` as a full
> bypass. Lived failure: a Grok work session with Crow Auto on still blocked
> `gh pr create` as an "external publish" until the operator typed
> `/always-approve` in the TUI. Claude under the same Crow flag would have
> opened the PR. Deny still wins over always-approve, so the `rm -rf /`
> literals stay. Reviews stay human-gated. Auto off is still bare `grok`.
>
> **Amendment (2026-08-27, CROW-1144):** Grok's *launch shape* is split by
> session kind. The 2026-07-25 probe claimed every way to pass a prompt —
> including a positional — forced headless mode, so Crow chained
> `grok --prompt-file <path>; grok -c` for every seeded launch, including
> `.work`. That is **false for grok 1.0.5**: `-p`/`--prompt-file` are
> single-turn *headless* (a "turn" is a full agentic loop run to completion,
> not a quick one-shot), and positional `[PROMPT]` is *"Initial prompt for
> the interactive session"*. Lived failure: a Grok `.work` session seeded
> from a ticket ran the whole task headlessly, so the operator never got a
> steerable TUI (`grok -c` only starts after the headless leg exits — or
> never, if it stalls waiting for input). Seeded `.work` now uses
> `grok -- "<prompt>"` (argv-bounded at 128 KiB; overflow falls back to the
> headless chain). Unattended `.job`/`.review` keep `--prompt-file` then
> `-c` — jobs need `crow send` follow-ups and reviews need a human-gated
> `gh pr review` in the resumed TUI. The "one turn and exits" doc-comment
> on `GrokLaunchArgs` is retired.
>
> **Amendment (2026-12-02, CROW-1572):** re-probed for Grok Build **2.0**, the
> unified build that moves Grok onto Cursor's agent harness. The probe ran on
> `grok 2.0.7 (11c359439e88, public 1.0.98) [unified]` and legacy `1.0.98`,
> each with an isolated `HOME`/`GROK_HOME` in a private tmux server. The
> operator's install was not touched. Grok **stays in the good tier**. Every
> flag Crow uses is unchanged, the `.grok/hooks/crow.json` file and its nine
> event names still load, and the `trusted_folders.toml` seed still skips the
> trust prompt. `--deny` still wins over `--always-approve`, so **Crow Auto
> stays `--always-approve` + `--deny`**. Grok's **Auto-review** (`--permission-mode
> auto`) escalates a block to an approval card instead of ending it, so it is not
> the honest analogue of Claude's auto mode, for the same reason Cursor's
> `--auto-review` was declined (CROW-1345). `--sandbox disabled` is never used.
> **One change:** a bare 2.x TUI opens in Auto-review, not ask. The Auto-off
> line "still bare `grok`" from the CROW-1037 amendment would therefore have
> handed Auto-off `.work`, every `.review` (whose resumed TUI holds the
> human-gated `gh pr review`) and the Manager to a classifier. On 2.x those
> launches now carry `--permission-mode default`, gated by a boot-time
> `grok --version` probe (`GrokVersionProbe`; `setup.sh` has its own bounded
> check). 1.x and an unreadable probe keep today's exact line. Legacy 1.0.98's
> bundled guide documents the same Auto-review default; closing that for 1.0.9x
> is a follow-up, because the brief pinned 1.x to its current line. The
> matrix's Grok re-check rows hold the details: no ancestor walk for
> `.claude/settings.local.json`, Cursor's own hook entries off by default, the
> session dir's >255-byte slug+hash form, and `grok acp` being absent on macOS.
>
> **Amendment (2026-08-14, #1033):** a seventh harness — **Muse Code** (Meta's
> `muse` CLI) — joined as an explicit **Tier-2 / experimental** target, the
> same class as Antigravity (#860): a real, driveable CLI that lands below the
> self-hostable harnesses and ships with honest, documented gaps (closed-source
> + Meta-auth-locked ⇒ a *permanent* self-host ❌; *corrected 2026-12-27:*
> neither permanent nor locked to Meta's sign-in, its endpoint is configurable). Its gaps live in the same
> [capability matrix](../agent-harness-matrix.md) column. Bounded auto-permission
> is the documented `--disable-approval` flag (sandbox stays); Crow never emits
> `--yolo` or `--disable-sandbox`. Review is strip-not-trust (withhold
> `--trust-workspace`, strip `.muse/` + `.agents/` on every launch path). The
> adapter was wired against official docs dated 2026-08-14, **not** a local
> `muse --help` — several cells are tagged needs-eval / wire-worthy for a real
> binary pass before Muse is promoted out of Tier-2.

> **Amendment (2026-08-13, CROW-1001):** **Decision item 3's Codex clause was
> not a stale pin — it was never correct**, and that is a failure mode this ADR
> did not anticipate. The recorded reason for `supportsRemoteControl = false`
> ("Codex doesn't do remote control"; elaborated in the matrix as "Codex's TUI
> isn't stdin-drivable the way `crow send` fakes RC for the others") described
> Crow's *own* plumbing, not upstream Codex — and described it wrongly.
> `crow send` does not write stdin: `TerminalRouter.send` → `TmuxBackend.sendText`
> is tmux `load-buffer` → `paste-buffer` → `send-keys Enter`. Codex's composer
> accepts exactly that, verified in a live pane on `codex-cli 0.141.0`. Since the
> flag gates only the badge and `remoteControlActiveTerminals` — never
> `TerminalRouter.send` — Codex sessions had been remotely drivable the whole
> time, with the UI asserting the opposite. Item 3 is corrected below and the
> flag is now `true`.
>
> The re-check discipline this ADR establishes is aimed at claims **with an
> expiry date** ("sync-only as of v0.139.0"). It has no answer for a claim that
> was wrong on the day it was written, because re-probing *upstream* would never
> have caught this one: nothing about Codex changed. What was needed was
> re-reading Crow's own send path. The lesson for future gap entries: when the
> stated reason is about **Crow's** capability to drive a harness rather than the
> harness's capability, cite the Crow code path that makes it true — a reason
> naming `TerminalRouter.send` would have been falsifiable by reading one
> function. Native `codex remote-control` was evaluated in the same pass and
> **declined on its own merits**, unrelated to the flag; the three blockers and
> their version caveats are in the
> [matrix](../agent-harness-matrix.md#remote-control) and gap audit §3b.

> **Amendment (2026-09-02, CROW-1175):** Cursor CLI **2026.08.26** shipped
> `agent persist` — keep the agent running after you disconnect (`/detach`,
> `agent persist attach`, `list`/`stop`, `--resume`). This is an honest
> upstream flag, not a missing `--continue` (that closed in #829) and not
> native RC. The load-bearing question was whether persist outlives a Crow
> pane kill (`crow recreate-terminal` / tmux rebuild) *and* stays
> paste-drivable per session. Probed against installed `cursor-agent
> 2026.08.31-4057e58` (changelog date 2026.08.26; `--help` + the bundled
> `./src/persistence/persistent-session.ts`):
>
> 1. **Persist is Cursor's own tmux wrapper**, not a process that outlives
>    tmux. It stands up a second server (`tmux -L cursor-agent -f /dev/null`),
>    `new-session -d` with `destroy-unattached off`, and `/detach` is
>    `tmux detach-client`. State lives under `/tmp/cursor-agent-persist-<uid>/`.
>    A `pane-died` hook with `killSession: true` tears the session down when
>    the persist pane itself dies.
> 2. **It no-ops inside Crow's launch environment.** If `$TMUX` is already
>    set, persist forwards argv to a normal `agent` launch rather than
>    creating a persistent session. Crow always launches inside a tmux pane
>    ([ADR 0001](./0001-tmux-only-terminal-backend.md)), so `agent persist`
>    as a Crow launch command would never persist. Forcing it would mean
>    unsetting `$TMUX` to fight that guard, then nested tmux (Crow's server
>    attaching to Cursor's).
> 3. **`crow send` still needs a live attached TUI.** After `/detach` the
>    Crow pane has no composer; persist also refuses a non-interactive
>    stdin/stdout. Paste-drivable only while attached — the same property
>    Crow's tmux pane already provides.
> 4. **Control plane is machine-global.** `persist list`/`stop` enumerate
>    every `@cursor_managed` session on the `cursor-agent` tmux server.
>    Names are `cursor-<workspace-slug>-<hash>-<n>-<rand>`, not Crow session
>    UUIDs. Crow runs N Cursor sessions; a user's own `agent persist`
>    outside Crow shares that server. Same defect *class* as Codex's
>    app-server daemon (CROW-1001 blocker 2), even though this is a pool of
>    tmux sessions rather than a singleton socket.
>
> Per the ticket's rule: persist is TTY-detach only and still needs a live
> pane for `crow send`, so **do not wire**. Crow's tmux pane already *is*
> that. `crow recreate-terminal` keeps relaunching with `--continue`.
> Re-check only if persist starts a session *from inside* `$TMUX` without
> nesting, addresses sessions by an id Crow can scope, and stays
> paste-drivable while detached. Decision item 2's resume closure is
> unchanged (`--continue`); this amendment records that persist is not the
> next resume layer. Live state:
> [`docs/agent-harness-matrix.md`](../agent-harness-matrix.md).
>
> **Amendment (2026-09-02, CROW-1177):** Codex grew an `Interrupt` hook
> (0.150.0 `#40511`; executor coverage in 0.152.0 `#41432`). It is an honest
> observational event — the abort-path sibling of `Stop`, not a permission
> bypass. Crow registers it **sync** in per-worktree `.codex/hooks.json` and
> maps it to `.waiting`, not `.done`: `JobScheduler.finishDecision` completes
> only on `.done`, so treating a cancel (Esc, Ctrl+C, or a `crow send`
> follow-up that aborts the in-flight turn) as `Stop` would complete a `.job`
> mid-turn. Upstream `Stop` and `Interrupt` are exclusive paths
> (`run_turn_stop_hooks` vs `run_turn_interrupt_hooks`). Official hooks docs
> still omit `Interrupt` and still claim async command hooks are unsupported —
> that page is stale; the pin is `discovery.rs` plus the changelogs. Crow does
> **not** emit `async: true` on `Interrupt` even though upstream honors it for
> this event (unlike `SessionEnd`): CROW-1065's "safe by construction"
> argument assumed `PostToolUse` was the only async Codex event, and
> `Interrupt` mutates `activityState`. Timeout is written as 3s (upstream
> clamp). Pre-0.150 Codex ignores the unknown key (`HookEventsToml` has no
> `deny_unknown_fields`), so emitting it does not drop the other six hooks.

> **Amendment (2026-10-27, CROW-1344):** Codex turned `instant_interrupt` on
> by default in 0.162.0. A live TUI trace on 0.163.0 corrects one clause of
> the CROW-1177 amendment above: a `crow send` follow-up does **not** abort
> the in-flight turn. The TUI submits a paste plus Enter while working as a
> `turn/steer`. The preempted step returns `needs_follow_up: true` rather than
> `TurnAborted`, so the hooks are `UserPromptSubmit` inside the same turn, no
> `Interrupt`, and one `Stop` when the turn really ends. Esc still gives
> `Interrupt` and no `Stop`. The completion contract holds without a version
> gate or a `-c features.instant_interrupt=false` override. The trace and the
> `turn.rs` pin are in
> [`docs/agent-harness-matrix.md`](../agent-harness-matrix.md).

> **Amendment (2026-09-02, CROW-1176):** Claude Code **≥ 2.1.257** added a
> **one-time prompt in auto mode** before the first file Read outside the
> working directories, plus `permissions.blockReadsOutsideWorkingDirectories`
> to make those reads a hard deny. The same release added a **Containment
> Escape** classifier rule (cloud metadata-credential fetches, egress evasion,
> cross-tenant reach are no longer auto-approved unless the environment marks
> them expected). Crow's recap pin (`awaySummaryEnabled`, ≥ 2.1.108) is
> unchanged — this is a different auto-mode contract.
>
> Crow treats Claude `--permission-mode auto` as the reference unattended path
> for `.job` / Manager / (when enabled) coder-view Auto. A new interactive
> prompt in that mode can stall `JobScheduler` follow-ups and Manager
> orchestration the same way Cursor's folder-trust dialog did before CROW-954.
> The eval (changelog 2.1.257, permissions / auto-mode docs, `claude --help`
> on the installed **2.1.232** which is *below* the pin, so a live Crow-tmux
> PTY pass on ≥ 2.1.257 remains a human re-check):
>
> 1. **The prompt is specified for auto mode**, not only Manual. Crow launches
>    the interactive TUI with `--permission-mode auto` in a tmux PTY (not
>    `-p`). `bypassPermissions` / `--dangerously-skip-permissions` skip
>    prompts; `dontAsk` auto-denies. Crow uses none of those.
> 2. **Working directories** are the launch cwd plus `--add-dir` /
>    `permissions.additionalDirectories`. A Crow work/job worktree is
>    `{devRoot}/{workspace}/{repo}-{n}-{slug}` — sibling worktrees, the main
>    clone, `$TMPDIR`, and `$HOME` are outside. A review clone is
>    `{devRoot}/crow-reviews/{repo}-pr-{N}` — the original checkout, sibling
>    clones, `$TMPDIR`, and `$HOME` (e.g. `gh` creds) are outside. The Manager
>    cwd is `{devRoot}`, so workspace worktrees under it are inside; `$HOME`
>    and `$TMPDIR` are still outside. Review sessions that `cd` / Read outside
>    the clone are the likely first hit.
> 3. **No honest pre-answer.** `blockReadsOutsideWorkingDirectories` only
>    *blocks* extra-workdir Reads (stall by denial). `--add-dir` /
>    `additionalDirectories` expand the working set — `--add-dir` of `$HOME`
>    / `$TMPDIR` / sibling checkouts is the too-permissive fake, and
>    `--add-dir` also loads skills/commands/agents from the added dir.
>    `skipAutoPermissionPrompt` is a different one-time notice ("make auto
>    your default"). `--dangerously-skip-permissions` / `bypassPermissions`
>    would also drop Containment Escape — **brittle-reject**.
> 4. **Honest answer: auto can now stall.** Crow keeps emitting
>    `--permission-mode auto` and does **not** paper over the prompt. The
>    matrix Auto-permission cell is ⚠️ with that residual. Containment Escape
>    is a security classifier, not a Crow gap — do not disable it.
>
> **[Corrected 2026-12-10, #1673: Claude Code 2.1.339 removed this one-time
> question, so the stall applied to 2.1.257 through 2.1.338 only. See
> [Terminal tier frozen](#terminal-tier-frozen-2026-12-10).]**

> **Amendment (2026-09-09, CROW-1215):** Claude Code **≥ 2.1.259** added
> `--permission-prompts none` — CROW-1176's deny-not-allow sibling, not a
> silent allow. Anything that would prompt is denied automatically while the
> active permission mode (including `--permission-mode auto`) keeps deciding,
> and Containment Escape still applies. The ticket asked whether that could
> convert extra-workdir auto-mode Read stalls into denials so `JobScheduler`
> / Manager do not wait forever on a tmux PTY prompt. Eval against official
> docs (CLI reference + [headless](https://code.claude.com/docs/en/headless)
> "Turn off permission prompts in unattended runs"; changelog 2.1.259):
>
> 1. **Print-mode only.** The CLI reference: *"Set who answers permission
>    prompts in print mode."* The documented example is
>    `claude -p --permission-prompts none "query"`. The headless page puts
>    the flag under unattended `-p` runs (Agent SDK `canUseTool` host /
>    `--permission-prompt-tool`); without a host, `-p` already denies those
>    leftovers and the flag additionally tells Claude not to retry. Crow
>    launches the **interactive TUI** with `--permission-mode auto` in a
>    tmux PTY ([ADR 0001](./0001-tmux-only-terminal-backend.md)), not `-p`.
>    A print-mode-only flag cannot convert a TUI stall into a denial.
> 2. **Even if it were TUI-legal, Manager deny-fail is worse than a stall.**
>    Extra-workdir Reads that today *prompt* (`$HOME` for `gh` creds,
>    `$TMPDIR`, sibling worktrees outside a job/review cwd) would instead be
>    *denied*. The Manager cwd is `{devRoot}` so workspace worktrees are
>    inside, but `$HOME` / `$TMPDIR` are still outside — a deny there would
>    break orchestration. The ticket already scoped any wiring to `.job`,
>    not Manager; that scoping is moot while the flag is headless-only.
> 3. **Containment Escape and auto classification still run** with the flag
>    (changelog + headless docs). That is not a reason to wire it on a
>    surface it does not apply to. It is also not `--dangerously-skip-permissions`
>    / `bypassPermissions` — those remain brittle-reject.
>
> Per the ticket's rule: headless-only ⇒ **do not wire**. CROW-1176's stall
> note stays the honest gap. Launch tests pin that no Claude path emits
> `--permission-prompts`. Re-check only if the flag becomes TUI-legal
> (interactive, no `-p`) *and* is documented as converting extra-workdir
> auto-mode Read prompts into denials without dropping Containment Escape —
> then re-evaluate for `.job` only, never Manager.
> **[2026-12-10, #1673: the stall this flag was weighed against is gone since
> Claude Code 2.1.339. The decline stands.]**

> **Amendment (2026-10-27, CROW-1345):** Cursor's **Auto-review** run mode
> (`--auto-review`) is now in the official
> [Run Modes](https://cursor.com/docs/agent/security/run-modes) and
> [permissions](https://cursor.com/docs/reference/permissions) docs, which
> met #829's re-check condition. It is the closer *shape* to Claude's
> classifier mode than `--force` (Run Everything), so the question was whether
> it could replace `--force --approve-mcps` on any kind. Probed in a private
> tmux server against `cursor-agent 2026.10.22-27dcf5f`:
>
> 1. **A block is a stall, not a denial.** Allowlisted and classifier-allowed
>    calls run, but a block ends in a TUI "Run this command?" card that waits
>    for a human. A sibling `git worktree add` (the Manager's core operation),
>    an in-workspace `rm -rf build/*` (the v2026.10.08 delete rule), and a
>    `git push` to `main` were all blocked. A feature-branch push ran in a fresh
>    session but was blocked once the session's context had primed the
>    classifier, so no kind gets a stable completion promise. This is the
>    CROW-1176 stall class, with no honest pre-answer.
> 2. **The flag does not win.** With the user's persisted
>    `approvalMode: "unrestricted"` (Cursor offers to make Run Everything the
>    default), the same `--auto-review` launch comes up as Run Everything. Crow
>    could only label it honestly by writing `~/.cursor/cli-config.json` or
>    `~/.cursor/permissions.json`, which is the global-config brittle-reject.
> 3. **Review clones were already covered.** The concatenated
>    `<clone>/.cursor/permissions.json` `autoRun.allow_instructions` would be
>    attacker-controlled, but the launch-path strip
>    (`shouldStripCursorReviewClone`) removes the whole `.cursor/` dir. That
>    was not the blocker.
>
> **Declined.** `--force --approve-mcps` stays on every kind, and the matrix
> now names it as Run Everything rather than "parity with Claude auto".
> `--yolo` stays unused (it is an alias). Re-check only if a blocked call can
> end as a TUI *denial* instead of an approval card **and** the flag overrides
> a persisted `approvalMode`.
>
> **Amendment (2026-11-11, CROW-1406):** Codex's **Auto-review** approvals
> reviewer passes the two tests Cursor's failed. Read at `rust-v0.166.0` and
> probed in a private tmux server on `codex-cli 0.166.0`:
>
> 1. **A denial is a denial.** The reviewer's refusal goes back to the model
>    as an instruction, and the circuit breaker ends the turn with an
>    interrupt (`.waiting`, CROW-1177). Neither waits on a card. A review only
>    completes on a posted GitHub verdict, so a denial-ended `Stop` can't fake
>    one.
> 2. **The flag wins.** Per-launch `-c approval_policy=on-request -c
>    approvals_reviewer=auto_review -c sandbox_mode=workspace-write` beat a
>    persisted `never` / `user` / `danger-full-access` user config, fresh and on
>    `resume --last`. Only managed requirements outrank it. No global config is
>    written.
> 3. **The sandbox stays.** An approved `require_escalated` command runs
>    outside the sandbox once, which is how `gh pr review` reaches GitHub. The
>    sandbox policy itself never widens.
>
> **Wired for `.review`** when `reviewAutoPermissionMode` is on and Codex is
> ≥ 0.166.0 (`CodexVersionProbe.minimumAutoReviewVersion`, fail-closed). Every
> launch path now strips a Codex review clone's `.codex/`, so a restored
> `[auto_review] policy` can't rewrite the reviewer once someone trusted the
> clone. **The review gap is narrowed, not closed:** folder trust (once per
> clone dir) and, in a trusted clone, "Hooks need review" for Crow's own
> unseeded per-session hooks still need a person. `.job` (`-a never`) and
> `.work` are unchanged.

> **Amendment (2026-11-11, CROW-1426):** Claude Code **≥ 2.1.319** dropped
> auto mode's local-classifier fallback behind an LLM gateway. A call the
> server-side check can't reach is now asked about or denied. For an
> unattended `.job` / `.review` that is a stall or a silently failed
> `git push` / `gh pr review`. A probe on **2.1.322** from inside a
> Crow-launched tmux pane behind the Corveil gateway found the check
> **forwarded**: every assistant turn carries a `serverClassifierRequest` id,
> and every tool call was accepted by the classifier with no ask or deny.
> Crow now exports `CLAUDE_CODE_AUTO_MODE_SERVER=1` on every gateway launch
> line. That keeps the server check on even when the user's shell sets
> `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS`. It is classifier auto mode either
> way, not a bypass. It rides the **launch line only**, never
> `settings.local.json`, so an operator's own `~/.claude/settings.json`
> `=0` (the local classifier, for a gateway that drops the check) still wins.
> **Rejected:** `--dangerously-skip-permissions` / `bypassPermissions`
> (brittle-reject, as in CROW-1176), and writing the var into the user's
> global settings.

> **Amendment (2026-11-11, CROW-1427):** Antigravity's **Auto** agent mode
> (`agy` ≥ 1.3.5) is the same classifier shape as Cursor's Auto-review, and the
> same re-check was run in a private tmux server against `agy` 1.5.5. It
> passes where Cursor did not, so it is **wired** on `.work` (coder-view
> Auto), `.job` and the Manager:
>
> 1. **The selector that works is `--settings`, not `--mode`.** `--mode auto` is
>    applied before sign-in loads and silently falls back to `default` (`cli.log`:
>    `auto mode is unavailable`; `-p`: `not available for this account`). That
>    happens even on an account where `/config` reaches Auto. The session-only
>    `--settings '{"agentMode":"auto"}'` is applied after sign-in and is never
>    saved.
> 2. **The flag wins.** With `"agentMode": "plan"` persisted, the `--settings`
>    launch still came up in Auto. Cursor lost this test.
> 3. **Unattended runs get a denial.** An undecided sandbox-exit review
>    soft-denies under `-p` and the run continues (exit 0). Crow's first `.job`
>    launch is `-p`. An interactive TUI still shows an approval card, which the
>    attended `.work` and Manager can answer. A `-c` job relaunch can wait on
>    one, but the default `request-review` mode cards on every command, and
>    under `-p` it soft-denies every command, `ls` included.
> 4. **The reviewer approved the Manager's out-of-sandbox calls:** the `crow`
>    socket, `gh`, and a sibling `git worktree add`. Hooks fire unchanged.
>
> **`.review` is excluded.** The clone is attacker-controlled, and the
> sandbox-exit reviewer reads the PR's own text. Reviews keep the user's
> configured mode. The `-p` path passes the three tests the CROW-1406 Codex
> amendment above set for `.review`: a denial, not a card; the flag wins; the
> sandbox stays. But Codex's clone keeps a folder-trust gate behind its strip,
> and Antigravity's strip is its only defense, with exhaustiveness still an
> open re-check row. Extending Auto to Antigravity reviews is a separate
> decision.
> `--dangerously-skip-permissions` stays unused.

> **Amendment (2026-11-25, CROW-1523):** Claude Code **2.1.327** changed what
> counts as inside a working directory, and made
> `permissions.blockReadsOutsideWorkingDirectories` ask about (and in auto
> mode deny) more Bash commands. It also announced that an upcoming release
> removes auto mode's local-classifier fallback. Re-checked on **2.1.332** with
> a PTY pass in a private tmux server. Hooks were off, so no Crow session state
> moved. The pass covered a `.job` worktree, a review clone under
> `{devRoot}/crow-reviews/` and the Manager `{devRoot}`:
>
> 1. **Crow's defaults: no new ask or deny.** Read-tool calls on a sibling
>    checkout, `$TMPDIR` and `$HOME` were accepted by the mode itself. In the
>    Manager, the scaffolded bare `Read` allow accepted them. An outside
>    `cat`, a `$TMPDIR` Write and `git -C <sibling>` were classifier or
>    allow-rule accepts.
> 2. **The CROW-1176 prompt is once per host.** The binary shows it only to an
>    interactive auto-mode session whose `~/.claude.json` lacks
>    `hasSeenAutoModeOutsideReadPrompt`. Allowing it sets that flag for every
>    later session. Blocking it denies the call **and persists
>    `blockReadsOutsideWorkingDirectories: true` to `~/.claude/settings.json`**.
>    So one unattended session per host can stall on it, not every session.
>    The first-time dialog wasn't redrawn live (the flag was already set, and
>    a fresh config dir isn't signed in), and Crow doesn't flip the user's
>    global flag to force it. **[Gone in Claude Code 2.1.339, #1673.]**
> 3. **With the block setting on, change 2 is a new stall.** Read-tool calls
>    outside are denied, and Crow's bare `Read` allow doesn't override that.
>    Bash commands that name an outside path (`cat $HOME/…`,
>    `cat $TMPDIR/…`, `git -C <sibling>`) get an ask dialog, even over a
>    `Bash(git:*)` allow rule. With the operator's Claude sandbox on, `gh`
>    can't read `~/.config/gh`. Crow can't pre-answer this honestly. The
>    brittle-reject flags stay rejected, and so does any edit of the user's
>    setting. The scoped follow-up warns when the setting is on
>    ([#1527](https://github.com/corveil/crow/issues/1527)).
> 4. **The fallback removal hasn't shipped** through 2.1.332. The CROW-1426
>    `=0` re-check stays open until it does. 2.1.332 sessions behind Corveil
>    still show server-classifier accepts.
>
> No launch change. `--permission-mode auto` stays the Claude Auto-permission
> path, ⚠️ with the residuals above.
>
> **Amendment (2026-12-02, CROW-1571):** Cursor's CLI was folded into
> **Grok Build 2.0**. `cursor-agent update --channel grok` (or a background
> switch Cursor runs without asking, behind a server-side gate) repoints
> `~/.local/bin/agent`, `grok` and usually `cursor-agent` at Grok's
> `$GROK_HOME/bin/agent-host`. Its live 2.0.7 `--help` lists Grok's flags
> (`--prompt-file`, `--prompt-json`, `--permission-mode`, `--always-approve`)
> and none of Cursor's four markers, so CROW-989's probe already rejects it.
> But the rejection is the generic "failed the identity probe; pin the real
> path" line. That line is wrong advice here: pinning the switched binary skips
> the probe and launches Grok with Cursor's `--approve-mcps`, which it lacks.
> The binary does carry `--trust` and `CURSOR_API_KEY` as strings (docs,
> subcommands), so a later help text could share Cursor's markers.
>
> **Decision: detect, don't emulate.** `CursorAgent.identityVerdict` rejects a
> binary as Grok Build when it links to `agent-host…`, when its `--help` lists
> a Grok-only flag (the `GrokAgent` marker set), or when its `--help` looks like
> Cursor but its `--version` starts with `grok`. Any Grok signal beats the
> Cursor markers. The `--version` check is a backstop for a help text that
> shares Cursor's markers; 2.0.7's top-level help is not such a text. Cursor
> then shows disabled, and the boot log carries a reason
> naming `cursor-agent update --channel cursor`. That reason travels as
> `AgentAvailability.unavailableFailedProbe(reason:)` through a new
> `CodingAgent.identityVerdict` seam, which defaults to the `Bool` probe for
> every other agent. Mapping Run Everything onto Grok's bypass flags was
> rejected as brittle. A switched install reaches Crow as **Grok Build**
> through the `grok` link the switch writes, under `GrokAgent`'s own probe and
> flag choices (CROW-1037). A legacy-channel install
> (`2026.10.22-27dcf5f`) stays Cursor, now at the cost of one extra
> `--version` spawn at boot.
>
> **What is first-party and what isn't.** First-party: the Grok changelog
> (2.0.5, 2026-11-30) and Cursor's own shipped CLI bundle
> (`2026.12.02-5c6ebdc`, `src/agent-host-switch/*`, read statically, not run).
> The bundle shows the symlink layout, the `grok-switch.json` record, the
> background switch and its opt-out file, the switch-back command, and the
> host `--version` format Cursor itself enforces
> (`grok <v> (<hash>) [unified]`). **Live (PR #1577 review):** a switched
> `cursor-agent` that execs `agent-host` 2.0.7 prints
> `grok 2.0.7 (11c359439e88, public 1.0.98) [unified]` for `--version`. Its
> `--help` is as described above, and also lists the flags `GrokLaunchArgs`
> passes (`--always-approve`, `--prompt-file`, `--deny`, `-c`/`--continue`).
> A leftover Cursor CLI `2026.12.01-2cce722` prints a bare stamp and keeps all
> four Cursor markers, so it stays Cursor. **Still open:** whether a Grok
> session launched by `GrokAgent` behaves correctly end to end on a 2.0 host.
> The operator's install was not switched by this PR.
> Every `cursor.com/docs/cli*`, `/docs/hooks`, run-modes and permissions link
> this ADR and the matrix cite now 308-redirects to `docs.grok.com/build/…`.
> They are kept as the record of what was read at the time.

> **Amendment (2026-12-02, CROW-1573):** Grok Build **2.0.5** added Remote
> Control (`/remote`). The changelog doesn't say whether it is per session or
> per machine. Probed on **2.0.7**, the unified feed's latest, from a
> sha256-verified download in a private tmux server: two concurrent TUIs,
> isolated `HOME`/`GROK_HOME`, signed out, nothing paired. It fails the
> per-session test the CROW-1428 Antigravity wiring passed, so it is
> **declined**, the same class as `codex remote-control` (CROW-1001):
>
> 1. **No launch flag.** It is a slash command only. It describes itself as
>    *"Control this machine from your other devices"* and has no session label.
> 2. **The machine is the target.** The `/remote` panel is "This computer",
>    named after the hostname. One Grok window's worker holds the tunnel for
>    the whole machine, and paired controllers use the agent-host daemon's
>    `ListSessions` / `AttachSession` / `CreateSession`. So a phone reaches
>    every Grok session on the box, and Crow's concurrent sessions can't be
>    told apart or scoped.
> 3. **Persisted state in `GROK_HOME`.** A signed-out *turn on* in one window
>    failed. It still wrote `agent-host/remote-control-workspaces.json` naming
>    **both** windows' worktrees. Enrollment, keys, the computer name and the
>    pause switch live there too. A per-session `GROK_HOME` would also cut
>    each session off from the user's login, the MCP mirror, folder trust and
>    `-c` resume.
>
> `crow send` still drives 2.0.7 (`paste-buffer` + Enter submits), so the
> badge stays on the paste path and `GrokLaunchArgs` doesn't change. Typing
> `/remote` into the pane is not a way around this: it is the same
> machine-global toggle. Needs a live check (signed-in login plus paired
> device): whether a phone-steered turn fires `.grok/hooks/crow.json`.
> Re-check if Grok ships a per-process RC flag or setting with a session
> label that writes no enrollment state. Details are in the
> [matrix](../agent-harness-matrix.md#remote-control).

Until now, the *why* behind each gap lived only in scattered code comments —
several of them **pinned to a specific upstream version** ("sync-only as of
v0.139.0"). That makes the reasons easy to lose and, worse, easy to leave stale:
a comment saying "Codex can't do async hooks as of v0.139.0" is a claim with an
expiry date, and nobody re-checks a code comment on a release cadence. This ADR
records the gaps and their rationale as a durable decision, and names the
version-pinned reasons as standing re-check targets.

## Decision

Crow ships non-Claude harnesses at a **lower capability tier on purpose**, and
records the rationale for each gap here (verbatim reasons preserved from source):

1. **Codex review is unsupported.** `OpenAICodexAgent.autoLaunchCommand(.review)`
   returns `nil`: *"Review-on-Codex isn't supported in Phase C — the
   `/crow-review-pr` skill is Claude-only."* Cursor and OpenCode instead get the
   skill body inlined into the prompt (they have no slash-command engine);
   Claude uses the terse `/crow-review-pr <URL>` form. *(Observed at authoring;
   since closed — the `.review` branch now inlines the `/crow-review-pr` skill
   body (like Cursor/OpenCode) and runs `gh pr review` itself to post a real
   verdict, human-gated (#830). Live state: `docs/agent-harness-matrix.md`.)*

2. **Cursor & Codex have no resume.** Both `.job` branches note *"no `--continue`
   equivalent in MVP"* — a restart re-enters a bare TUI rather than replaying the
   prompt. OpenCode's `--continue` re-enters the TUI but carries no history.
   *(Observed at authoring; since closed — Cursor resumes with `--continue`
   (#829) and Codex with `codex resume --last` (#830), and OpenCode's
   run-then-`--continue` shipped in #547. Cursor CLI 2026.08.26's
   `agent persist` is **not** a further resume close: it is TTY-detach via
   a second tmux server and no-ops when `$TMUX` is set, so it stays unwired
   (CROW-1175). Live state: `docs/agent-harness-matrix.md`.)*

3. **Remote control is Claude-native; every other harness is faked.** Claude has
   real `--rc --name` flags. Cursor, Codex, OpenCode, Grok, Antigravity and Muse set
   `supportsRemoteControl = true` with **no RC flag** — remote driving is
   `crow send` into the interactive TUI (the `send` RPC handler in
   `EngineTerminalRPCHandlers.swift` → `TerminalRouter.send`), agent-agnostic, not a
   per-launch flag.

   *Codex was `false` here until CROW-1001, on the recorded reason "Codex doesn't
   do remote control" / "its TUI isn't stdin-drivable the way `crow send` fakes
   RC for the others." Both halves were wrong: `crow send` is a tmux
   `paste-buffer`, not stdin, and Codex's composer accepts it (verified live on
   `codex-cli 0.141.0`). Since `TerminalRouter.send` never consulted the flag,
   Codex sessions were already drivable and only the badge disagreed. Native
   `codex remote-control` remains unwired for reasons unrelated to the flag —
   see the [harness matrix](../agent-harness-matrix.md#remote-control). Cursor
   `agent persist` is the same class of documented reject (CROW-1175): it is
   Cursor's own tmux wrapper, not Crow's drive path, and wiring it would
   change non-Crow `agent` usage if it ever became the default launch.*

   *Antigravity is no longer faked (CROW-1428). `agy` 1.2.6 added a
   session-scoped `--remote-control`. Crow appends it to interactive launches
   behind a shell-time `AGY_ADC_AUTH` guard, because ADC sign-in makes the flag
   exit 2. It passes the honesty test that Codex's daemon fails: one
   connection per process, torn down with it, and `crow send` still drives the
   same TUI. The machine-global `agy remote-control start` OS service stays
   unwired, the same reject class as `codex app-server daemon`. Live state:
   the [harness matrix](../agent-harness-matrix.md#remote-control).*

   *Grok Build 2.0's `/remote` (2.0.5+, probed on 2.0.7) is declined on the
   same grounds (CROW-1573). It has no launch flag and makes the whole
   computer the target: one window holds the tunnel for every Grok session on
   the machine, and enrollment state persists in `GROK_HOME`. Grok stays on
   the paste path, which still drives 2.0.7.*

4. **Codex hooks were sync-only.** `CodexHookConfigWriter.asyncEvents` was
   empty: *"Codex's hook runtime is sync-only as of v0.139.0 — declaring
   `async = true` causes the entry to be silently skipped on startup, which
   breaks Crow's session-state detection."* **Closed by CROW-999** — Codex
   `0.148.0` honors `async` for every event but `SessionEnd` (which it
   downgrades rather than skips, and which Crow doesn't register). The gap is
   now a **version gate** rather than a capability gap: `CodexVersionProbe`
   reads `codex --version` once at boot, and `asyncEvents` (`PostToolUse`) is
   emitted only at `>= 0.148.0`. Below the pin the original reason still
   applies verbatim, so the gate is fail-closed and rejects pre-releases of
   `0.148.0` — async landed at `alpha.9`, so an earlier alpha of that release
   would still skip the hooks. `PreToolUse` stays sync deliberately, matching
   Claude, so it is accepted ahead of the `PermissionRequest` that follows it
   (#903). CROW-1177 registers Codex's `Interrupt` hook **sync** and maps it
   to `.waiting` rather than `.done`, so CROW-1065's "PostToolUse is the only
   async event" proof still holds.

5. **Auto-permission is Claude + OpenCode only.** Claude emits
   `--permission-mode auto`; OpenCode runtime-probes `opencode --help` for the
   TUI `--auto` flag (no fallback) and `opencode run --help` for the headless
   auto-approve flag (`--auto`, else `--dangerously-skip-permissions`), applying
   them to `.job` sessions with auto-permission only. Cursor and Codex accept and
   ignore the `autoPermissionMode` argument.

6. **MCP is Claude-only.** Claude's prompt fetches Jira via the `jira` MCP
   server (`jira_get_issue`); its MCP config lives in `~/.claude.json`. The other
   three shipped without an MCP bridge — Cursor, Codex, and OpenCode all emitted
   the same `acli jira workitem view <key>` fallback line. The gap is MCP, not
   Jira ticket-fetch: every harness can still fetch the ticket via `acli`.
   *(Observed at authoring; since closed — Cursor bridges `jira` into
   `~/.cursor/mcp.json` (#829), Codex mirrors `~/.claude.json` into `config.toml`
   (#830), OpenCode mirrors it into `opencode.json`
   ([CROW-831](https://github.com/corveil/crow/issues/831)), Grok mirrors it
   into `~/.grok/config.toml` ([CROW-1205](https://github.com/corveil/crow/issues/1205)),
   Antigravity mirrors it into `~/.gemini/config/mcp_config.json`
   ([CROW-1207](https://github.com/corveil/crow/issues/1207)),
   and Muse mirrors it into `~/.config/muse/settings.json`
   ([CROW-1209](https://github.com/corveil/crow/issues/1209)).
   Live state:
   `docs/agent-harness-matrix.md`.)*

7. **Non-Claude hooks are global-scope, session resolved by `cwd`.** Only Claude
   writes a per-worktree config keyed by `--session <UUID>`. Cursor
   (`~/.cursor/hooks.json`), Codex (`~/.codex/hooks.json` + `config.toml`
   `notify`), and OpenCode (global JS plugin `crow-hooks.js`) all omit
   `--session` and let the server resolve the session by matching `cwd` against
   registered worktree paths. *(Observed at authoring; since closed for Cursor
   (#829), Codex ([CROW-1060](https://github.com/corveil/crow/issues/1060) —
   per-worktree `.codex/hooks.json`, `notify` bridge retired), and OpenCode
   ([CROW-831](https://github.com/corveil/crow/issues/831) — per-worktree
   `.opencode/plugins/crow-hooks.js` with `--session <UUID>` baked in; the
   host-global plugin is a self-suppressing fallback). The live per-harness
   hook-scope state is `docs/agent-harness-matrix.md`.)*

   *Codex correction (2026-12-10, [#1669](https://github.com/corveil/crow/issues/1669)):
   since [openai/codex#21969](https://github.com/openai/codex/pull/21969), Codex
   in a linked git worktree reads the main clone's `.codex/hooks.json`, not the
   worktree's. Crow's `.work` and `.job` sessions are linked worktrees, so the
   Codex closure above doesn't hold there and those sessions get no hook-driven
   state. Recorded, not fixed: the terminal tier is frozen
   ([above](#terminal-tier-frozen-2026-12-10)).*

8. **Capability availability is gated on binary registration.** A harness whose
   `findBinary()` misses is registered as *known-but-unavailable* (surfaced-but-
   disabled in the pickers since #879 — see ADR 0014's *Superseded behavior*
   blockquote) and kept out of the launchable `agents` map, so *all* of its
   capabilities remain unavailable — a handoff to it still throws
   `agentNotRegistered`. Claude is always registered and available. Gating is
   uneven across surfaces, though: session
   *creation* (`EngineRouter.swift` new-session) takes `requestedAgentKind ??
   agentKind(for: .work)` with **no** registry check, so a session can be created
   with an unregistered kind and `launchAgent` then silently no-ops on the
   registry lookup. The two Manager-creation surfaces also differ: the **web**
   `create-manager` (`EngineRouter.swift`) validates against the registry (CROW-593
   security gate, falling back to the configured default), but the **daemon's**
   `create-manager` (`LifecycleRPCHandlers.swift`) passes the requested kind straight through —
   and there the launch degrades differently again, `managerCommand` falling back
   to `AgentRegistry.defaultAgent` rather than no-op'ing. Closing these
   asymmetries is a code follow-up ([#834](https://github.com/corveil/crow/issues/834)),
   not a doc change.

These gaps are **phased parity, not permanent tiers.** Comments mark the phase
that will close them (Cursor/Codex/OpenCode launchers are written but
"not wired into the auto-launch path yet"; Phase D adds harness-flavored
`crow-workspace` skills). Nothing here is a decision to *never* reach parity.

## Consequences

- Users get a **consistent core loop on every harness** (launch → observe state
  → handoff) while advanced affordances (review, MCP, native RC, per-session
  hook scope) remain Claude-first. The [matrix](../agent-harness-matrix.md) is
  the single place that says which is which.
- **Version-pinned reasons are re-check targets, not settled facts.** Each pin
  must be re-verified when the harness ships a new release; a stale pin is a bug.
  **Since the 2026-12-10 freeze ([above](#terminal-tier-frozen-2026-12-10)),
  that applies to pins on the SDK path. Terminal-only pins stay as the record
  of their last check.** These pins are the explicit **seed for a follow-up
  capability audit** — the
  audit walks each row and confirms (or retires) the reason. **That audit is now
  recorded in [`agent-harness-gap-audit.md`](../agent-harness-gap-audit.md)
  ([#828](https://github.com/corveil/crow/issues/828)):** of the eight gaps above,
  five have gained an upstream flag (resume, auto-permission, MCP, Codex review,
  per-project hook scope) with closure tickets
  [#829](https://github.com/corveil/crow/issues/829)–[#831](https://github.com/corveil/crow/issues/831);
  Codex async hooks (gap 4) closed on the 2026-08-13 re-check and shipped behind
  a version gate in [CROW-999](https://github.com/corveil/crow/issues/999); gap
  3's Codex clause was **retired as incorrect** rather than closed by an upstream
  bump ([CROW-1001](https://github.com/corveil/crow/issues/1001) — see the
  2026-08-13 amendment, and note that an upstream-only re-probe could not have
  caught it). Cursor `agent persist` (2026.08.26) was the same kind of
  re-check and **declined** rather than wired ([CROW-1175](https://github.com/corveil/crow/issues/1175) —
  TTY-detach via a second tmux server; no-ops when `$TMUX` is set). Claude
  `--permission-prompts none` (2.1.259) was the same kind of re-check of
  CROW-1176's stall and **declined** ([CROW-1215](https://github.com/corveil/crow/issues/1215) —
  print-mode / `-p` only; Crow launches the interactive TUI). Cursor
  `--auto-review` was the same kind of re-check and **declined**
  ([CROW-1345](https://github.com/corveil/crow/issues/1345) — a classifier block
  ends in a TUI approval card, not a denial, and a persisted Run Everything
  `approvalMode` overrides the flag). Antigravity Auto mode was the same kind
  of re-check and was **wired**
  ([CROW-1427](https://github.com/corveil/crow/issues/1427) — `--settings`
  beats a persisted mode, `-p` denies instead of stalling, `.review`
  excluded). The canonical
  row-set lives in the matrix's
  [Version-pinned reasons — re-check targets](../agent-harness-matrix.md#version-pinned-reasons--re-check-targets)
  table (kept in one place so the two docs can't go stale asymmetrically);
  today it covers the Codex async-hook **minimum** (**≥ 0.148.0**), the
  `codex_hooks`→`hooks`
  rename (**v0.139.0+**), the `ClaudeHooksEngine` reuse (**codex 0.123.0**),
  Claude's recap subagent (**≥ 2.1.108**), Claude's extra-workdir auto-mode
  Read prompt (**2.1.257–2.1.338**, CROW-1176 — auto could stall, once per
  host; removed in 2.1.339, #1673; no silent bypass;
  `--permission-prompts none` declined CROW-1215; with
  `blockReadsOutsideWorkingDirectories` on, outside-path Bash asks ≥ 2.1.327,
  CROW-1523), Claude's gateway auto-mode
  server check (**≥ 2.1.319**, CROW-1426 — no local fallback; Corveil forwards
  it; gateway launch lines pin `CLAUDE_CODE_AUTO_MODE_SERVER=1`; `=0` re-check
  pending the announced fallback removal, last checked 2.1.332 in CROW-1523),
  Cursor `--auto-review`
  (documented run mode; declined CROW-1345 — approval-card stall, loses to a
  persisted Run Everything), Antigravity Auto mode (`agy` ≥ 1.3.5 via
  `--settings`, not `--mode`; wired CROW-1427),
  OpenCode's `session.status` done
  signal (**opencode 1.18.5**, CROW-1000 — replaces the formerly unpinned
  `session.idle` question), OpenCode 2's background-subagent done gate
  (**opencode ≥ 2.3.0**, CROW-1464 — a root's execution ending is not `.done`
  while a subagent runs; gated on the experimental `experimental.idle` hook
  with a stable-event fallback; re-checked at **2.4.1**, CROW-1522: the
  `video` kind holds too, automation run children don't, and automations
  are off for `.job`/`.review`: the per-project plugin removes the `automation` tools, CROW-1526), and the one still-unpinned empirical timing
  (Cursor async). Codex's async *timing* is **resolved** (CROW-1065): the
  stable `0.148.0` shipped (2026-08-18), and the timing is safe *by
  construction* — `PostToolUse` is the only async event and touches only a
  persistence-excluded, reader-less field, so no ordering against the sync
  `Stop` is observable on the card — tracked inside its pinned row rather than
  as a separate one.

- The gating rule (8) means a partially-installed environment produces a smaller,
  correct picker rather than broken entries — but "why can't I hand off to X?"
  is answered by binary presence, which is easy to miss.

## Alternatives considered

- **Block non-Claude harnesses until they reach parity.** Rejected — the core
  loop works on all four today; withholding them helps no one and the gaps are
  clearly labeled.
- **Leave the rationale in code comments only** (status quo before this ADR).
  Rejected — version-pinned claims rot silently and there was no single index of
  what's missing or why.
- **Fake the missing capabilities** (e.g. emit `--auto` for Codex regardless).
  Rejected — a flag the harness silently drops (or that breaks state detection,
  as an `async` hook does on a pre-0.148 Codex) is worse than an honest gap.
  Gap 4's closure keeps that rule rather than relaxing it: `async` is emitted
  only once a probe confirms the installed Codex honors it.
- **A `Set<Capability>` per agent** (mirroring 0005's `TaskCapability`).
  Considered — the current design encodes capabilities as typed protocol members
  instead, which the compiler checks. A capability set may still be worth adding
  if the number of "is X supported?" branches grows; deferred.

## References

- Issue: [#827](https://github.com/corveil/crow/issues/827); terminal tier freeze: [#1690](https://github.com/corveil/crow/issues/1690) (direction [#1612](https://github.com/corveil/crow/issues/1612); corrections [#1669](https://github.com/corveil/crow/issues/1669), [#1673](https://github.com/corveil/crow/issues/1673)); Cursor → Grok Build channel detection: [#1571](https://github.com/corveil/crow/issues/1571); persist re-check: [#1175](https://github.com/corveil/crow/issues/1175); `--permission-prompts none` re-check: [#1215](https://github.com/corveil/crow/issues/1215); Cursor `--auto-review` re-check: [#1345](https://github.com/corveil/crow/issues/1345); Antigravity Auto mode re-check: [#1427](https://github.com/corveil/crow/issues/1427)
- Related ADRs: [0014](./0014-pluggable-coding-agent-adapter.md) (the adapter),
  [0004](./0004-manager-auto-permission-mode.md) (`--permission-mode auto`),
  [0011](./0011-agent-handoff-preserves-session-not-chat.md) (handoff),
  [0035](./0035-sdk-runtime-for-claude-sessions.md) (the SDK runtime and its
  contract, which new gap tickets are judged against)
- Code:
  - `Packages/CrowCodex/Sources/CrowCodex/{OpenAICodexAgent,CodexHookConfigWriter,CodexSignalSource}.swift`
  - `Packages/CrowCursor/Sources/CrowCursor/{CursorAgent,CursorHookConfigWriter,CursorSignalSource}.swift`
  - `Packages/CrowOpenCode/Sources/CrowOpenCode/{OpenCodeAgent,OpenCodeLaunchArgs,OpenCodeHookConfigWriter}.swift`
  - `Packages/CrowClaude/Sources/CrowClaude/{ClaudeLauncher,ClaudeHookConfigWriter,ClaudeHookSignalSource}.swift`
  - `Packages/CrowEngine/Sources/CrowEngine/SessionService.swift` (`buildReviewPrompt`, `launchAgent`)
- Reference: [Coding-agent harness capability matrix](../agent-harness-matrix.md)
