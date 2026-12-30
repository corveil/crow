# 0019 — MCP is a third client, not a mirror of the RPC surface

- **Status:** Accepted. Amended by CROW-1465 (OAuth). Amendment CROW-1491 (`todos:write`) proposed, awaiting approval by @dhilgaertner. Amendment CROW-1561 (session writes) accepted: @dhilgaertner's approval of #1566 adopted every recommendation in it; `sessions:prompt` is implemented by CROW-1562, `sessions:spawn` by CROW-1563, and decision 4(b) (`explore_todo` and `ticket_todo` under `sessions:spawn`, no `todos:dispatch` scope) by #1496. Amendment crow#1623 (approvals and interrupts on SDK sessions under `sessions:prompt`) proposed, awaiting approval. Amendment crow#1792 (multi-line `send_prompt` text) proposed, awaiting approval. Amendment crow#1823 (`spawn_child` under `sessions:spawn`) proposed, awaiting approval. Amendment "the merge setting over MCP" (`set_merge_setting` under a new `sessions:merge`) proposed, awaiting approval. Since crow#1988 ([ADR 0048](./0048-one-new-box-and-one-path-for-ticket-links.md)), `start_work` types nothing into the primary Manager: `crowd` sets the session up. Its opt-out on the primary still applies.
- **Date:** 2026-08-13
- **Deciders:** @dhilgaertner

## Context

Crow's control plane is JSON-RPC, reachable two ways: the `crow` CLI over a 0600
Unix socket ([ADR 0002](./0002-unix-socket-cli-architecture.md)) and the web client
over `/rpc` ([ADR 0009](./0009-crowd-sole-authority-clients-only.md)). Both are
first-party clients we ship.

Two consumers arrived that are neither. Cowork runs on the same machine as `crowd`
and wants to answer questions about the board. A Grok bot runs somewhere else
entirely and wants the same. Neither has a Crow-launched agent session to drive the
CLI from, and neither speaks Crow's dialect of JSON-RPC — they speak MCP.

The obvious implementation is a thin adapter: enumerate `CommandRouter.methodNames`
and emit one MCP tool per RPC method. That is wrong three times over.

**It blows the context.** There are ~101 methods. A tool list that large costs
thousands of tokens on every `tools/list` and pushes the model toward the wrong tool
by sheer surface area — the question "what needs attention?" has no single RPC
answer, so the model would have to discover the `list-sessions` /
`list-sessions-live` join itself, every time.

**It leaks what `/rpc` already refuses.** `RPCWebSocketHandler.localOnlyDenial` keeps
`gateway-*`, `web-password-*`, `run-setup`, `hook-event`, and the host-app launches
away from remote peers. A 1:1 adapter would re-expose all of them unless it grew a
second, parallel denial list — and two lists that must agree are a list that will
eventually disagree.

**It makes every future RPC a public API.** Under a 1:1 rule, adding a handler
silently adds a Grok-reachable tool. The failure is invisible: nothing breaks, the
surface just quietly widens.

There is also a decision to reconcile. **CROW-528** established that Crow
*provisions* no MCP of its own — the user configures `mcpServers` in `~/.claude.json`
and Crow only mirrors that into Codex, Cursor and OpenCode. Serving MCP looks like a
reversal and is not one; the two are opposite directions on the same wire.

## Decision

**MCP is a third client with a task-shaped surface, generated from an allowlist the
`ParityLedger` gates. It is read-only.**

*Amended by CROW-1491:* read-only by default, with writes only under named write
scopes. The one write today is `add_todo` under `todos:write`. See
[the amendment below](#amendment-mcp-writes-under-named-write-scopes-crow-1491).

Four parts:

**1. A closed tool catalog, not a projection.** `MCPToolCatalog` (in `CrowIPC`)
declares six tools over five read methods. Tools are shaped to questions, not to
handlers — `list_stuck_sessions` joins `list-sessions` and `list-sessions-live`,
which are disjoint payloads that neither answer alone, and `list_tickets` drops the
unbounded issue `body`. There is no passthrough tool, so an RPC method cannot be
named from the wire.

**2. The ledger decides what may be exported.** `ParityLedger.RPCEntry` gains
`mcp: MCPExposure`, defaulting to `.none`. A new RPC is therefore *not* exported
unless someone types `mcp: .read(scope:)` on its row — the ledger diff is the review
surface, exactly as [ADR 0016](./0016-cli-control-plane-parity.md) intends for CLI
coverage. `MCPLedgerExportTests` fails the build when a tool reads an unflagged
method, when a flagged method has no tool, when an exported method is a write, or
when an exported method is local-only.

**3. Two transports, two trust models.** `crow mcp serve` bridges stdio to the Unix
socket with no token: a caller who can run it can already run every `crow` verb, so a
token would gate nothing. `POST /mcp` requires a scoped bearer token that expires by
default. The endpoint is exempt from `WebAuthMiddleware` and authenticates itself,
which is *stricter* than the middleware — that gate trusts any request from the
machine itself, while `/mcp` never has a tokenless path.

*Amended by CROW-1465:* `POST /mcp` also accepts OAuth access tokens, a third
credential path for clients that cannot send a fixed header. See
[the amendment below](#amendment-oauth-for-claude-connectors-crow-1465).

**4. Dual-era protocol.** Revision `2026-07-28` replaced the `initialize` handshake
with per-request metadata and a mandatory `server/discover`. It is weeks old;
shipping clients still open with the handshake. The spec blesses serving both on one
endpoint, and we do, deciding per request. Clients need to know nothing.

### Relationship to CROW-528

CROW-528 is about **Crow writing MCP config into coding agents** — it decided Crow
provisions nothing and merely mirrors the user's own `~/.claude.json`. This ADR is
about **`crowd` answering MCP requests**. Crow as MCP *client-config author* versus
Crow as MCP *server*: opposite directions, no conflict. CROW-528's rule stands
unchanged, and nothing here writes to any harness's config.

## Consequences

**Easier.** "What can a Grok bot reach?" is a grep of `MCPToolCatalog`, and the
answer cannot drift from the ledger without failing a test that runs in the Linux PR
lane. The model gets six well-named tools instead of a hundred, and the one question
operators actually ask — what needs a human — has a tool that answers it directly
instead of requiring a join the model has to rediscover.

**Harder.** Every new tool is hand-written: a schema, a shaping function, a ledger
flag, and a scope decision. That is more work than a projection would be, and it is
the work we want done deliberately. Growing the surface to writes is a bigger step
still, because `exportedMethodsAreReadOnly` fails the build until someone changes the
test — which is the point at which a human decides. (CROW-1491 is that decision for
one write; the test became `exportedWritesCarryWriteScopes` plus a pinned write set.)

**Lived with.** The MCP layer lives in `CrowIPC`, so **`CrowIPC` now depends on
`CrowCore`** (for `MCPScope` and `MCPTokenRecord`, which `ParityLedger` and
`AppConfig` need and therefore cannot leave). That inverts nothing — `CrowCore` has
no dependencies at all, so the graph stays acyclic — but it does mean the wire
package is no longer a leaf. The alternative was putting `JSONValue` in `CrowCore`,
a much larger refactor of a type ~100 files touch.

Placement is also what makes the gate run: `CrowIPC` and `CrowCore` are both in
`ci.yml`'s `LINUX_PACKAGES`, while `CrowDaemon` is Darwin-only and its tests do not
run on PRs ([ADR 0007](./0007-linux-ci-swift.md)). Only Hummingbird route wiring and
the SHA-256 stayed in the daemon.

**A second mirror to keep honest.** `ParityLedger.localOnlyRPCMethods` restates the
unconditional cases of `RPCWebSocketHandler.localOnlyDenial` so the export gate can
assert disjointness from `CrowCore`. A mirror that can drift is worse than none, so
`LocalOnlyRPCGateTests` pins the two in both directions. This is the same split
ADR 0016 already makes for the RPC ledger: the authoritative check beside the truth,
a mirror where CI can see it.

**Token hashing diverges from the web password, deliberately.** `WebAuthConfig` uses
PBKDF2 at 210,000 iterations because it protects a low-entropy human password.
An MCP token is 32 CSPRNG bytes we generate, so guessing is 2²⁵⁶ regardless of KDF —
and it is verified on *every request* rather than once per login, where 210,000
iterations would be a self-inflicted denial of service. SHA-256, constant-time
compared, no salt. Same reasoning as a GitHub personal access token. This will look
like an inconsistency to anyone reading the two files side by side; it is not.

## Amendment: OAuth for Claude connectors (CROW-1465)

**Context.** Claude's custom connectors (claude.ai, Claude Desktop and the mobile
apps) call MCP servers from Anthropic's cloud and authenticate with OAuth as the MCP
authorization spec describes it, or not at all. They cannot send
`Authorization: Bearer crow_mcp_…`, so no Claude connector could reach `/mcp`.

**Decision.** Crow is its own OAuth 2.1 authorization server for `/mcp`. That is a
third credential path beside stdio (locality) and minted tokens:

- **Discovery.** A `401` from `/mcp` carries `resource_metadata` (RFC 9728), and
  Crow serves protected-resource metadata and authorization-server metadata
  (RFC 8414). Every URL is derived from `X-Forwarded-Host` / `-Proto`, trusted only
  from a loopback peer, the same assumption `WebAuthGuard` makes.
- **Registration.** Dynamic registration (RFC 7591) registers public clients only:
  `token_endpoint_auth_method: none`, `https` or loopback redirect URIs. Fresh
  registrations live in memory until approved, so an unauthenticated caller can
  never grow `config.json`. Client ID Metadata Documents are not supported, because
  they would have the daemon fetch an arbitrary URL on an unauthenticated request.
- **Consent is the gate, and it requires the web password.** Once the OAuth paths
  are public, consent is the only check between a stranger and a token.
  `WebAuthMiddleware` trusts any request from the machine itself, so a consent that
  leaned on it could be approved there without a password. The consent POST therefore always verifies the web
  password, from loopback too, and with none configured it refuses and issues
  nothing. It has its own rate limit, separate from `/login`'s, so a stranger
  hammering the public consent page cannot lock the operator out of the web UI.
- **Tokens.** Authorization code with mandatory PKCE `S256`. Codes are single-use,
  expire after five minutes, and a replay revokes the grant they produced. Access
  tokens are ordinary `MCPTokenRecord`s with a one-hour expiry and a `grantID`, so
  `MCPRoutes` validates them with the code it already had, and they reach only
  `MCPToolCatalog`. Refresh tokens are SHA-256-hashed on the grant
  (`AppConfig.mcpOAuthGrants`) and rotate on every use.
- **Management.** No verb creates a grant; approving one is a browser action that
  shows which client is being approved. `crow mcp token list` and Settings → Web
  access list grants, and `crow mcp token revoke` removes a grant with all of its
  access tokens. These stay local-only.

**Not changed.** The tool catalog, the scopes, and `exportedMethodsAreReadOnly`.
OAuth is another way to *hold* a read-only token, not a way to widen one. Write
tools over MCP remain a separate decision.

**Consequence.** Publishing `/mcp` is the operator's step. The documented setup
funnels only `/mcp`, the `.well-known` metadata paths and the three `/oauth/`
endpoints, each as an exact-path mount, on a dedicated port. Funnel is enabled per
port, so funneling the web UI's port would make the whole UI public.

## Amendment: MCP writes under named write scopes (CROW-1491)

**Status of this amendment:** proposed. It takes effect when @dhilgaertner approves
it on the pull request that introduces it; that pull request does not auto-merge.

**Context.** The Scratch list ([ADR 0026](./0026-native-pre-ticket-idea-list.md)) is
where the operator drops ideas to triage later. With a Claude connector on `/mcp`,
the natural thing to say from a phone is "add that to Scratch", and the read-only
surface cannot do it. The RPC that would, `todo-add`, already exists and is what
`crow todo add` calls.

**Decision.** MCP may write, but only under a **named write scope**, and only for
methods a human has approved one at a time. The first and only write is capture:

- **`todos:write`** is a new `MCPScope`, and `MCPScope.isWrite` marks it. It grants
  one tool, `add_todo`, which calls `todo-add` and nothing else. The tool builds the
  params from a fixed set of keys (`text`, `note`, `tags`, `priority`, `workspace`,
  `agent_kind`); it never forwards `from_session`, so a remote caller cannot borrow
  a Manager's workspace or agent.
- **The ledger says it.** `ParityLedger.MCPExposure` gains `.write(scope:)`, and
  `todo-add` is ledgered `mcp: .write(scope: .todosWrite)`.
- **The gate becomes a rule, not a ban.** `exportedMethodsAreReadOnly` is replaced
  by `exportedWritesCarryWriteScopes`: an `isWrite` row must be exported as
  `.write(scope:)` at a write scope, and a read as `.read(scope:)` at a read scope.
  `toolScopeMatchesWriteness` holds the same line per tool, and
  `exportedWritesArePinned` snapshots the write set (`todo-add`) and the write
  scopes (`todos:write`) on their own, so a second write is an edit to that test —
  still the point at which a human decides.
- **Consent never pre-ticks a write scope**, even when the client asks for one. The
  page lists write scopes under their own "Allow it to change" heading and no longer
  calls the access read-only. `scopes_supported` advertises `todos:write`.
- **`crow mcp serve` keeps all scopes by default**, `todos:write` included: a caller
  who can run it can already run `crow todo add`.

**Why capture is the safe first write.** The worst a holder of `todos:write` can do
is add junk items, which the operator drops from the board. It cannot edit, drop or
park an item, cannot send a prompt, and cannot start a session. Text, note and tag
counts are capped at the MCP layer so a misbehaving client cannot bloat `store.json`
one item at a time. An item names its workspace and agent, but those are inert until
the operator chooses to explore, ticket or work it.

**Still out.** *Dispatch* — `todo-explore` and `todo-ticket` (and `todo-work`,
`todo-talk`) — opens a Manager with full dev-root permissions and hands it a brief
built from the item's text. Over the public `/mcp` + OAuth path that would let any
token holder inject a prompt into an agent that can run anything. It needs its own
scope (for example `todos:dispatch`) and its own amendment. Editing, parking and
dropping items over MCP wait until capture has seen use. No other write scope is
defined.
(CROW-1561 decides it; see
[the amendment below](#amendment-session-writes-over-mcp-crow-1561).)

## Amendment: session writes over MCP (CROW-1561)

**Status of this amendment:** accepted. @dhilgaertner approved it on #1566, and that
approval adopted every recommendation below. Each numbered decision still gives the
options, the recommendation and the reason. CROW-1562 implements `sessions:prompt`
and the shared guards; #1563 (`sessions:spawn`) and #1564 (`sessions:status`) build
on them, and #1496 implements decision 4(b).

**Context.** With a Claude connector on `/mcp`, the operator can read the board from
a phone. What they asked for next is to act on it: "send commands to sessions, like
orchestrating activities". The RPCs that would do that already exist, and all of
them are writes the CROW-1491 gate keeps out:

| RPC | What it does | Where |
| --- | --- | --- |
| `send` | Types text into any terminal of a session, by `terminal_id` | `EngineTerminalRPCHandlers.swift:374` |
| `answer-question` | Answers a Claude `AskUserQuestion`: option indices plus a capped free-text `other`, falling back to sending the answers as a message | `EngineChatRPCHandlers.swift:91` |
| `create-manager` | Starts an extra Manager at the dev root, optionally with a first prompt passed as argv | `LifecycleRPCHandlers.swift:28` |
| `work-on-issue` | Types `/crow-workspace <url>` into the **primary** Manager | `BoardRPCHandlers.swift:93` |
| `start-review` | Clones a PR and starts a review session on it | `BoardRPCHandlers.swift:164` |
| `set-status` | Sets a session's status in the store | `SessionRPCHandlers.swift:415` |
| `mark-in-review` | Moves the ticket to In Review on the provider's board, then the session | `LifecycleRPCHandlers.swift:108` |

All seven are ledgered `.write` (`ParityLedger.swift:188, 213, 254, 281, 296, 298,
299`), and none is in `localOnlyRPCMethods` (`ParityLedger.swift:151`), so the
existing gate already lets each one be exported once a human approves a scope for
it. `MCPLedgerExportTests.exportedWritesArePinned` pins the write set to
`["todo-add"]` and the write scopes to `[.todosWrite]`. This amendment is the
approval that test asks for, one decision at a time.

**The threat, concretely.** Over the public `/mcp` + OAuth path, a holder of a
token that can prompt or spawn reaches an agent running with dev-root permissions.
That agent can read every repo under the dev root and the credentials in it, push to
any remote the operator can push to, and run any shell command. One prompt is
enough. In Claude Code, text that starts with `!` can enter bash mode, which runs
a shell command without the model deciding anything, and text that starts with `/`
invokes a slash command or skill. The
holder is whoever has the access or refresh token: the client the operator approved,
the cloud it runs in, or anyone who lifts the token from either. The guards below
mostly limit *how much* and *how invisibly* a holder can act. None of them stops the
first malicious prompt from a valid token. What stops that is who gets the scope:
consent that never pre-ticks it, the web password consent already requires, expiry,
and revocation.

### 1. Whether MCP may write to sessions, and over which credentials

**Options.**

- **(a) All three credential paths:** stdio, minted tokens and OAuth grants, each
  only with the scope named or ticked.
- **(b) stdio and minted tokens only.** OAuth grants cannot carry a session write
  scope.
- **(c) stdio only.** No session write leaves the machine.
- **(d) None.** The amendment is declined and the CROW-1491 "Still out" stands.

**Recommendation: (a), with two conditions.** A minted token that carries
`sessions:prompt` or `sessions:spawn` must expire: `crow mcp token mint --no-expiry`
refuses those scopes. And `crow mcp serve` does **not** serve `sessions:prompt` or
`sessions:spawn` by default (decision 2).

**Why.** The request came from the operator's Claude connector, which can only use
OAuth, so (b) and (c) decline the request rather than shape it. OAuth already gates
issuance on the web password at consent (CROW-1465). The refresh token rolls forward
30 days on each use (`MCPOAuth.refreshTokenLifetime`), so a grant in regular use
never lapses on its own; revoking it with `crow mcp token revoke` is the lever, and
that stays local-only. A minted token is a string the operator pastes into another
service, so it gets the expiry the OAuth path already has.

### 2. Scopes

Three new `MCPScope` cases. Each is a write scope (`isWrite`). None implies another
or is implied by `sessions:read`, and the consent page never ticks any of them for
you, as CROW-1491 already does for every write scope.

| Scope | Tools | Over | What a holder reaches |
| --- | --- | --- | --- |
| `sessions:prompt` | `send_prompt`, `answer_question` | `send`, `answer-question` | Text into an agent that is already running |
| `sessions:spawn` | `create_manager`, `start_work`, `start_review` | `create-manager`, `work-on-issue`, `start-review` | A new agent with dev-root permissions, briefed by the caller |
| `sessions:status` | `set_session_status` | `set-status`, `mark-in-review` | Board state. No agent runs. |

**Options.** (a) the three scopes above; (b) one `sessions:write` scope covering all
of them; (c) two, folding `sessions:status` into `sessions:prompt`.

**Recommendation: (a).**

**Why.** A grant should name the risk the operator is accepting. Prompting a running
agent and starting a new one reach the same permissions, but the second also creates
a session the operator didn't start, on a ticket or PR the caller picks. Some
clients should be able to steer existing work without starting more of it.
`sessions:status` is a different risk class: no agent runs and no text reaches one,
the same class as capture. It is still its own scope so that a grant meant for
tidying the board, such as a bot that parks stale sessions, never also lets the bot
prompt one. Folding it into a prompt-bearing scope would force anyone who wants the
safe write to accept the dangerous one.

**It is not quite "board state only".** Two side effects the implementation and the
consent text must state:

- `completed` and `archived` are the input to the retention reaper
  (`SessionCompletionController.sessionsEligibleForCleanup`): after
  `cleanup.retentionHours`, an unlocked session in either status is deleted. Setting
  one of them over MCP schedules that deletion.
- `mark-in-review` moves the ticket on GitHub, GitLab or Jira as well, so the write
  is seen outside Crow.

**Recommendation for v1:** `set_session_status` accepts `active`, `paused` and
`inReview`, and refuses Manager sessions. `completed` and `archived` wait for their
own decision, because a remotely scheduled deletion is the one outcome on this scope
that cannot be undone. `mark-in-review` is allowed, because the operator would make
the same board move by hand and can reverse it.

**Tool shape, as `add_todo` does it.** Each tool builds the RPC params from a fixed
set of keys and never forwards the rest. The keys, as proposed:

| Tool | Accepts | Forwards to the RPC |
| --- | --- | --- |
| `send_prompt` | `session_id`, `text` | The marked text to the session's agent terminal (resolved by the tool), with `send`'s escape rewrite **and** its launch preparation skipped: either a `send` flag that bypasses `AgentLaunch.prepareAgentLaunchText` as well as the escape rewrite, or delivery under `TerminalRouter.deliver`. `raw: true` alone is not enough; it skips only the rewrite (`EngineTerminalRPCHandlers.swift:386-388`, launch prep at `440-448`) |
| `answer_question` | `session_id`, `tool_id`, `answers` (`selected`, `other`) | `answer-question`, as given |
| `create_manager` | `name`, `workspace`, `agent_kind`, `prompt` | `create-manager`, as given, never `from_session` |
| `start_work` | `url`, `explore` | `work-on-issue` with the **canonical** URL 3g rebuilds, never the caller's string. `explore` switches the typed line to `/crow-workspace --explore <url>` (`RPCHandlerSupport.swift:51-55`) |
| `start_review` | `url` | `start-review` |
| `set_session_status` | `session_id`, `status`, `move_ticket` | `set-status`; or `mark-in-review` when `status` is `inReview` and `move_ticket` is true |

`create_manager` never forwarding `from_session` matches `add_todo`: a remote caller
cannot borrow a Manager's workspace tag. The batch variants (`batch-work-on-issues`,
`batch-start-review`) are not exported.

**How `create-manager` delivers the prompt today**, so the guards below are written
against the real path. The handler writes the prompt to the explore brief file and
passes that file's contents to the agent as argv, shell-quoted with `printf %q`
(`LifecycleRPCHandlers.swift:69-74`, `ShellLaunchArgs.swift:62-69`); it is never
pasted. Every new extra Manager has a workspace tag (the handler throws rather than
create an untagged one), and a resolved tag puts `ManagerWorkspaceBrief` in front of
the caller's prompt, so the caller's text is the follow-up after a `---` line, not the
start of the argv (`ManagerWorkspaceBrief.swift:60-63`). An extra Manager requested at
the dev root runs in `{devRoot}/.crow/managers/<uuid>/` (`ManagerIdentity.resolvedCwd`),
and Claude gets `--add-dir {devRoot}` to see the real tree. So the threat holds as
stated: the spawned agent has the dev root's permissions, whatever its cwd.

**What `send_prompt` must do that `send` doesn't.** `send` was built for the local
CLI, and four of its behaviors would defeat the guards in decision 3:

- **Escape rewriting.** Unless `raw: true`, `send` turns the two characters `\` `n`
  into a real newline, and `\` `t` into a tab (`EngineTerminalRPCHandlers.swift:382-388`,
  pinned by `SendDeliveryTests.cliSendRewritesLiteralEscapes`). A control-character
  check on the MCP argument never sees them. `send_prompt` always passes `raw: true`,
  and also rejects the literal `\n` and `\t` sequences, so a later change to the
  default cannot reopen the hole. *(Dropped by the crow#1792 amendment below.)*
- **Delivery to a shell.** `TmuxInput.sendText` (`TmuxInput.swift:28-84`) bracket-pastes
  only when the pane's application has turned on bracketed paste. A shell that hasn't
  gets the bare text, and a trailing newline becomes Enter. The managed terminal *is*
  a shell once the agent has exited; `crow send "claude --continue"` is the documented
  recovery (`EngineTerminalRPCHandlers.swift:407-409`). On that pane, a line that
  starts `[via MCP: …]` still runs whatever follows `;`, `|` or `&&`. So `send_prompt`
  refuses unless Crow's agent state shows the agent running in that pane. v1 also
  rejects embedded newlines and other control characters: the tool appends the one
  Enter itself, so a pane that turns back into a shell between the check and the
  paste gets one line, not several. Multi-line prompts wait until delivery can confirm
  a bracketed paste. *(Widened by the crow#1792 amendment below: newlines and tabs are
  now allowed.)*
- **Launch rewriting.** `send` treats text that launches the agent's binary as an
  agent launch, whatever `raw` says. `commandLaunchesToken` matches the binary after `;`, `&&`, `||`, `|`
  or `/` (`AgentLaunch.swift:99-102`). A match writes hook config, and for Claude with
  a telemetry port it rewrites the payload to `export … && <text>`
  (`AgentLaunch.swift:67-76`), so the delivered text no longer starts with the 3b
  prefix. `send_prompt` skips launch detection entirely: MCP text is never a launch.
- **Any terminal.** `send` addresses any terminal by id, and a session's other
  terminals are plain shells. `send_prompt` takes a session id and resolves the
  agent terminal itself.

**stdio defaults.** CROW-1491 had `crow mcp serve` serve every scope, because its
caller can already run `crow todo add`. The same argument holds for capability: the
caller of `crow mcp serve` can already run `crow send` and `crow create-manager`. But
a stdio client is an LLM application, and it may be reading untrusted content (mail,
web pages) when it decides to call a tool. **Recommendation:** `crow mcp serve` serves
`sessions:status` by default, and serves `sessions:prompt` and `sessions:spawn` only
when they are named with `--scope`. The default decides what a casually configured
client gets, and naming a scope costs one flag.

### 3. Guards for `sessions:prompt` and `sessions:spawn`

Each guard is a separate decision. For each one: which part of the threat it limits,
and the recommendation.

**3a. Log every MCP-originated write with the grant that made it.** *Limits:*
invisibility after the fact. It doesn't stop anything; it answers "who sent that?".
*Options:* the `crowd` log; a new audit record in the store; the session's links.
**Recommendation:** a `crowd.log` line for every call, with the token or grant id,
its label, the token prefix, the tool, the target session, and the text's length and
SHA-256. The text itself is not logged: it is already in the agent's transcript
(see 3b). No store record in v1: `crowd.log` rotates at 5 MB, but the transcript is
the durable per-session record, and an audit list in `store.json` grows a
whole-store rewrite for every prompt. Not links either: they are URLs the UI renders
as clickable chips, and a prompt isn't one. Revisit a store-backed audit list if the
operator wants one in Settings → Web access beside the grant.

**3b. Mark the text as remote.** Caller text reaches the agent behind a fixed
prefix, `[via MCP: <label>] `. *Limits:* the agent and the operator can't tell remote
text from the operator's own. Where the text is pasted into a running agent, it also
neutralizes the `!` and `/` leaders, because the delivered text never starts with
them. That holds only on the delivery path decision 2 requires of `send_prompt`
(`raw: true`, agent pane only, no launch rewriting). Where the marking goes, per tool:

- `send_prompt`: the start of the pasted text.
- `answer_question`, picker path: the start of the free-text `other`. Option indices
  carry no text and can't be marked; 3a covers them.
- `answer_question`, fallback path: the start of the **whole** composed message.
  When the picker can't be driven, `AskUserQuestionDriver` dismisses it and pastes
  `AskUserQuestionPicker.fallbackMessage`: one `Header: <option labels>, <other>`
  line per question, where the header (or the question text, if the header is blank)
  is whatever the session's agent wrote (`AskUserQuestionPicker.swift:478-484`,
  `AskUserQuestionDriver.swift:146-149`). Marking only `other` would leave the
  message starting with agent-chosen text. `cleanedOther` already turns control
  characters in `other` into spaces (`AskUserQuestionPicker.swift:450-457`), so the
  hole is the composed message, not a newline inside `other`. The alternative is for
  the MCP path to fail instead of falling back; marking keeps the tool working when
  the picker misbehaves, so it is the recommendation.
- `create_manager`: the start of the caller's follow-up after the `---` line. The
  argv starts with Crow's workspace brief, so there is no leader to neutralize here;
  the marking is for attribution.
- `start_work` and `start_review` carry no caller text: `start_work` types a fixed
  `/crow-workspace [--explore] <url>` line, and `start_review` types nothing. 3g
  covers what their URLs can point at.

*Caveats, stated so nobody over-trusts it:* the marking is a label, not an
authentication. Anyone typing locally can forge it, and it says nothing about whether
the text is benign. For an OAuth grant, the `<label>` would be the client's
`client_name`, which the client chose itself (`MCPOAuthGrant.clientName`), so it is
sanitized (no control characters or brackets) and capped (32 characters), with the
grant's short id after it. **Recommendation:** adopt.

**3c. Rate limits per grant.** *Limits:* the blast radius of a leaked token, or of a
client stuck in a loop: how many agents it can start and how many prompts it can
send before the operator notices. It does not limit the first prompt.
**Recommendation:** adopt, in memory, reset when `crowd` restarts, counted over a
wall-clock window. The bucket is the **credential the operator approved**, not the
token that arrived: an OAuth grant's id for every access token issued under it, and
the minted token's id for a minted token. An OAuth refresh appends a new access-token
record each time (`MCPOAuthStore.swift:279-292`), and the grant stays alive on a
30-day rolling refresh, so a bucket keyed by access token would start over at every
refresh and turn "per grant" into "per hour-long token". stdio is not limited: its
caller can run `crow send` directly, so a limit there would gate nothing. Starting
values: `sessions:spawn` 3 calls per hour per grant;
`sessions:prompt` 30 per hour per grant and 6 per minute per target session. Over the
limit, the tool returns an error that names the limit, so a client can tell it apart
from a failure. `sessions:status` needs none.

**3d. A per-session opt-out.** The ticket proposed "a session that is `locked`
can't be prompted over MCP". `Session.locked` exists (`Session.swift:59`, set by
`set-locked`), but it means something else: it exempts a session from the retention
reaper. Reusing it would mean that locking a job session to keep it would also
silently block it from MCP, and that a session couldn't be both kept and promptable.
**Recommendation:** a new per-session setting, **not** `locked`. Working name:
`mcpWritesBlocked`. It defaults to false. Set to true, it makes every MCP write
that would type into that session refuse: `send_prompt`, `answer_question` and
`set_session_status` on the session itself, and `start_work` when the flag is set on
the **primary** Manager, because `start_work` types its `/crow-workspace` line into
the primary (`BoardRPCHandlers.swift:106-111`). Without that last rule the flag
would not keep remote text out of the one session 3e is protecting. The same goes for
`explore_todo` and `ticket_todo` (decision 4) when the item's Manager is already
alive: they type a one-line pointer into that Manager, so they refuse when the flag
is set on it. It is settable
from the web UI and the CLI over the local socket only: no MCP scope may change it,
or a `sessions:status` grant could unblock a session for a `sessions:prompt` grant.
*Limits:* which running agents a valid token can type into. It is the operator's way
to keep a sensitive session out of reach without revoking the grant.

**3e. Whether `send_prompt` may target the primary Manager.** **Recommendation: no.**
`send_prompt` refuses the session `00000000-0000-0000-0000-000000000000`, and allows
extra Managers and work sessions. *Why, honestly:* this is not a privilege boundary,
since an extra Manager runs at the dev root with the same permissions. It is about
interference. The primary is the shared Manager that the operator, `work-on-issue`
and auto-respond all type into, so remote text landing in the middle of one of its
turns derails work the operator is watching. `create_manager` gives remote
orchestration a fresh Manager with its own context and sidebar row instead.
`start_work` still types into the primary, as `work-on-issue` always has, but only a
fixed-shape `/crow-workspace [--explore] <url>` line, under three conditions:

- **The agent must be in the pane.** The same check decision 2 requires of
  `send_prompt`. When the primary's agent has exited, its pane is a shell, and the
  line is a shell command: `workspaceLaunchCommand` interpolates the URL followed by
  a newline (`RPCHandlerSupport.swift:51-55`), and `isSafeIssueURL` rejects only
  whitespace and control characters (`RPCHandlerSupport.swift:39-42`). A URL such as
  `https://github.com/acme/widgets/issues/1?;id` passes both, and on a shell runs
  `id` after `/crow-workspace` fails.
- **The URL is the canonical one 3g rebuilds**, so nothing the caller typed after
  the path (userinfo, query, fragment) or inside it reaches the pane. The agent-pane
  check alone is a check at one moment; the canonical URL is what keeps the line
  harmless if the agent exits between the check and the paste.
- **It honors the primary's 3d opt-out.** The opt-out decides *whether* the line is
  typed; the two conditions above decide *what* is typed.

**3f. A Crow-side confirmation before a spawned agent runs** (raised in #1496).
*Limits:* every spawn, completely, at the cost of a tap. **Recommendation: not in
v1.** The operator is usually the one on the other end of the connector, so a
confirmation in Crow's web UI would be a second step on the same phone for every
spawn. Consent with the web password already decides who holds the scope. Revisit if
a grant is ever misused.

**3g. Limit what `start_work` and `start_review` will open.** `work-on-issue` checks
only that the URL is a well-formed http(s) URL. The page at that URL becomes the
spawned Manager's brief, so a caller who can pick the URL can pick the instructions.
`start_review` runs in a review clone, which Crow already treats as untrusted
content, so it is the least dangerous spawn. But `start-review` doesn't even check
the URL's shape: `Session.parseReviewPR` accepts any slash-separated string that
ends in an integer (`Session.swift:364-370`), and the clone runs `gh repo clone` on
the `owner/repo` it extracts. *Limits:* prompt injection through a page the caller
controls, and clones of repositories the operator never chose. **Recommendation:**
adopt. Both tools accept only issue and PR URLs on hosts and repositories that a
configured workspace already tracks, and refuse anything else. They then **rebuild**
the URL from the parts they validated (scheme, host, owner and repo or project key,
and an integer number), for example `https://github.com/<owner>/<repo>/issues/<n>`,
and pass only that to the RPC. Checking the caller's string and then forwarding it is
not enough: a host-and-path allowlist still accepts
`https://github.com/acme/widgets/issues/1?;id`. The check lives in the tools: neither
RPC supplies it.

### 4. How #1496 (`todos:dispatch`) relates

The four dispatch RPCs are registered together (`TodoRPCHandlers.swift:125-155`) but
take three different paths (see also the lane comment, `RPCLanePolicy.swift:214-220`):

- **`todo-explore` and `todo-ticket`** build a brief from the item
  (`TodoRPCHandlers.swift:230`) and open a new Manager with it. That Manager has
  dev-root permissions. When the item's Manager is already alive, they rewrite its
  brief file and type a one-line pointer to it into that existing session instead
  (`TodoRPCHandlers.swift:239-252`).
- **`todo-work`** types `/crow-workspace <linked URL>` into the **primary** Manager
  (`TodoRPCHandlers.swift:411-415`). It is `start_work` on the item's linked ticket.
- **`todo-talk`** pastes caller-supplied `text` into the item's linked Manager
  (`TodoRPCHandlers.swift:432-436`). The caller chooses that text at call time. It is
  `send_prompt` to that Manager.

**Options.** (a) Keep a separate `todos:dispatch` scope that adopts the same guards.
(b) Fold dispatch into `sessions:spawn`: `explore_todo` and `ticket_todo` become
`sessions:spawn` tools, and `todos:dispatch` is never defined.

**Recommendation: (b), for explore and ticket only.** `explore_todo` and
`ticket_todo` take the `sessions:spawn` guards. On the live-Manager path they also
take the guards of a write into an existing session: the 3d opt-out on that Manager,
and decision 2's agent-pane check before the pointer is typed. **`todo-work` and
`todo-talk` stay unexported.** Their MCP equivalents are already `start_work` and
`send_prompt`. If a later ticket exports them anyway, each goes under the scope and
guards of the path it uses: `todo-work` under `sessions:spawn` with `start_work`'s
canonical URL and agent-pane check, and `todo-talk` under `sessions:prompt` with all
of `send_prompt`'s delivery rules. They are never a spawn shortcut that skips
those rules.

**Why, including what (b) gives up.** For explore and ticket, dispatch-only is a
real, narrower grant. They build the brief from an item already on the board, so a
holder of `todos:dispatch` without `todos:write` cannot choose the brief's text; it
can only start work the board already holds. (That is not true of `todo-talk`,
whose text the caller chooses, which is one more reason it stays out.) Option (a) keeps that line, and
under (b) a client that only needs "explore this item" must hold `sessions:spawn`,
which also lets it `create_manager` with any text. The case for (b) anyway: the line
holds only while no remote client can write items, and the client this amendment is
for, the operator's Claude connector, holds `todos:write` precisely so it can
capture. A grant with both is `create_manager` with a prompt in two calls (write an
item, then explore it), so for that grant a separate `todos:dispatch` checkbox would
draw a line that isn't there. One "can start agents" scope says what such a grant
can do. If the approver expects dispatch-only clients, such as a bot that may only
start work already triaged onto the board, (a) is the better choice. Folding also settles
#1496's open question about quoting the item text: the item text is caller-supplied
prompt text like any other, so it gets the 3b marking, and dispatch calls count
against the 3c spawn limit. #1496's implementation stays its own ticket, and its
tools are still each a pinned-set edit.

**Implemented by #1496, as (b).** `explore_todo` and `ticket_todo` are
`sessions:spawn` tools over `todo-explore` and `todo-ticket`, ledgered
`mcp: .write(scope: .sessionsSpawn)`; `todos:dispatch` is not defined. They take only
the item id, and crowd's MCP mode ignores the one-launch `workspace` and `agent_kind`
overrides, so the item's own workspace and agent decide. They count against the 3c
spawn budget and write a 3a audit line with the item's text hashed. The brief shows
the item's text, note and tags behind the 3b marker. On the live-Manager path crowd refuses
before writing or stamping anything when the item's Manager is the primary (3e), has
the 3d opt-out set, or fails decision 2's agent-pane check (`allowWaiting: false`),
and checks again next to the paste, which goes through a delivery that throws when
tmux doesn't take the line; a refusal after the brief file is rewritten puts the
previous brief back. `todo-work` and `todo-talk` stay unexported.

### What changes when this is approved

Nothing, by itself. Each tool is still a ledger row (`mcp: .write(scope:)`), an edit
to `exportedWritesArePinned`'s write set and write-scope set naming this amendment,
and a consent-page entry under "Allow it to change". Those land in #1562, #1563 and
#1564 (epic #1558), each as decided here.

**Still out.** Admin surfaces (config, settings, workspaces, gateways, tokens) stay
unexported. So do deleting a session, setting `completed` or `archived` (see
decision 2), the batch spawn variants, `todo-work` and `todo-talk` (decision 4),
sending to the primary Manager, and changing a session's MCP opt-out over MCP.

## Amendment: approvals and interrupts on SDK sessions (crow#1623)

**Status of this amendment:** proposed, awaiting approval. crow#1623 implements option
(a) below, as its ticket specifies; this records what that widens.

**What it adds.** Two tools under `sessions:prompt`, for sessions on the SDK runtime
(`agent_runtime: sdk`) only:

| Tool | Over | What a holder reaches |
| --- | --- | --- |
| `approve_request` | `approve` | Accept, decline or cancel one tool call the agent asked to run |
| `interrupt_session` | `interrupt` | Stop the agent's running turn |

`send_prompt` and `answer_question` also reach SDK sessions, through the session's
runner instead of its pane, with the same guards.

**What widens.** Until now `sessions:prompt` reached text into a running agent and
the answer to a question it asked. A terminal session's permission prompt stays with
the operator: `send_prompt` still refuses an agent that waits on one (decision 2's
agent-pane check, `allowWaiting: false`), and `approve_request` refuses terminal
sessions. On an SDK session the approval is data, so a holder can now accept the
call itself. With `send_prompt`, a client can both instruct an SDK session's agent
and approve the tool calls that follow, which removes the operator's per-call gate for
that session. Every existing `sessions:prompt` grant gets this when the release
ships; nothing asks for consent again.

**Bounds.** One call at a time: `accept-for-session` ("always allow") is refused over
MCP, so a grant can't widen the agent's permissions for the rest of the session. There
is no force stop over MCP. Both tools refuse the primary Manager (3e), completed and
archived sessions, a session with the 3d opt-out and a terminal session.
`approve_request` also refuses a detached runner; `interrupt_session` on an agent with
no running turn does nothing and says `idle`. They share `sessions:prompt`'s rate limits (3c), a decline's message carries
the 3b marker, and every call writes a 3a audit line, refused or applied.

**Options.** (a) both tools under `sessions:prompt`; (b) a new write scope for
`approve_request` alone (say `sessions:approve`), with `interrupt_session` staying in
`sessions:prompt`, since stopping a turn grants nothing; (c) (b), and `answer_question`
moves to the new scope too.

**As implemented: (a).** Decision 2's reason for separate scopes, "a grant should
name the risk the operator is accepting", argues for (b): approving a tool call is a
different risk from typing into an agent. Moving to (b) later touches only a new
`MCPScope` case, `approve`'s ledger row, the consent page and
`exportedWritesArePinned`'s scope set; the guards and the RPCs stay as they are.

## Amendment: multi-line `send_prompt` text (crow#1792)

**Status of this amendment:** proposed, awaiting approval.

**What changes.** Decision 2 limited `send_prompt` to one line with no control
characters, and also refused the literal `\n` and `\t` sequences. Callers had to
flatten steps, lists and code snippets into a single line. `MCPPromptText` now allows
`\n` and `\t`; `\r\n` is normalized to `\n` and newlines at either end are dropped
(`MCPPromptText.normalized`, applied by the tool layer and again by crowd). Every
other control character is still refused, ESC above all: `ESC [ 201 ~` would end the
bracketed paste early and turn the rest of the text into keystrokes. A bare `\r` is
refused as Enter. The literal `\n`/`\t` ban goes. The MCP path never rewrites escapes,
and if a later change made it rewrite them, the result would be a newline or a tab,
which the check now allows anyway. `approve_request`'s decline `message` follows the
same rules.

**Why the one-line rule could go.** Its reason was the race between the agent-pane
check and the paste: a pane that turned back into a shell would get one line, not
several. But one line already runs whatever follows `;`, `|` or `&&` in that shell
(the "Delivery to a shell" bullet says so), so the rule never closed the hole. The
agent-in-pane check right before the paste is the guard, and it is unchanged. On a live
agent the text goes in as one bracketed paste (`TmuxInput.sendText`, `paste-buffer -p`),
where a newline is text in the composer, and only the Enter Crow sends after the
paste submits it. tmux has no format that reports whether a pane turned bracketed
paste on, so "until delivery can confirm a bracketed paste" can't be met literally.
Agent TUIs turn it on, and `crow send` has relied on that for multi-line pastes since
#1437. An SDK session gets the text as one message.

## Amendment: retrying a stuck auto-merge over MCP (CROW-1793)

**Status of this amendment:** proposed, awaiting approval. CROW-1793 implements option
(a) below; this records what that widens.

**What it adds.** One tool under `sessions:status`:

| Tool | Over | What a holder reaches |
| --- | --- | --- |
| `retry_auto_merge` | `retry-auto-merge` | The auto-merge watcher's latches on one session's PR, cleared, and an immediate re-evaluation of that PR |

The watcher latches a PR it gave up on, in memory, until `crowd` restarts.
`list_stuck_sessions` reports it as `auto_merge_stuck`, but once the blocker was
fixed, nothing short of a restart or a hand merge moved it. `crow retry-auto-merge` is
the CLI path (ADR 0016) for the same RPC.

**What widens.** Until now `sessions:status` changed only Crow's board and, with
`move_ticket`, a ticket's column. `retry_auto_merge` can end in a merge, which can't
be undone: the re-evaluation may enable GitHub auto-merge, update the branch from its
base, or, for a repo that forbids auto-merge, have Crow merge the PR itself. Every
existing `sessions:status` grant gets this when the release ships; nothing asks for
consent again. The consent text now says so.

**Bounds.** The call merges only what the watcher would have merged had it not
latched. It takes a session id and nothing else, so no argument loosens a gate. The
PR must still carry `crow:merge`, which a person put there, and the retry reads the
label as the host reports it and never adds it. Every gate (authorship trailer, open,
non-draft, not conflicting, no requested changes, and for a direct merge `CLEAN`,
`MERGEABLE`, checks passing and the review gate) runs again on a fresh fetch. It
refuses Managers, review sessions, sessions without a PR, sessions with the 3d
opt-out, and a PR Crow is mid-attempt on, and writes a 3a audit line either way. Like
the rest of `sessions:status`, it has no rate limit: each call costs one targeted PR
fetch, and a repeated retry on a PR that hasn't changed lands on the same verdict.

**Options.** (a) under `sessions:status`; (b) a new write scope for it (say
`sessions:merge`); (c) not over MCP, CLI only.

**As implemented: (a).** The risk the operator accepts is the label's, not the
caller's: a retry carries out a merge request a person already made, under the same
checks, so it sits with the board writes rather than with prompting or spawning. (b)
would name the irreversible outcome on the consent page, and moving to it later
touches only a new `MCPScope` case, `retry-auto-merge`'s ledger row, the consent page
and `exportedWritesArePinned`. (c) leaves the ticket's case (an MCP client that found
the stuck PR can't act on it) unsolved.

## Amendment: child sessions over MCP (crow#1823)

**Status of this amendment:** proposed, awaiting approval. crow#1823 implements
option (a) below, at first behind the `threads.children` trial flag (kept, and removed with
crow#1986, so the tool is now always on); this records what that widens.

**What it adds.** One tool under `sessions:spawn`:

| Tool | Accepts | Over | What a holder reaches |
| --- | --- | --- | --- |
| `spawn_child` | `task` with `repo`, or `pr_url`; optional `workspace`, `name`, `base_branch`, `parent_session_id` | `spawn-child` | A new Claude Code work session on the SDK runtime, in a new worktree or one taken over from its parent, briefed by the caller's task or owning an open PR |

Crow's automation follows one PR per session, so a session that needs a second PR
hands it to a ticketless child ([ADR 0039](./0039-a-thread-needs-no-ticket.md) rule 6).
`crow spawn-child` is the CLI path (ADR 0016) for the same RPC.

**What widens.** Every earlier spawn tool starts a session that hangs off nothing the
caller picks: a Manager, a `/crow-workspace` session, a review. `spawn_child` starts
one under a parent the caller may name, and the parent shapes it:

- **Model and effort** come from the parent when it runs Claude Code.
- **Permission mode** is the work sessions' default, but `auto` only when the parent
  is itself in `auto`, and `plan` otherwise. A grant reaches an `auto` agent only by
  naming a parent the operator already put in `auto`; it raises no session's mode.
- **Takeover.** With `pr_url`, when the PR's branch is checked out in one of the
  parent's worktrees other than its primary, the child takes that worktree over: the
  row moves to the child, the files stay. The answer's `warning` says the parent
  should stop working there, but over MCP the answer goes to the caller, not to the
  parent's agent, so a running parent isn't told. The parent's 3d opt-out is how the
  operator keeps a session's worktrees out of a grant's reach.
- **The parent's cap.** A parent has `defaults.maxLiveChildren` live children (5),
  counting only those `spawn-child` started.
  Children a grant starts count against it, so they can leave the parent's own agent
  refused until one finishes. 3c bounds how fast a grant can fill it.
- A token or OAuth caller that names no parent starts a top-level ticketless session.
  `crow mcp serve`'s caller defaults to the Crow session it runs in (crow#1820).

**Guards.** The same as the other spawn tools:

- **3a.** One audit line per call, refused or not: the new session, the task's length
  and SHA-256, the rebuilt URL and the parent.
- **3b.** `task` is checked as `create_manager`'s prompt is, and the child's first
  message starts with the `[via MCP: <label> <id>] ` marker. The marker stays out of
  the worktree's slug and branch.
- **3c.** The shared budget of 3 starts an hour per grant.
- **3d.** The named parent's `mcpWritesBlocked` refuses the spawn.
- **3g.** `pr_url` must be a GitHub pull request in a repository a workspace tracks,
  and is rebuilt from its parts. crowd then requires the PR to be open, not from a
  fork, and held as a `pr` link by no other live session. The link stores the URL
  GitHub gives the PR.
- **Decision 2's credential rules** are unchanged: never ticked for you, a minted
  token must expire, and `crow mcp serve` serves the scope only when named.
- **3e doesn't apply.** Nothing is typed into a pane. The child gets its first
  message as the SDK runtime's prompt.

The tool is listed whenever the grant holds `sessions:spawn`:
`MCPToolCatalog.tools(for:)` filters by scope alone and reads no config.

**Options.** (a) under `sessions:spawn`; (b) a new write scope for it (say
`sessions:children`); (c) not over MCP, CLI only.

**As implemented: (a).** The risk the operator accepts is the one `sessions:spawn`
names: a new agent with dev-root permissions, briefed by the caller, on a repository
or PR the caller picks within what the workspaces track. It is bounded by the same
budget. (b) would let a grant start children without being able to start Managers.
Moving to it later touches a new `MCPScope` case, `spawn-child`'s ledger row, the
consent page and `exportedWritesArePinned`. (c) would leave a remote orchestrator
that holds `sessions:spawn` unable to keep one PR per session.

## Amendment: the merge setting over MCP

**Status of this amendment:** proposed, awaiting approval. The pull request that adds this
section implements option (a) below.

**What it adds.** One tool under a new write scope, `sessions:merge`:

| Tool | Over | What a holder reaches |
| --- | --- | --- |
| `set_merge_setting` | `set-autonomy` | Ship, Ask me or Hold on one session's PR, which is also the answer to its `merge_ask` |

The operator told an agent outside Crow "ship it when it's ready". It could see the
approved PR and the `merge_ask`, and could do nothing: a person had to open Crow and click.

**What widens.** Until now a person's Ship came first, and MCP could at most retry it
(CROW-1793). With this, a holder can make that choice, so a wrong or tricked caller can
get a PR merged that nobody wanted merged yet. A merge can't be undone.

**Bounds.** Ship asks Crow to merge once the PR passes. Every gate of the auto-merge
watcher and the merge train still runs, the approval of the head commit among them, and no
argument loosens one. `pr_url` pins the call to a PR, so a session that has moved on to
another is refused. The guards of decision 3 that fit:

- **3a.** One audit line per call, with the setting, the one before it and the PR.
- **3c.** `sessions:prompt`'s limits: 30 an hour per grant, 6 a minute into one session.
- **3d.** The session's `mcpWritesBlocked` refuses it.
- **Decision 2's credential rules:** never ticked for you, a minted token must expire, and
  `crow mcp serve` serves the scope only when named.
- A session still can't loosen its own setting (crow#1817). Over stdio the caller is the
  session `crow mcp serve` runs in, as the transport gives it, never an argument.
- The primary Manager, reviews and closed sessions are refused. Another Manager passes only
  with a PR linked (crow#2089).

3b and 3e don't apply: the call carries no text of the caller's.

**Options.** (a) a new scope, `sessions:merge`; (b) under `sessions:status`; (c) not over
MCP.

**As implemented: (a).** CROW-1793 put its retry under `sessions:status` because the retry
carries out a choice a person already made. This makes the choice. Under (b) every existing
`sessions:status` grant would gain it at the release, with nobody asked again, and a grant
meant for tidying the board could merge. `retry_auto_merge` stays where it is.

## Alternatives considered

**One MCP tool per RPC method.** Mechanical, always current, no catalog to maintain.
Rejected for the three reasons under *Context* — chiefly that it makes every future
handler a public API by default, with an invisible failure mode.

**An off-the-shelf Swift MCP SDK.** None is a declared dependency today, and the
protocol surface we need is small: six methods, no SSE, no sampling, no resources.
Vendoring an SDK to gain `tools/list` would add a dependency to the daemon and still
leave the dual-era decision, the auth, and the catalog to write. Reconsider if the
server ever needs streaming or elicitation.

**Modern-only (`2026-07-28`).** Cleanest code — stateless, no handshake, one path.
Rejected because the revision is two weeks old and the clients this exists for
almost certainly still send `initialize`, which would fail with no fall-forward
mechanism for them to recover from.

**Reusing `JSONRPCRequest` / `JSONRPCResponse` for MCP.** They are a narrow subset:
`id` is a non-optional `Int`, results are always dictionaries, errors carry no
`data`, and notifications have no representation. MCP needs all four. Widening the
shared types would touch every RPC path to serve one client; a separate envelope
that converts inward at one point is smaller and safer.

**Gating MCP behind the web password instead of tokens.** One credential, already
built. Rejected because it is all-or-nothing (no scopes, no expiry, no revoking one
client), because the cookie is a browser affordance a bot would have to emulate, and
because it would make every MCP client depend on a web password: without one, remote
web requests are refused.

## References

- Ticket: [corveil/crow#1004](https://github.com/corveil/crow/issues/1004); amendments
  [#1465](https://github.com/corveil/crow/issues/1465) (OAuth),
  [#1491](https://github.com/corveil/crow/issues/1491) (`todos:write`) and
  [#1561](https://github.com/corveil/crow/issues/1561) (session writes, accepted;
  `sessions:prompt` implemented by [#1562](https://github.com/corveil/crow/issues/1562),
  `sessions:status` by [#1564](https://github.com/corveil/crow/issues/1564),
  `sessions:spawn` by [#1563](https://github.com/corveil/crow/issues/1563), decision 4(b)
  by [#1496](https://github.com/corveil/crow/issues/1496)), and
  [#1793](https://github.com/corveil/crow/issues/1793) (`retry_auto_merge`, proposed) and
  [#1823](https://github.com/corveil/crow/issues/1823) (`spawn_child`, proposed). The merge
  setting's amendment (proposed) has no ticket; its pull request has the case for it
- Related ADRs: [0002](./0002-unix-socket-cli-architecture.md) (the Unix socket and
  its trust model), [0007](./0007-linux-ci-swift.md) (why the export gate lives in
  `CrowIPC`), [0009](./0009-crowd-sole-authority-clients-only.md) (crowd is the sole
  authority; MCP is a client like any other),
  [0016](./0016-cli-control-plane-parity.md) (the ledger this extends)
- Code: `Packages/CrowIPC/Sources/CrowIPC/MCP/`,
  `Packages/CrowCore/Sources/CrowCore/Models/MCPToken.swift`,
  `Packages/CrowCore/Sources/CrowCore/Parity/ParityLedger.swift`,
  `Packages/CrowDaemon/Sources/CrowDaemon/MCPRoutes.swift`,
  `Packages/CrowCLI/Sources/CrowCLILib/Commands/MCPCommands.swift`
- Docs: [`docs/mcp.md`](../mcp.md)
