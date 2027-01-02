# The SDK runtime

A work session, PR review, scheduled job's run or Manager on Claude Code, Codex or OpenCode, or a work session on Grok Build or Antigravity, can run its agent on Crow's **SDK runtime** instead of in a tmux terminal. Crow drives your own installed Claude Code through the Claude Agent SDK, your own Codex through `codex app-server`, your own OpenCode through `opencode serve`, your own Grok Build through `grok agent stdio`, or your own Antigravity through `agy acp`, in a runner process that outlives `crowd`, and shows the session in its own view: a live timeline, approvals and questions you answer with buttons, Stop that works, and a status you can trust. The terminal runtime stays the default, and nothing about it changes.

The SDK runtime is **experimental and off by default**. You turn it on for this Crow, then each session runs on one runtime or the other, and you can move a Claude Code or Codex session between them without losing its conversation. The design is [ADR 0035](adr/0035-sdk-runtime-for-claude-sessions.md).

- [What it is](#what-it-is)
- [Requirements](#requirements)
- [Turn it on](#turn-it-on)
- [Sign-in](#sign-in)
- [Start a session](#start-a-session)
- [Codex](#codex)
- [OpenCode](#opencode)
- [Grok Build](#grok-build)
- [Antigravity](#antigravity)
- [Reviews](#reviews)
- [The SDK view](#the-sdk-view)
- [The Inbox](#the-inbox)
- [Drive it from the CLI](#drive-it-from-the-cli)
- [Scheduled jobs](#scheduled-jobs)
- [Switch back and forth](#switch-back-and-forth)
- [Managers](#managers)
- [Parked sessions](#parked-sessions)
- [crowd restarts and runner crashes](#crowd-restarts-and-runner-crashes)
- [Where data lives](#where-data-lives)
- [Troubleshooting](#troubleshooting)
- [Not in v1](#not-in-v1)
- [Check it works](#check-it-works)

## What it is

- **Claude Code, Codex, OpenCode, Grok Build and Antigravity.** This release runs work sessions, PR reviews ([Reviews](#reviews)), [scheduled job runs](#scheduled-jobs) and [Managers](#managers) on Claude Code, and the same four on Codex ([Codex](#codex); reviews, jobs and Managers since [crow#1875](https://github.com/corveil/crow/issues/1875)) where the host check says Codex starts, and on [OpenCode](#opencode) where it says OpenCode starts (work sessions since [crow#2037](https://github.com/corveil/crow/issues/2037), the rest since [crow#2039](https://github.com/corveil/crow/issues/2039)). [Grok Build](#grok-build) runs work sessions only ([crow#2042](https://github.com/corveil/crow/issues/2042)), where it says Grok Build starts, and so does [Antigravity](#antigravity) ([crow#2044](https://github.com/corveil/crow/issues/2044)). Every other agent runs in a terminal.
- **No tmux window for the agent.** `crowd` starts one detached runner per SDK session (`node agent-runner.mjs`). The runner runs your `claude` through the Agent SDK and reports what happens as typed events. The session's Shell tabs are still tmux terminals.
- **Events, not screen scraping.** `crowd` stores the runner's events in a SQLite event store and folds them into the session's state: its turns, its tool calls, the requests it waits on and its status. The web UI renders those events. Hooks still fire for SDK sessions, but they no longer decide the session's status.
- **One conversation, one owner.** Claude Code's JSONL transcript stays the conversation's record, as it is for a terminal session. Only one runtime runs a conversation at a time, so two Claude Code processes never write one transcript.
- **Separate from the Chat view.** The [Chat view](web-chat-view.md) (`crow ui set --chat-view`) shows a terminal session's transcript as messages. The SDK runtime is a different feature with its own flag and its own view. Turning one on does nothing to the other.

## Requirements

- **Node 18.14.0 or newer** on the machine that runs `crowd`. Crow doesn't ship Node. `crowd` uses `CROW_AGENT_SDK_NODE` if it is set in its environment, otherwise the first `node` on your login shell's `PATH`.
- **Claude Code 2.1.327 or newer, installed and signed in.** The SDK runtime runs the same `claude` your terminal sessions run, so `defaults.binaries.claude-code` applies. The runtime hands Claude Code its settings over stdin, not on its command line, which 2.1.327 added; an older one can't start a session, so Crow reports it as not ready and starts none (crow#1759). One between 2.1.327 and the version the bundle was built for (2.1.357 for Agent SDK 0.3.357) works, with a warning.
- **For Codex sessions: Codex 0.171.0 or newer, installed and signed in (`codex login`, [Sign-in](#sign-in)), and a runtime bundle whose runner starts Codex.** The runner runs `codex app-server` with the same `codex` your terminal sessions run, so `defaults.binaries.codex` applies ([ADR 0042](adr/0042-codex-on-the-sdk-runtime.md)). A host needs one of Claude Code, Codex, OpenCode, Grok Build and Antigravity, not all: only the agents that pass start on the SDK. The bundle lists the harnesses its runner starts (`bundle.harnesses` below). One that doesn't list `codex`, as no release does until [crow#1870](https://github.com/corveil/crow/issues/1870) ships, keeps every Codex session in a terminal, and so does a `codex` that is missing or older than the floor.
- **For OpenCode sessions: OpenCode 2.6.7 or newer, and a runtime bundle whose runner starts OpenCode.** OpenCode 1 has a different API and can't run here. `defaults.binaries.opencode` applies. Crow's OpenCode keeps its own sign-ins, apart from yours ([Sign-in](#sign-in)). Missing or too old, OpenCode sessions stay in a terminal, as Codex's do.
- **For Grok Build sessions: Grok Build 1.0.122 or newer on 1.x, or 2.0.31 or newer, and a runtime bundle whose runner starts it.** Each major has its own floor, so 2.0.7 is too old though 1.0.122 is not. `defaults.binaries.grok` applies. It runs on your own sign-in ([Sign-in](#sign-in)). Missing or too old, Grok Build sessions stay in a terminal, as Codex's do.
- **For Antigravity sessions: Antigravity (`agy`) 1.6.1 or newer, and a runtime bundle whose runner starts it.** `defaults.binaries.antigravity` applies. It runs on your own sign-in ([Sign-in](#sign-in)), and not in a workspace with a gateway ([Antigravity](#antigravity)).
- **A `crowd` with the runtime bundle.** Release builds include it. A `crowd` built from source has it when `npm` was available to `make daemon`.

Check the host from the CLI or from **Settings → Experimental → Agent SDK host check** (its **Recheck** button runs the checks again):

```bash
crow agents runtime-status --refresh | jq '{ready, harnesses, node: .node.version, claude: .claude.version, codex: .codex.version, opencode: .opencode.version, grok: .grok.version, antigravity: .antigravity.version, bundle: .bundle.sdk_version}'
```

`ready: true` means the bundle is there and speaks this `crowd`'s protocol, Node passed, and at least one of Claude Code, Codex, OpenCode, Grok Build and Antigravity did. `harnesses` says which of them this host can start (`{"claude": true, "codex": false, "opencode": true, "grok": false, "antigravity": true}`): the binary passed and the bundle's runner starts it. `bundle.harnesses` is what the runner starts (`["claude"]`), or `null` for a bundle built before it listed them, whose runner starts Claude Code only. `crowd` checks at startup (without delaying it) and whenever `config.json` changes.

## Turn it on

The flag has two layers: a global opt-in, then the runtime new work sessions, new reviews (and [scheduled jobs](#scheduled-jobs) and [Managers](#managers)) get while it is on.

```bash
crow agents set --sdk-runtime true --work-runtime sdk
crow agents set --review-runtime sdk
crow agents list | jq .agents.sdk_runtime
```

Or in **Settings → Experimental**: turn on **Run sessions on the Agent SDK**, then set **New coding sessions run in** and **New reviews run in** to **Agent SDK**.

- With the opt-in on and a kind's runtime left at `terminal`, new sessions of that kind still start in a terminal, but you can start one on the SDK by asking for it, or switch an existing one.
- With the opt-in off, every session runs in a terminal, whatever the per-kind runtimes say. See [Turn it all off](#turn-it-all-off).
- A change applies within about two seconds. No restart.

The keys are `sdkRuntime.enabled`, `sdkRuntime.byKind.work`, `sdkRuntime.byKind.review`, `sdkRuntime.byKind.job`, `sdkRuntime.byKind.manager`, `sdkRuntime.continueAfterRestart` and `sdkRuntime.promptSuggestions` in `{devRoot}/.claude/config.json` ([configuration](configuration.md#agent-selection)).

## Sign-in

Crow drives **your own installed Claude Code, with its own login**. An SDK session signs in exactly as a terminal session in the same workspace would.

- Crow runs only Claude Code's own `claude auth` commands (`claude auth status`, `claude auth login`, `claude auth logout`) and a probe that asks the bundled runtime which account Claude Code reports. The probe sends no prompt and makes no model request.
- Crow never reads, stores or sends credentials. The sign-in link, the one-time code and the environment never reach a log.

See which account each workspace's sessions use, and whether it is signed in:

```bash
crow agents auth-status
crow agents auth-status --refresh | jq '.accounts[] | {name, signed_in, label}'
```

An account is one Claude config folder: the default one, plus one for each distinct `CLAUDE_CONFIG_DIR` a workspace sets in its `sessionEnv`.

While the SDK runtime is on, **Settings → Integrations → Claude Code** lists each account with its state, plan, email and usage, and has **Sign in** (Claude subscription, Anthropic Console or Single sign-on) and **Sign out**. From a phone or another machine, sign-in shows a link to open and a box to paste the code into; on the machine that runs `crowd` it can also complete through the browser.

**Codex** signs in with its own `codex login`, outside Crow ([crow#1875](https://github.com/corveil/crow/issues/1875), [ADR 0042](adr/0042-codex-on-the-sdk-runtime.md)).

- Crow asks Codex itself: the host check starts a `codex app-server` of its own and reads `account/read`, and for a ChatGPT sign-in its 5-hour and weekly usage. It never reads Codex's credential files (`$CODEX_HOME/auth.json`), never names the account's email, and never signs Codex in.
- `crow agents runtime-status` shows it as `codex_account` (`signed_in`, `signed_out` or `not_required` for a provider with its own API key), and **Settings → Integrations → Codex** and the host check show it too. Signed out, they say to run `codex login` in a terminal on the machine that runs `crowd`, then **Recheck**.
- Codex's usage shows beside Claude's: the newest 5-hour and weekly reading, from the check and from each Codex session's rate-limit updates. Each window is dated when Codex reported it, so a session that re-sends an old window doesn't replace a newer one. A window that has reset since its reading is left out until the next one, and the card says when the readings it shows were taken.

**OpenCode** needs a sign-in of its own for Crow. Crow's sessions use a database apart from yours (`~/.local/share/crow/opencode/crow.db`), so the providers you signed in to in your own `opencode` aren't signed in there. Crow never reads or copies those sign-ins ([ADR 0050](adr/0050-terminal-only-agents-verdicts.md)).

- **Sign in once,** in a terminal on the machine that runs `crowd`:

  ```bash
  OPENCODE_DB="$HOME/.local/share/crow/opencode/crow.db" XDG_DATA_HOME="$HOME/.local/share/crow/opencode/data" opencode auth login --standalone
  ```

  Keep `--standalone`: without it, `opencode auth login` hands the key to your own OpenCode's background service, which stores it in your database. `crow agents runtime-status | jq -r '.opencode_account.sign_in_command'` prints the command for this machine, and **Settings → Integrations → OpenCode** shows it while the SDK runtime is on. Then **Recheck**.
- **What Crow asks.** The host check starts an `opencode serve` of its own on that database and asks which providers it is connected to: names, and whether each is stored or comes from an environment variable. It never asks for a key. `opencode_account.state` is `signed_in`, `environment` (nothing stored, but a provider's key is in the environment) or `signed_out`.
- **Signed out is a warning, not a stop.** A workspace with a gateway needs no sign-in, and neither does a provider whose key is in your own OpenCode config. The check leaves that config out, so that it never starts your MCP servers, and so it can't see such a key.
- **Crow never falls back to a model OpenCode hosts.** With no sign-in, no provider key, no gateway and no model chosen, OpenCode would run on one of the free models it hosts, even if your OpenCode config names another provider's model, and your prompts and code would go there. Crow sends nothing in such a session. It opens, and each message fails with the reason. This holds for work sessions, reviews, jobs and Managers, new or resumed. There are two ways on:
  - **Sign in** with the command above.
  - **Choose a model:** `crow set-agent-options --session <uuid> --model provider/model`.

  Then send your message again: the agent didn't get it, and its text is still in the conversation, with a **Copy** button. If you want OpenCode's hosted model, choose it: with that command, as `model` in your OpenCode config or the project's (with or without a variant), or by signing in to OpenCode's own provider. A key or sign-in there that OpenCode says must be renewed doesn't count, and the reason says so. When OpenCode can't say whether anybody chose it, Crow refuses too, and asks again with your next message.

**Grok Build** runs on your own sign-in, the one `grok` uses in a terminal.

- **Sign in** with `grok login` in a terminal on this machine, then **Recheck**. 1.x signs in at xAI and 2.x through a cursor.com page. Crow never runs it.
- **What Crow asks.** The host check starts a `grok agent stdio` and reads the names of the ways to sign in that it lists. Crow never asks Grok for its token or key, and never reads its `auth.json`. `grok_account.state` is `signed_in`, `environment` (no stored sign-in, but an API key) or `signed_out`. 2.x starts a service of its own first, so this can take half a minute on a busy Mac; no session waits for it.
- **Signed out is a warning, not a stop.** A workspace with a gateway needs no sign-in, and neither does a model in your own Grok config that has its own key.

**Antigravity** runs on your own sign-in, the one `agy` uses in a terminal.

- **Sign in** with `agy login` in a terminal on this machine, then **Recheck**. It opens a browser, then asks in the terminal which plan to use, so it needs one. Crow never runs it.
- **What Crow asks.** The host check runs `agy login --status` and reads its exit code. What the command prints can name your account, so Crow drops it. Crow never reads or sends Antigravity's token. `antigravity_account.state` is `signed_in` or `signed_out`.
- **Signed out is a warning, not a stop.** An API key of your own needs no sign-in, and the check doesn't look for one. With neither, Antigravity refuses the session, and the view says to run `agy login`.

## Claude in Chrome

An SDK session gets Claude in Chrome (the `mcp__claude-in-chrome__*` tools) when a terminal `claude` would load it by default: when Chrome's **Enabled by default** is on in Claude Code. Turn that on or off from `/chrome` in any terminal `claude`. It is `claudeInChromeDefaultEnabled` in the global config (`~/.claude.json`, or `.claude.json` in a workspace's `CLAUDE_CONFIG_DIR`).

- A `claude` the SDK starts never turns Chrome on by itself, and `/chrome` can't run in an SDK session. So the runner reads that setting when it starts and passes `--chrome` or `--no-chrome` (crow#1682). A change applies to runners started after it: run `crow set-runtime --session <uuid> terminal`, then `sdk`, to pick it up in a running session.
- It covers work sessions, Managers and scheduled jobs. **A review never gets it**, whatever the setting: the extension acts in your own Chrome with your sign-ins, and a review reads the PR author's text.
- It needs a Claude subscription sign-in and the extension connected. Behind an API key or a gateway, Claude Code ignores `--chrome` and the session starts without the tools.
- A runner's log (`~/.local/share/crow/rt/<session-uuid>.log`) says `Claude in Chrome on` in its `started` line when it passed `--chrome`.

## Start a session

From a Manager, the usual way:

```
/crow-workspace https://github.com/owner/repo/issues/123 --runtime sdk
```

With several tickets, `/crow-workspace` applies `--runtime` to each. With **New coding sessions run in** set to **Agent SDK**, you don't need the flag: `/crow-workspace`, the board's **Start Working** and `crow:auto` sessions all start on the SDK runtime.

What `setup.sh` does underneath, if you want to do it by hand:

```bash
crow new-session --name "repo-123-fix" --runtime sdk --agent claude-code
crow add-worktree --session <uuid> --repo repo --repo-path "$DEV_ROOT/Workspace/repo" \
  --path "$DEV_ROOT/Workspace/repo-123-fix" --branch feature/repo-123-fix --primary
crow start-agent --session <uuid> --prompt-file brief.md
```

- A Codex, OpenCode, Grok Build or Antigravity work session is the same with `--agent codex`, `--agent opencode`, `--agent grok` or `--agent antigravity` (`setup.sh --runtime sdk` takes the agent from `--agent` or **Coding sessions**, as for a terminal).
- `crow new-session --runtime sdk` is refused, with no session created, while the SDK runtime is off, for an agent other than Claude Code, Codex, OpenCode, Grok Build and Antigravity, for one of the last four when this host can't start it on the SDK (its entry in `harnesses` is false: the runner doesn't start it, or its binary is missing or too old), with the host check's reason ("The SDK runtime can't start codex here: … Create the session with --runtime terminal."), and for a Manager (make one with `crow create-manager --runtime sdk`, [Managers](#managers)).
- With no `--runtime`, a Codex session takes **New coding sessions run in** only while `harnesses.codex` is true, and otherwise stays in a terminal. A Codex session switches runtimes once its thread exists ([Switch a Codex session](#switch-a-codex-session)), but one whose runner never started has no thread to move, so the default never puts one on a runtime that can't start it. OpenCode follows the same rule with `harnesses.opencode`, Grok Build with `harnesses.grok`, and Antigravity with `harnesses.antigravity`, except that a session on a ticket has no terminal to fall back to there ([Antigravity](#antigravity)). A Claude Code session takes the default whatever the host check says: its start says what the host lacks, and `crow set-runtime --session <uuid> terminal` moves it back.
- `crow start-agent` starts the runner in the session's primary worktree and sends the prompt as the first message. It returns once the runner has taken the prompt, or fails after 60 seconds naming the step that didn't finish. Running it again after a failure finishes that launch, without delivering the prompt twice.
- A work session starts in plan mode, or in auto mode when **Settings → Automation → Coder Views: launch new coder views in auto permission mode** is on: the same mode a terminal launch uses. An OpenCode, Grok Build or Antigravity work session has no auto mode, so with that setting on it starts in `default` and says so ([OpenCode](#opencode), [Grok Build](#grok-build), [Antigravity](#antigravity)). You can change it per session ([pickers](#the-composer)).
- Remote control and `--agent-binary` / `--claude-binary` overrides don't apply to SDK sessions.

## Codex

A Codex session on the SDK runs `codex app-server` in a runner, one per session, instead of `codex` in a terminal ([ADR 0042](adr/0042-codex-on-the-sdk-runtime.md)). Start a work session with `--agent codex` as above, or set **Coding sessions** to Codex with **New coding sessions run in** at **Agent SDK**. Codex [reviews](#reviews), [job runs](#scheduled-jobs) and [Managers](#managers) take their own runtime settings ([crow#1875](https://github.com/corveil/crow/issues/1875)).

**Only with a runner that starts Codex.** The runner starts Codex from [crow#1870](https://github.com/corveil/crow/issues/1870) on: its bundle lists `codex` in `bundle.harnesses`. With an older bundle, or a `codex` that is missing or older than the floor, Codex sessions stay in a terminal: `harnesses.codex` is false, the SDK default keeps them there, and `--runtime sdk --agent codex` is refused before anything is created.

- **What its terminal gets, it gets.** Before its runner starts, Crow writes what a terminal Codex launch writes: Crow's hooks in the worktree's `.codex/hooks.json` with their trust, Codex's folder trust, `{devRoot}/AGENTS.md`, and your Claude Code MCP servers mirrored into `$CODEX_HOME/config.toml` (`defaults.mirrorClaudeMCPToCodex`). It writes none of Claude Code's settings, and clears a gateway `env` block a Claude launch left in `.claude/settings.local.json`, which Codex also reads.
- **The gateway.** When the session's workspace gateway routes Codex (Corveil with `codexUpstream` set, [ADR 0030](adr/0030-codex-through-the-workspace-gateway.md)), the runner gets the provider in its `start` options (base URL, upstream, and the names of the header variables) and the key only in its environment, which the runner keeps out of every command Codex runs. `auto` is resolved by asking Codex how it is signed in.
- **Its environment** is `crowd`'s own, with your login shell's `PATH`, as every runner's is. Crow removes the parent-session, host-terminal and gateway variables, adds `CROW_SESSION_ID` and `CROW_ARTIFACTS_DIR`, and adds none of the variables it sets for Claude Code. Anything else in `crowd`'s environment passes through, an `ANTHROPIC_API_KEY` included. Codex signs in from that environment's `CODEX_HOME` (`~/.codex` when unset), the folder Crow writes its trust, hooks setting and MCP mirror to before the runner starts.
- **Resume.** The session's conversation id is the Codex thread id, recorded when the thread starts; the next start resumes it.
- **Permission modes and effort** are checked against Codex's: the same five modes, and Codex's effort levels (`none`, `minimal`, `low`, `medium`, `high`, `xhigh`). Auto is offered and taken on every Codex model, since Codex's Auto is its own reviewer, not a model feature (`auto_per_model: false` in `get-agent-options`).
- **A model and effort belong to the agent they were chosen for.** After `crow handoff-agent` moves the session to another agent, the new one starts on its own defaults, the pickers show them, and a child spawned from it takes none. Choosing a model or effort for the new agent replaces the old pair.
- **Usage limits** come from the runner, as for Claude Code: Crow's terminal Codex usage-limit watcher skips SDK sessions.
- **Approvals wait for you.** Codex asks before it runs a command, writes files, takes more permissions (a folder outside the sandbox, the network), or lets an MCP server ask you something. Each request is an approval in the view and the [Inbox](#the-inbox), and Codex waits until you answer it ([crow#1871](https://github.com/corveil/crow/issues/1871)).
  - **Approve**, **Decline** and **Cancel** are Codex's own. An approval to send input to a command that is already running, or to run one step inside it, leaves that command running whatever you answer. Decline lets the turn go on without that action. Cancel also stops the turn that asked: the session's turn, or a subagent's turn when a subagent asked, which leaves the session's turn running. As with Stop, a session turn that hasn't ended 10 seconds after a Cancel offers **Force stop**. A decision the request doesn't offer is refused.
  - **What you approve is in the request.** It names everything an approval grants:
    - the command, as Codex will run it, and its working directory;
    - any extra permissions the command asks for;
    - the paths a permission request names, special ones such as the whole filesystem by name;
    - the folder a file change asks to write under for the rest of the session;
    - an MCP form's defaults that its fields can't show (an object, say), which **Approve** sends for a field you leave out;
    - the arguments of an MCP tool call Codex asks you to allow.

    Anything Crow can't describe, the request shows as Codex sent it, and says so.
  - **Always allow this session** shows only when Codex offers it, and it lasts for the session only. Crow writes nothing to your Codex config, and never accepts a rule Codex proposes for its exec policy.
  - A permission request is granted as asked: for the turn, or with **Always allow this session**, for the session.
  - Codex takes no reason with a decline. In the SDK view, a message you type while one of its approvals is open goes to the agent as an ordinary message, and the approval stays open (see **Approvals** below). `crow approve --decision decline --feedback …` is refused ("Codex takes no reason with this decline"): decline without `--feedback`.
  - **MCP forms.** An MCP server's form is filled in on its card, in the session and in the Inbox: a field with choices as buttons (check boxes when it takes several, and **Clear** to unpick a button), else a text box (one value a line for a list), each filled in with the server's default to start. Choices that share a title show their value after it ("Web (id1)", "Web (id2)"), so you can tell them apart. A choice whose value is blank (an empty or spaced string with no title) reads "(blank)", and picking it sends that blank value. A field the form needs is marked **Required**, and has no **Clear**. **Approve** sends what the form shows: a field you leave as it started goes out with the server's default exactly as given (an empty or spaced one too), and a field you emptied is sent empty (an empty list for check boxes, left out otherwise), never with the default you removed. A default with a line break gets a box that keeps line breaks. A form whose defaults fill every field it needs can be approved as it is, and its fields show those defaults. One that needs your answers offers no one-click accept, but still shows **Approve**: Codex refuses an answer it can't take or a field it needs left empty ("answer count: the form needs it"), and the card shows why. From the CLI: `crow get-session` lists the form's fields as `pending_request.questions` (with `default` and `required`), and `crow approve --decision accept --answer team=Web` fills them in by id; a field left out gets its default, and `--answer team=` sends it empty. The resolved request records what was sent, defaults included. An MCP tool approval (a form with no fields) can be allowed for the session.
  - **URLs.** A request to open a URL can't be followed from Crow, so it offers **Decline** and **Cancel**. Codex is told the request was cancelled either way, since a decline would block the site for the rest of the conversation. Only **Cancel** stops the turn.
  - Answers are live: they go back on the request Codex waits on. A runner restart, a crash or Force stop cancels the open requests rather than answering them.
- **Questions.** Codex's questions (`request_user_input`) open the question panel, answered per question. A secret answer goes to Codex but isn't stored. Codex asks them in plan mode ([crow#1639](https://github.com/corveil/crow/issues/1639)) or with its `default_mode_request_user_input` feature on, which Codex marks as under development.
- **Steer and queue.** While Codex works, **Send** steers: Crow sends the message into the running turn (`turn/steer`), and it is part of that turn once Codex echoes it. If Codex refuses it, or the turn ends before Codex takes it, it runs as the next turn, in the order you sent it. Queue waits for the turn to end, as for Claude Code.
- **Stop and Force stop.** Stop interrupts the turn and the subagent turns it started. Commands Codex left running in the background keep running, as they do in its terminal. If the turn hasn't ended 10 seconds later, every browser shows "Agent not responding to Stop" with **Force stop**, which kills the app-server's process group; the next message resumes the thread on a new one. Codex's background commands and subagents can't be stopped one at a time from **Details**: Force stop or ending the session stops them.
- **Model, effort and mode changes** apply from the next turn, which names them all.

### Switch a Codex session

A Codex work session, review or Manager moves between a terminal and the SDK on the same thread, like a Claude Code one ([Switch a session between runtimes](#switch-a-session-between-runtimes)): `crow set-runtime`, the header's **Terminal** / **SDK** pill, or the session menu ([crow#1874](https://github.com/corveil/crow/issues/1874)).

```bash
crow set-runtime --session <uuid> sdk        # the terminal's thread, now in the runner
crow set-runtime --session <uuid> terminal   # back to `codex resume <thread id>` in a terminal
```

- **One Codex at a time.** To the SDK, Crow closes the Codex terminal and waits for its processes to exit, then starts the runner, which resumes the thread by id. To the terminal, the runner stops and its `codex app-server` exits first, then a managed terminal runs `codex resume <thread id>`. Codex lets one process write to a thread at a time.
- **Its earlier turns come along, the first time.** A runner that starts on a thread Crow has no turns of reads them back from Codex (`thread/turns/list`, newest first) before anything else: your messages, Codex's replies and reasoning summaries, commands with their output and exit codes, file changes, MCP calls and searches, each turn with its status and how long it took. The same caps as Claude's apply: the newest turns that fit in 1,500 events and 16 MiB, and a row, "Earlier turns are in Codex's history only.", says when older ones were left out. A turn Codex keeps as a summary only says so. Each turn's token usage isn't there: Codex's history doesn't keep it, so **Tokens** counts from the switch on. A subagent's own steps are in its own thread, which isn't read. Crow gives the read 4 seconds: past that it shows the newer turns it has read, or a notice if it has none, and the session goes on, on the same thread. A slow read never stops Codex. A page too large to read (over the runner's 128 MiB per message, which inline images could reach) ends the read the same way while the read is all that's waiting; one both that late and that large, coming while another request is waiting (a turn starting, say), ends Codex, as any message that large does. If Codex exits while the turns are read, the runner's start fails as it would had Codex failed to load, and the session stays on its terminal. If Codex can't list the turns at all, a notice says so, and the session goes on the same way.
- **Same thread, same provider.** Codex resumes a thread only in the folder it was recorded in and under the `model_provider` it was recorded under. The runner and the terminal pick the provider the same way, from the same gateway: `crow-corveil` when that gateway routes Codex, else your `config.toml`'s. A work session's or a review's gateway is its workspace's; a Manager's follows the Manager rule on both, its workspace's if it is tagged with one (none when that workspace has none), else the Manager gateway. So a thread either one started passes. `set-runtime` reads the thread's rollout first, and refuses, with nothing changed, a thread recorded in another folder, a subagent's thread, or one recorded under another provider (that gateway's routing for Codex changed since): route the gateway the error names as it was, then switch again. A Manager's folder is its own, where both its runner and its terminal run; a thread recorded in a folder its agent pane had of its own (a Manager job's) is refused.
- **What Codex refuses on resume.** A thread Codex has archived moves to the SDK, and the runner unarchives it before it resumes it. If the runner's start fails before the thread is unarchived, the session goes back to the terminal runtime without a terminal, which would start a new thread, and the error says to run `codex unarchive <thread id>`, then `crow relaunch-agent`. The crash-loop fallback does the same, and its notification says so. A Codex Manager still gets its terminal, since no verb would open one later (`relaunch-agent` refuses Managers), and when that terminal can't resume the thread either, the error or notification says it doesn't continue the conversation; so does the notification when a Manager the SDK won't start moves to its terminal. A Manager's terminal resumes its thread by id whenever the rollout records the provider its Codex runs under now, whatever folder recorded it (Codex may ask which folder to continue in), so it doesn't only when Codex has archived the thread, the provider has changed, or the rollout can't be read. To the terminal, `set-runtime` refuses an archived thread, with nothing changed, because a terminal Codex would start a new one: run `codex unarchive <thread id>`, then switch again. If the thread was also recorded under another model provider, that error, the rollback's and the fallback's notification all name the provider change too, since unarchiving alone wouldn't resume it. A thread Codex is still closing is resumed once it has closed. A thread another Codex has open (a `codex` in another terminal, the Codex app or an IDE) fails the runner's start with what to do: quit the other one, then try again. The session stays on its terminal.
- **Reviews and Managers too.** A Codex review's clone is made safe for the terminal before its agent starts there, as a Claude Code review's is ([Move a review to a terminal](#move-a-review-to-a-terminal)), with Codex's own hooks only, and on the SDK its runner keeps the clone's config out ([Codex reviews](#codex-reviews)). In the terminal it is a terminal Codex review again, so Codex asks a person, once per clone, whether to trust the folder and then Crow's hooks ([harness matrix](agent-harness-matrix.md)); Crow never trusts a review clone for you. A Codex Manager closes its agent terminal (Shell tabs stay) for the runner, and gets it back on the same thread. A job doesn't switch.
- **Turning the SDK runtime off** moves a Codex SDK work session, review or Manager through the same switch, onto a terminal that resumes its thread. One whose thread a terminal Codex can't resume moves to the terminal runtime without a terminal, and a notification says why and what to run; a Manager gets its terminal, and when that terminal can't resume the thread either, the notification says it doesn't continue the conversation. That covers a thread recorded under another provider or in another folder, a subagent's, an archived one, and one whose rollout Crow can't read.
- **Not between agents.** Moving a conversation from Codex to Claude Code, or back, is a handoff (`crow handoff-agent`), which starts a new conversation.

## OpenCode

An OpenCode session on the SDK runs `opencode serve` in a runner, one server per session, instead of `opencode` in a terminal ([ADR 0050](adr/0050-terminal-only-agents-verdicts.md), [crow#2037](https://github.com/corveil/crow/issues/2037)). Start a work session with `--agent opencode`, or set **Coding sessions** to OpenCode with **New coding sessions run in** at **Agent SDK**. OpenCode [reviews](#opencode-reviews), [job runs](#scheduled-jobs) and [Managers](#managers) take their own runtime settings ([crow#2039](https://github.com/corveil/crow/issues/2039)). It is built on **OpenCode 2.6.7**, the oldest it takes, and checked against that and **2.7.0**.

- **A database of Crow's own.** Crow's sessions and their sign-ins are in `~/.local/share/crow/opencode/`, not in your OpenCode's data. Your OpenCode config, agents, `AGENTS.md` and MCP servers still load. [Sign-in](#sign-in) says how to sign in.
- **No Auto, unless you choose it for jobs or Managers.** OpenCode has no sandbox and no reviewer, so auto means running everything unasked. A session runs in plan, default or accept edits, and `--permission-mode auto` is refused. When your settings ask for auto, the session starts in `default`, and a notice in the view says so. The one way to get it is [running without asking](#opencode-without-asking), for scheduled jobs and for Managers.
- **Crow keeps worktrees, sessions and automations.** The agent isn't offered OpenCode's own tools for them, in any mode. OpenCode 2.7.0 made its tool that creates a worktree ask as an edit does, so Crow takes that one away by name ([crow#2085](https://github.com/corveil/crow/issues/2085)). A command like `git worktree add` is still a command: it asks, or runs, as any other.
- **Approvals wait for you.** In `default`, OpenCode asks before a command, an edit, reading a `.env` file, or anything outside the project. **Always allow this session** adds a rule to that session only, never to OpenCode's saved ones. A decline can carry your reason, which the agent reads.
- **No page fetch since OpenCode 2.7.0.** That release dropped the `webfetch` tool and moved fetching into the scripts its `execute` tool runs, and Crow keeps `execute` off ([crow#2086](https://github.com/corveil/crow/issues/2086)). A script starts without asking, and with some of OpenCode's experimental flags on, a script can call a model or create a local artifact without asking too. It would also take your MCP tools' own rows and names out of the session. The agent can still fetch a page with a command such as `curl`, which asks in plan, default and accept edits, and web search is unchanged. On 2.6.7 `webfetch` works, and asks where a command does.
- **The gateway.** When the session's workspace has a [gateway](configuration.md#ai-gateway), the session uses that gateway's models and no others, through a relay in the runner. OpenCode never holds the key. There is no opt-in as Codex has. A gateway Crow can't send it through (no key header it knows, a key it can't read, a base URL that isn't an http address) refuses the start with the reason: Crow never sends the session past the gateway. A proxy you have set isn't used on the way to the relay, nor from the relay to the gateway: Crow adds the relay's address to `NO_PROXY` for OpenCode and what it runs, and your own entries stay.
- **Model and effort.** The models are the ones OpenCode reports, as `provider/model`. Efforts are the model's own variants, so a model without any shows no effort picker.
- **State comes from the runner alone.** Crow's terminal plugin (`crow-hooks.js`) is removed from the worktree before the session starts, and the global copy turns itself off inside a runner's server. Your own `opencode` keeps it.
- **Resume.** The conversation id is OpenCode's session id. A turn that a crash cut isn't run again.
- **It doesn't switch runtimes.** `crow set-runtime` refuses an OpenCode session, both ways, and its header has no runtime pill. A terminal `opencode` keeps its conversations in your database and an SDK session in Crow's, so neither can resume the other's, and two OpenCodes on one database can both answer the same conversation ([anomalyco/opencode#51213](https://github.com/anomalyco/opencode/issues/51213)). Start a new session on the other runtime instead.
- **After a crash loop it stays on the SDK runtime,** stopped, with an **SDK Runtime Fell Back** notification. Crow doesn't restart it, not even to deliver [its own messages](#crowd-restarts-and-runner-crashes): send it a message to start it again. A job's run ends there as failed. A Manager that has no conversation yet moves to a terminal instead, since it loses nothing.
- **When you turn the SDK runtime off,** Crow moves an OpenCode session to the terminal runtime at its next idle moment, and its conversation stays behind. A work session, review or job gets no terminal, and the notification says what to do: `crow relaunch-agent --session <uuid>` for a work session (a new conversation), start the review again, or run the job again. A Manager gets its terminal, on a new conversation, and the notification names the old one.
- **Log upload.** In a workspace that [uploads session logs](session-log-collector.md#opencodes-databases), log sync reads these sessions from Crow's database, and terminal ones from yours.

### OpenCode without asking

An OpenCode scheduled job or Manager that needs an approval waits for you, in the session and in the Inbox. If you would rather have it run unattended, choose so, for jobs and for Managers apart ([crow#2039](https://github.com/corveil/crow/issues/2039)):

```bash
crow agents set --opencode-jobs-without-asking true
crow agents set --opencode-managers-without-asking true
```

Or in **Settings → Experimental**: **Let OpenCode's scheduled jobs run without asking** and **Let OpenCode's Managers run without asking**.

- **OpenCode has no sandbox.** With this on, the agent runs every command and edit on your machine without asking, and nothing else holds it back: Claude Code's and Codex's Auto have a reviewer, this has none.
- **Off by default, and a choice of its own.** **Run scheduled jobs in auto permission mode** and **Manager: auto permission mode** don't turn it on. With one of those on and this off, a job or Manager starts in `default` and a notice in the view says so.
- **Reviews and work sessions never get it.**
- **On,** new jobs' runs, or Managers, start in Auto, and one that runs now offers Auto in its mode picker. **Off again,** a session in Auto goes back to `default`: a turn that is running finishes as it started, and the next one asks. A running session hears it within a few seconds; if its runner can't be reached then, Crow tries again every 30 seconds.

## Grok Build

A Grok Build work session on the SDK runs `grok agent stdio` in a runner, one process per session, instead of `grok` in a terminal ([ADR 0050](adr/0050-terminal-only-agents-verdicts.md), [crow#2042](https://github.com/corveil/crow/issues/2042)). Start one with `--agent grok`, or set **Coding sessions** to Grok Build with **New coding sessions run in** at **Agent SDK**. It takes Grok Build **1.0.122 or newer on 1.x, and 2.0.31 or newer**: the two versions it was [probed on](agent-harness-matrix.md#grok-build-over-acp-probed-2026-12-29). An older one is refused with the reason, and so is a Grok that doesn't say its version. A newer one is taken, a new major version included, though nobody has tried it: what it lacks is turned off, as below.

- **Work sessions only.** A Grok Build review, job run or Manager runs in a terminal. An explicit `--runtime sdk` for a review or a Manager is refused with the reason, and a job set to `sdk` runs in a terminal and says so in `crowd`'s log.
- **Your own Grok.** Your sign-in, Grok config, MCP servers, skills and `AGENTS.md` load, as in a terminal, and the conversation is in your own Grok's data.
- **Plan and Supervised only.** The session starts in plan mode. Grok Build has no auto mode over this connection, and accept edits only on 2.x and only as a start flag, so Crow offers neither: `--permission-mode auto` and `acceptEdits` are refused. When your settings ask for auto, the session starts in `default`, and a notice in the view says so. Your own Grok's "always approve" setting doesn't apply here.
- **Not everything asks.** In `default`, Grok runs some commands without asking: `ls`, `cat`, `mkdir` and `touch` did, `touch` also on a file outside the project. `rm`, a redirect, `git commit`, `curl` and `python3` asked. Plan mode refuses edits, but a command that asks still runs once you approve it.
- **Approvals.** For an edit, **Always allow this session** holds for this session's edits. For a command, Grok's own "always" is saved for the folder and outlives the session, so Crow doesn't offer that. **A decline ends the turn**, and Grok takes no reason with it: send a message instead, and Grok reads it right after the decline.
- **Plans.** When Grok finishes a plan, the session reads **Plan ready** and the plan shows with **Approve** and **Keep planning**. What you type while it waits goes back with **Keep planning**.
- **Questions, steering and subagents** use Grok's own requests, outside the ACP standard. If a newer Grok drops or changes one, that control goes away in that session, a notice says so, and the session goes on. A message sent mid-turn waits in the queue instead.
- **Crow's brief** goes to Grok as session rules (`_meta.rules`), which it adds to its system prompt, when the conversation starts and again at each resume. In the probe on 2.0.31 it survived a compaction and a resume in 18 of 18 replies. On 1.0.122, `grok-4.7` [followed it](https://github.com/corveil/crow/issues/2042#issuecomment-8208386690) in 27 of 27 questions, before and after `/compact` and after a resume; a compaction that Grok starts by itself wasn't tried there. The rules are fixed when the conversation is created, so a brief that a Crow update changes reaches only new conversations.
- **The gateway.** When the workspace has a [gateway](configuration.md#ai-gateway), the session uses that gateway's models and no others, through a relay in the runner. Grok holds a token that works only on that relay, and only while the session runs. The key isn't in Grok's environment, its arguments or its config, and not in what the runner was started with, so a command that prints its own or a parent's environment doesn't show it. Your own sign-in goes no further than the relay. With no model chosen, the session takes the gateway's first Grok model, and is refused if it has none until you choose one. A gateway Crow can't send it through refuses the start with the reason, and so does a Grok config of your own that names an address for a model or for the API, since that could go around the gateway. Crow reads the config files in `$GROK_HOME` and `/etc/grok` for this, not settings an organization pushes to a Mac by other means. A proxy you have set, in the environment or in macOS, isn't used on the way to the relay, nor from the relay to the gateway: Crow adds the relay's address to `NO_PROXY` for Grok and what it runs, and your own entries stay. There is no effort to choose behind a gateway, since its list of models doesn't say which have one: a start with an effort is refused.
- **Secrets.** Crow never asks Grok for its sign-in token or API key (`x.ai/auth/getBearerToken`, `x.ai/getApiKey`).
- **Starting takes longer.** 2.x starts a service of its own with each session: about 5 seconds, and over a minute on a busy Mac. `crow start-agent`, `crow send` to a stopped session and the web wait up to about three minutes for it.
- **State comes from the runner alone.** Crow's terminal hooks (`.grok/hooks/crow.json`) are removed from the worktree before the session starts.
- **Resume.** The conversation id is Grok's session id. A turn that a crash cut isn't run again, and on 1.x the text of the cut answer is gone.
- **It doesn't switch runtimes yet.** `crow set-runtime` refuses a Grok Build session, both ways, and its header has no runtime pill. Don't open its conversation in a `grok` of your own while the session runs: 1.x allows it and the two histories split; 2.x refuses the second one.
- **After a crash loop it stays on the SDK runtime,** stopped, with an **SDK Runtime Fell Back** notification. Crow doesn't restart it, not even to deliver [its own messages](#crowd-restarts-and-runner-crashes): send it a message to start it again.
- **When you turn the SDK runtime off,** Crow moves the session to the terminal runtime at its next idle moment, without a terminal, and its conversation stays behind. The notification names the conversation and the command that starts a new one: `crow relaunch-agent --session <uuid>`.
- **Log upload: 1.x only.** [Log sync](session-log-collector.md) reads what 1.x writes. 2.x keeps its conversations in a database Crow doesn't read yet, so in a workspace that uploads session logs, these sessions don't upload.

## Antigravity

An Antigravity work session on the SDK runs `agy acp` in a runner, one process per session, instead of `agy` in a terminal ([ADR 0050](adr/0050-terminal-only-agents-verdicts.md), [crow#2044](https://github.com/corveil/crow/issues/2044)). Start one with `--agent antigravity`, or set **Coding sessions** to Antigravity with **New coding sessions run in** at **Agent SDK**. It takes Antigravity **1.6.1 or newer**. 1.6.1 and 1.6.5 are the two versions it was [probed on](agent-harness-matrix.md#antigravity-over-acp-probed-2026-12-29). An older one is refused with the reason, and so is an `agy` that doesn't say its version. A newer one is taken, though nobody has tried it.

- **Work sessions only.** An Antigravity review, job run or Manager runs in a terminal. An explicit `--runtime sdk` for a review or a Manager is refused with the reason, and a job set to `sdk` runs in a terminal and says so in `crowd`'s log.
- **A session on a ticket starts on the SDK runtime only.** `setup.sh`, `crow start-work`, the board and New have no terminal launch for Antigravity. When such a session would get a terminal, or this host can't start Antigravity on the SDK, the start is refused before anything is created, and says what to do.
- **Not in a workspace with a gateway.** Antigravity's requests would have to be in Gemini's own format, and Crow has no relay for that. Antigravity could be given the gateway's key, but a command it runs could then read it. So the start is refused with the reason: use another agent, or a workspace without a gateway. `crow new-session` can't see the workspace yet, so there it is `crow start-agent` that refuses. `setup.sh` and `crow start-work` refuse before they create anything. **In a terminal, Antigravity still goes straight to Google,** also in a workspace with a gateway.
- **Your own Antigravity.** Your sign-in, settings, saved permission rules, MCP servers and `AGENTS.md` load, as in a terminal. So do the hooks and MCP servers in the worktree's `.agents/`, and over this connection Antigravity doesn't ask whether to trust them. Crow turns Antigravity's self-update off for the session.
- **Plan, Supervised and Auto-accept edits.** The session starts in plan mode. **Plan mode doesn't refuse an edit or a command: it asks, and one you approve runs.** There is no **Plan ready** card either: Antigravity writes its plan in a file of its own, ends the turn, and reads your next message as the answer. Auto isn't offered: its commands run in a sandbox, but its file tools don't, and in the probe they wrote outside the project unasked. When your settings ask for auto, the session starts in `default`, and a notice in the view says so.
- **Approvals.** Antigravity offers no "always allow". **A decline ends the turn**, also when it was a subagent that asked, and Antigravity takes no reason with it: send a message instead, and Antigravity reads it right after the decline.
- **Questions** are Antigravity's own, as question cards, each with room for your own words.
- **Steering.** A message sent mid-turn goes into the running turn.
- **Crow's brief** joins Antigravity's system prompt when the conversation starts and again at each resume. **You can't see a compaction:** Antigravity doesn't report one, so the view shows none. The brief outlives it: in the probe, with a real model, it was followed in 24 of 24 replies, across a compaction and a resume.
- **Work it leaves running.** Antigravity can start a daemon or a schedule that outlives the turn. A notice names each one when the turn ends, and it is on the [background work](#background-work) list until Antigravity says that it ended. While one is there, Crow doesn't stop the session's process for being idle: it isn't [parked](#parked-sessions), also when snoozed, and a completed session's process stays. If Antigravity never says that it ended, the process stays until you end it. A daemon keeps the session reading as working; a schedule doesn't. Crow can't stop one alone ("This kind of task can't be stopped from here"). **Force stop** ends them, and so does the end of the session's process.
- **Turns it starts by itself.** When a daemon ends or a schedule fires, Antigravity starts a turn that nobody asked for. Its text, calls and approvals show as a turn of their own. **Antigravity doesn't say when such a turn ends.** Crow ends it after 30 seconds of quiet with nothing running or waiting, and a notice says that this is a guess. Such a turn has no token counts. A message you send into it makes it an ordinary turn, and runs with the permission mode, model and effort you have chosen by then. If Antigravity doesn't take one of these, the message fails and isn't sent.
- **Failed turns.** Antigravity reports an error from the model as an ordinary message. Crow reads it, and shows the turn as failed with that text. A limit is the exception: **Antigravity retries a 429 without saying so,** and the session looks busy until it gives up or you stop it.
- **Subagents: partly.** A subagent has a row, and under it the calls that asked for an approval. Antigravity sends nothing else: not its text, its other calls or its answer, and its tokens aren't in the counts. Crow doesn't read Antigravity's own database to fill the gap.
- **One process per conversation.** Antigravity has no lock, and two processes on one conversation lose messages. Crow starts a second one only once the first has ended, also after a runner crashed: a start waits up to 7 seconds, then is refused with the reason. Don't open the conversation in an `agy` of your own while the session runs. Nothing stops you, and the histories split.
- **State comes from the runner alone.** Crow's terminal hooks are taken out of the worktree's `.agents/hooks.json` before the session starts. Yours stay.
- **Resume.** The conversation id is Antigravity's session id. Antigravity forgets the model, effort and mode, so Crow sets them again. A turn that a crash cut isn't run again, and the model doesn't have the text of the cut answer.
- **It doesn't switch runtimes yet.** `crow set-runtime` refuses an Antigravity session, both ways, and its header has no runtime pill.
- **After a crash loop, and when you turn the SDK runtime off,** it does what [Grok Build](#grok-build) does: it stays on the SDK runtime, stopped, or moves to the terminal runtime with its conversation left behind.
- **Log upload** finds the session's transcript: Crow records the conversation id itself. A subagent's own transcript isn't uploaded from here; a terminal session's is.

## Reviews

A PR review by Claude Code, Codex or OpenCode can run on the SDK runtime. On the SDK, the review's agent **loads none of the pull request's own config**: hooks, an MCP server, a `CLAUDE.md`, subagents or slash commands committed to the PR can't reach the agent that reviews it, nor, for Codex, its `.codex/`, `AGENTS.md` or `.agents/skills/`, nor, for OpenCode, its `opencode.json`, `.opencode/` or `AGENTS.md`. One window remains for Codex: Codex lists a project's skills even in an untrusted folder and watches for new ones, so a PR's skills could be offered in the moment between the brief's `gh pr checkout` and the `crow review restrip` right after it. See [Codex reviews](#codex-reviews) and [OpenCode reviews](#opencode-reviews).

### Start one

```bash
crow start-review --url https://github.com/owner/repo/pull/7 --runtime sdk
crow agents set --review-runtime sdk          # every new review, while the SDK runtime is on
```

- Without `--runtime`, a review gets **New reviews run in** (`sdkRuntime.byKind.review`). That covers the Reviews board's **Start Review**, `crow batch-start-review`, the MCP `start_review` tool and reviews Crow starts on its own (`crow:auto`, review requests). `start_review` takes a `runtime` argument too.
- `--runtime sdk` is refused, with nothing cloned, while the SDK runtime is off, when the review agent (`crow agents set --review`) is none of Claude Code, Codex and OpenCode, or for Codex or OpenCode when this host can't start it (`harnesses.codex` or `harnesses.opencode` is false). With no `--runtime`, another review agent, or a Codex or OpenCode this host can't start, runs in a terminal.
- Crow clones and prepares the PR as for any review, then starts the runner in the clone and sends the review brief as the first message. If the runner doesn't start, the review starts in a terminal instead, and an **SDK Runtime Fell Back** notification says why. An OpenCode review doesn't: it stays on the SDK, stopped ([OpenCode reviews](#opencode-reviews)).
- The review shows in the sidebar, on the Reviews board (**Go to Session**) and on a phone like any SDK session, with the same status pill.

### What loads, and what doesn't

| | SDK review | Terminal review |
|---|---|---|
| Your own settings, `CLAUDE.md`, skills and plugins (`~/.claude/`) | Loaded | Loaded |
| The clone's `.claude/settings.json` and `.claude/settings.local.json` | Not loaded | Removed from the clone, replaced by Crow's |
| The clone's `.mcp.json` | Not loaded | Removed from the clone |
| The clone's `CLAUDE.md`, `.claude/agents/`, `.claude/commands/` and `.claude/skills/` | Not loaded | Loaded |
| Crow's hooks (status, activity) | Given to the runner by `crowd` | Written to the clone's `settings.local.json` |
| Crow's allowlist and sandbox settings | Given to the runner by `crowd` | Written to the clone's `settings.json` |
| The review skill | Sent inline, in the first message and again with every re-review; never read from the clone | `/crow-review-pr`, from the clone's skill copy |
| Crow's own skills for sessions (`crow:crow-cli` and two more) | Given to the runner by `crowd`, from `{devRoot}/.claude/session-plugin/` | Named on the launch, from the same folder |
| Claude in Chrome | Never (`--no-chrome`) | Your Claude Code default |

- The runner loads **user settings only** (Claude Code's `settingSources: ["user"]`). Crow's hooks and its bundled allowlist reach it as flag settings from `crowd`, never from a file in the clone, so a PR can't replace them. `crowd` won't start a review's runner without those sources.
- **Behind an AI gateway**, the review gets the gateway through its runner's environment, since the clone's `settings.local.json` isn't loaded. Bash commands the agent runs don't inherit the headers. The key never goes into the runner's start options or its log.
- The clone is still prepared for a terminal: the copy of the review skill and Crow's `settings.json` are written as for any review, so the review can move to a terminal later.
- **A `crowd` restart during kickoff.** If `crowd` stops after the review is created but before its first message reaches the runner, the next `crowd` sends it once its runners are reattached. It renders the review's first message again from Crow's bundled skill and the workspace's review settings (never from a file in the clone) and sends it under the same message id, so the runner applies it once. If that send fails, the review starts in a terminal from its prompt file, as a failed kickoff does; an OpenCode review stays on the SDK, stopped ([OpenCode reviews](#opencode-reviews)).

### Codex reviews

A Codex review on the SDK keeps the PR's Codex config out the same way ([crow#1875](https://github.com/corveil/crow/issues/1875), [ADR 0042 §8a](adr/0042-codex-on-the-sdk-runtime.md)):

- Its thread marks the clone, by its path and its real path, as an untrusted project and sets `project_doc_max_bytes = 0`. Codex then loads none of the clone's `.codex/` (config, hooks, exec policies) and not its `AGENTS.md`, even in a clone you trusted from a terminal. Your own `$CODEX_HOME/config.toml` and `$CODEX_HOME/AGENTS.md` still load.
- Before each load the runner asks Codex for its config layers and refuses to start the review if a project layer would load anyway, and `crowd` refuses a runner that doesn't confirm it applied this.
- Crow writes no hooks or trust for the clone, and strips a committed `.codex/` and `.agents/` before every launch (CROW-1406), as Muse and Antigravity reviews strip `.agents/`.
- It gets none of Claude Code's gateway variables: `codex app-server` hands its environment to every command it runs. A gateway that routes Codex ([ADR 0030](adr/0030-codex-through-the-workspace-gateway.md)) reaches it as for any Codex session.
- In Auto, approvals go to Codex's auto-reviewer, as they do for a terminal Codex review.
- **Skills.** Codex lists a project's skills (`.agents/skills/`, `.codex/skills/`) even in an untrusted folder, and no thread setting stops it, so those folders are stripped instead. One window remains: Codex lists a project's skills even in an untrusted folder and watches for new ones, so a PR's skills could be offered in the moment between the brief's `gh pr checkout` and the `crow review restrip` right after it.
- If Codex's answer lists no config layers, the review doesn't start: Crow can't confirm the PR's config stays out.
- If its runner doesn't start, the review starts in a terminal instead, with the clone re-stripped and Codex's own hooks only.
- A review that **New PR reviews run in** puts on the SDK before `crowd`'s first host check has answered waits for that check (20 s at most), so it isn't left in a terminal that only a `set-runtime` by hand would move ([Switch a Codex session](#switch-a-codex-session)). Where the check says Codex can't start, the review gets a terminal and `crowd-automation.log` says why.

### OpenCode reviews

An OpenCode review on the SDK keeps the PR's OpenCode config out ([crow#2039](https://github.com/corveil/crow/issues/2039), [ADR 0050 §7](adr/0050-terminal-only-agents-verdicts.md)):

- **Nothing of the clone's loads:** not its `opencode.json`, `.opencode/` (config, plugins, agents, commands, skills), MCP servers, `AGENTS.md` or `CLAUDE.md`, nor `.claude/` and `.agents/` skills. Its server starts with OpenCode's switch for project config off. A nested `AGENTS.md`, which OpenCode would add to the conversation when the agent reads a file beside it, is taken out too. Your own OpenCode config and `AGENTS.md` still load. If a relative path in your own config, such as one under `skills`, makes OpenCode load something from the clone, the review is refused: make the path absolute.
- **It is checked at each start.** The runner asks its server what it loaded, and refuses the review if anything came from the clone, naming it. `crowd` refuses a runner that doesn't confirm the check.
- **It asks for each command.** OpenCode has no sandbox and Crow gives it no allowlist, so a review's commands (`gh pr checkout` first) wait for you, in the session and in the Inbox. **Always allow this session** spares you the repeats. It never runs without asking, whatever your settings say.
- **Once it is on the SDK, a failure never moves it to a terminal,** where OpenCode would load the PR's config. If it can't start, or its first message doesn't get through, the review stays on the SDK, stopped, and a notification says why: once that is fixed, restart Crow, which sends that first message, or delete the review and start it again. (Turning the SDK runtime off does [move it](#opencode), with no terminal opened. And where this host can't start OpenCode on the SDK, a new review with no `--runtime` [gets a terminal](#reviews) from the start.) One whose runner keeps failing later is stopped too, until you send it a message.
- **Your own MCP servers run in the clone's folder,** as they do for any session. Crow doesn't check what such a server reads there.

### Permission mode

A review starts in **Auto** when **Settings → Automation → Code Reviews: launch in auto permission mode** is on (the default), else in **Supervised** (`default`): the mode a terminal review gets. Crow never starts a review in `bypassPermissions`. An OpenCode review starts in `default` either way. You can change it per session ([pickers](#the-composer)).

### Re-review and re-strip

- A new round from the Reviews board's **Re-review** starts a new review session, on the review runtime, as for any review. A re-review prompt sent to an open SDK review arrives as a message, and it carries the review skill again, rendered as for the first message, since `/crow-review-pr` isn't loaded and a long conversation may have compacted the first message away. It never points the agent at the skill copy in the clone: the sync it asks for (`gh pr checkout`) can replace that file with the PR author's.
- The brief still tells the agent to run `crow review restrip --session "$CROW_SESSION_ID"` right after `gh pr checkout`. On the SDK nothing in the clone is loaded either way; the re-strip keeps the clone ready for a terminal.

### Move a review to a terminal

```bash
crow set-runtime --session <review-uuid> terminal
```

Before the terminal agent starts, Crow makes the clone safe for it: it runs the re-strip (`crow review restrip`'s, which never follows a symlinked `.claude`), writes Crow's `.claude/settings.json` again and writes Crow's hooks again. Then a terminal resumes the same conversation by its id. If the clone can't be made safe, the switch is refused with nothing changed and the review stays on the SDK. From then on it is a terminal review, with a terminal review's posture (the table above). `crow set-runtime --session <review-uuid> sdk` moves it back.

Every other path that moves a review to the terminal runtime runs the same step first, even when it opens no terminal: turning the SDK runtime off, the crash-loop fallback, `crow handoff-agent`, and a completed or archived review. A later `crow relaunch-agent` starts Claude Code straight in the clone, so a review is never put on the terminal runtime without it. When the clone can't be made safe (the PR commits `.claude` as a symlink, say), the review stays on the SDK and you get an **SDK Runtime Fell Back** notification that says why. With the runtime turned off, Crow tries again whenever the runner's state changes or the config reloads. Fix the clone, or end the review.

## The SDK view

Opening an SDK session shows the SDK view instead of a terminal or the Chat view, and its header has no Terminal | Chat toggle.

### The timeline

- **Messages.** Your messages and the agent's replies are bubbles, with the reply streaming in as it is written. Thinking shows as a Thinking row while it streams, then as a Thought row.
- **Copy.** As in the Chat view, each message, yours and the agent's, has a **Copy** that copies its markdown source, and each code block in a reply has its own Copy that copies just the code. On a desktop they show when you hover over the message, and a right-click on a message offers **Copy** (the selected text) and **Copy as markdown**. On a phone they sit under the text, and a long press selects text as usual. A reply still streaming shows no Copy (right-click is the browser's own) until it is whole; a code block's Copy works as soon as it shows. The button labels are never part of a text selection or of what Copy copies.
- **Tool calls, grouped per run.** While the agent works, the group's header says what it is doing now ("Running swift"). A finished group names its top actions ("Edited 2 files, ran 3 commands"); expand it for each call.
- **Folded runs.** A finished run folds into "Worked for 3m 20s" (or "Continued for", or "You stopped after"), with the final reply left outside the fold. The run in progress never folds.
- **Images in the conversation.** The agent can put an image or video in a message, also while it works: it saves the file in `$CROW_ARTIFACTS_DIR` and embeds it with Markdown image syntax (`![After]($CROW_ARTIFACTS_DIR/after.png)`), which Crow's prompt tells it. An image the agent opens (Claude Code's `Read`, Codex's `view_image`, OpenCode's and ACP agents' reads) also shows by itself, as a thumbnail under that call or its group. Click an image to see it full size. Only PNG, JPEG, GIF and WebP up to 10 MB get a thumbnail, and turns read back from a terminal conversation have none. The browser only ever loads files from the session's artifacts folder: the runner keeps a copy of an opened image there (`viewed-….png`, left out of the Artifacts strip and `crow list-artifacts`), and an image at any other path or on the web isn't loaded. The folder is under `$TMPDIR` and doesn't survive a reboot; an image that is gone says so.
- **Typed rows.** An edit reads "Edited `path` +N −M" and expands to a diff. A command shows the command, "Running" with a timer, then its output. A command run in the background reads "Running in background" with its time until it ends, then how it ended ("Completed · 1m 32s", Failed, Stopped) and its summary. One Crow has no task record for (a turn read back from a terminal transcript) reads "Started in background", with no outcome or time. A web search lists its links, and an MCP call reads "server · tool". While a Codex MCP task runs, the call also shows the server's latest status ("Scanning 12 of 30"), on its row and on its group's header, until it ends (Codex 0.180.0 or newer, for a server that speaks MCP 2026-07-28 with Codex's `mcp_2026_07_28` feature on). Read, Grep and Glob are one line each. The row comes from the call's kind (`tool_kind`), so a Codex session's calls get the same rows ([crow#1873](https://github.com/corveil/crow/issues/1873)): a command also shows its working directory and exit code, and its output as it streams; a file change reads Edited, Created, Deleted or Moved and expands to its diff; an opened page reads "Opened `host`", a search in one "Searched `pattern` in `host`"; `view_image` reads "Viewed `path`"; and a dynamic tool reads its namespace and name.
- **Tasks.** The agent's task list sits above the composer as one line ("Tasks 3/7 · Writing the tests", or "All done") that expands to every step.
- **Components.** When you have to pick among items or act on a list, the agent can show a card: a title, rows with a status chip (OK, Warning, Error, Info, Running) and buttons, and buttons below the rows. A button sends its message as your next message, as if you had typed it, and the bubble reads "from {title}". While the agent works the click queues, so a card from a few steps back never cuts into the agent's work; ⌘-click (Ctrl-click) the button to steer it in instead. That is the reverse of Send, where a plain click steers and ⌘-click queues: on both, ⌘ picks the other mode, and each button's hint says which. A card follows the session's capabilities as Send does: an agent that can't be steered only queues, one with no queue only steers, and one that can do neither keeps its buttons off until the turn ends. The button reads **Sent** (or **Queued**) and can't send twice. When the agent shows the same card again, the newer one replaces it: the older one shrinks to one "Updated below" line, or goes when the newer one comes right after it. A finished run keeps its cards out of its fold. Everything on a card is plain text. See [Components](#components).
- **Subagents.** Each subagent the agent launches is one row with its status, its latest progress and its time. Tap it to open the subagent's own thread, read-only; **Back** returns to the main thread where you left it. Several in a row form a group whose header counts them ("2 working · 1 done").
- **Wakes.** A turn the agent began because background work ended or reported starts with a line saying so: "Woke when `make` finished", "Woke when Survey the open PRs stopped".
- **Earlier turns.** A session switched from a terminal opens with the turns it ran there, each folded like any finished run ([Switch back and forth](#switch-back-and-forth)).
- **History.** The view opens on the main conversation's newest messages, about 64 KB of them, so they show soon on a slow connection, and loads more at once when your window is taller than that. A call or background task that is still running, and an approval that waits for you, show even when they are older. A subagent's work never counts against that, so a Manager that fanned out still opens at its first prompts. Scroll up and older messages load above, one page at a time, without moving what you are reading. Pages get larger on a fast connection and stay small on a slow one. The top of the timeline says where it stands: "Loading earlier messages…", "Start of conversation" once there is nothing older, or why a page failed, with **Retry**. A subagent's thread loads its own newest messages when you open it, and pages back the same way. An approval a subagent asks for shows its command and the subagent that asks, before that subagent's thread is loaded. When the connection drops and comes back, or one item is too large to send live, the view keeps what it had loaded and fetches what it missed; it starts over from the newest messages only when it missed more than 1,000 events.
- **Status line.** What the agent is doing now ("Running swift"), and how long it has been working. It sits above the composer and stays in view while you scroll up. It is the view's one working indicator: the timeline has no "Working for" row, except in a subagent's thread, where that row times the subagent. After the turn, while background work runs, it says so instead ([In the view](#in-the-view)).

### Approvals and questions

- **Approvals.** A tool call that needs your approval is a row in the timeline showing the whole request (a command and its description, a file and the proposed change, a URL), and a bar above the composer repeats the oldest open one ("1 of 3" when there are more). The card's title and body follow the request's kind: Command approval (the command and its directory; when Codex asks about one command its running call starts, or about input to a running command, the card leads with that command and says which call it runs inside), File change approval (the file and its diff; for a change to several files, which Codex asks about once, "Files: 3, one approval for all of them" and every file with its diff, in the Inbox too; past 256 files, or when crowd can't send every file in one frame, the card says how many it doesn't show), File read approval, MCP server request (the server, its message, and its form to fill in), Permission request (what Codex asks for: a folder outside the sandbox, the network), or Tool approval (the call's input). A request about no call (Codex's permission request, an MCP server's request while no call of its runs, Codex's question) has a card of its own in the timeline, where it was opened. A settled request whose call isn't loaded, after the view starts over from a later snapshot, shows on its call's row once that loads. **Approve** or **Decline**; the **…** menu has **Always allow this session** (when the request offers it) and **Cancel**, which also stops the turn. Typing a message while an approval is open declines it, and the agent gets your message as the reason, unless the request says a decline carries no reason (`supports_feedback: false`): then Send sends an ordinary message.
- **Plans.** A plan Claude proposes shows as markdown with **Keep planning** and **Approve**. Codex has no plan request yet ([#1639](https://github.com/corveil/crow/issues/1639)).
- **Questions.** A question opens a panel above the composer with its options. Pick with a tap or the digits 1–9 (Alt+digit in the composer, Ctrl+digit on macOS), or type your own answer, then **Next** and **Submit answer**.
- When a request is answered anywhere (another browser, the [Inbox](#the-inbox), `crow approve`), every browser closes it and shows what happened: Approved, Always allowed, Declined, Cancelled or Answered.

### The composer

- **The box.** The same one as [New's](automation.md): the text on top, and under it attach, dictate and record your screen at the left, and the context meter, the model and send at the right. The send button is an icon for what a press does: a paper plane sends, a steering wheel steers, a list queues, and a square is Stop.
- **Dictation and recording.** The microphone and the screen button work as they do in New, with the same limits. Sending waits for either to finish. The words show under the text while you talk, and go in at the caret when you stop. Leaving the session, or opening a subagent's thread, stops the microphone at once and keeps them in its draft. They go where you said them for: a message's words stay in the message if a question opens meanwhile, and a question's answer keeps its own. A recording goes on while you look at other pages, and its message has the video, its transcript and up to 12 stills. Only a video recorded here brings those along: one you attach to a session goes as its path. The screen button is hidden for an agent that can't take images.
- **Send, steer, queue.** When the agent is idle, Send starts a turn. While it works, Send **steers**: the message reaches the agent at its next step. ⌘-click (Ctrl-click) or ⌘/Ctrl+Enter **queues** it instead, to run as the next turn. Queued messages wait in `crowd`, so they survive a reload and show in every browser, each with **Send now**, **Edit** and **Remove from queue**. A queue pauses after Stop or a failed turn ("Queue paused"; **Send next** resumes it). The session's capabilities decide what Send can do mid-turn: an agent that can't be steered gets **Queue**, and one that can neither steer nor queue takes your message once its turn ends. **Send now** and **Send next** steer into a running turn, so an agent that can't be steered shows them only between turns.
- **Stop and Force stop.** **Stop** interrupts the turn and shows "Stopping…" with a timer. It stops the turn only: background commands, Monitors and subagents keep running, and you stop those from the status line's **Details** ([Background work](#in-the-view)). If the agent doesn't stop within about 20 seconds, every browser shows "Agent not responding to Stop" with **Force stop**, which kills the agent's processes, background work included, and leaves the session ready for your next message.
- **The model switcher.** The button beside Send names the model and effort (**Opus 5.6 Medium**) and opens one menu. Its middle lists the models, with a search box, **Show more** past the first seven, and ⌘/Ctrl+1…9 for the ones shown (a browser tab may keep those keys; the app doesn't). A star keeps a model in the first tab, in that browser. **Reasoning** is the effort. The rail has this machine's agents: another agent's tab offers a [handoff](cli-reference.md#crow-handoff-agent), which moves the session to a terminal without this conversation. **Ultracode**, on a running Claude Code that reports it, is standing workflow orchestration: it can use many more tokens, isn't saved, and is off again when the runner stops. The permission mode is at the bottom right. Model, effort and permission mode (**Supervised**, **Auto-accept edits**, **Auto** for a model that supports it). Each lists the agent's own: Codex's models and effort levels, and its modes, where Auto doesn't depend on the model; OpenCode's models with their variants as efforts, and no Auto; Grok Build's models and the efforts it lists for one, and only Plan and Supervised; Antigravity's models and their efforts, and no Auto. When you chose no model or effort, the picker names the default in effect, such as **Default (Opus 5.6)** and **Default (High)**. It comes from the agent itself, so a model or effort in your settings files shows, also before the session's first message. A change applies at once when the agent is idle, else when the turn ends, and is kept for the session.
- **Images.** Paste, drop or attach images; they upload to the session's artifacts folder and go to the agent with your message. An agent that can't take images (`images_as_content_blocks: false`) has no attach button, and a paste or drop attaches nothing, in the composer or anywhere on the page.
- **`/` menu.** Type `/` at the start of the message box to list the session's skills, slash commands and built-ins. ↑/↓ move, Enter or Tab picks, Esc closes, and on a phone a tap picks. Picking puts `/name ` in the box and nothing else; when you send, Claude Code expands it in the runner, as it does a `/name` you type yourself. The list is the one the Chat view shows ([where its entries come from](web-chat-view.md#-menu-claude-code)), read from the folder the agent runs in: a work session's worktree, a Manager's own folder (so the development root's `/crow-*` skills are there), and for a review only your own entries. Of the built-ins it lists the ones the SDK runs: `/compact` (the view shows "Compacting the conversation."), `/context` (the usage table, as a reply) and `/clear` (a new conversation; the messages above stay in the view).
- **Context meter.** A ring and "used / max" for the context window, amber from 80 % and red from 90 %.
- **Keeps the keyboard.** On a desktop, a click anywhere in the session (a message, the log's empty space, the status line, the Artifacts strip, the header) gives focus back to the message box, with the caret where it was, so a dictation tool that pastes into the focused field, such as Wispr Flow, still lands there. Focus stays where the click put it when the click lands in a text field, opens a menu, a dialog or the image viewer, ends with text selected (so you can copy from a reply), or lands in a question's panel, and a key that presses a button keeps focus on that button. After a click gives the box focus, ↑/↓, PageUp/PageDown, Home/End and Space (Shift+Space up) still scroll the log, as they did when the click left focus on the page, until you type, paste or click in the box. With focus elsewhere in the session, ⌘V or Ctrl+V pastes into the message box (files attach) and typing goes there too, except Space, which scrolls or presses the focused button, and a bare digit while a question is open, which still picks an option. Phones keep the keyboard down until you tap the box. The Chat view's composer works the same way.
- **Suggested next message.** After a reply, Claude Code may suggest what you might send next (it skips some turns, such as the first, one after an API error, and plan mode). While the agent is idle and the message box is empty, the box shows it grayed out in place of "Message the agent…". **Tab**, **→** or **Option+click** (Alt+click on Windows and Linux) puts it in the box as text you can edit or send; on a phone, the **Use suggestion** chip above the box does. Typing anything else hides it, and Enter never sends a suggestion you haven't taken. A new turn, a sent message or `/clear` drops it; a reload keeps it, since `crowd` keeps the latest on the session's status row. It is on by default, and each suggestion is a small extra model call. To turn it off, clear **Suggest your next message** in Settings → Experimental, or run `crow agents set --sdk-prompt-suggestions false`. The view hides suggestions at once; a runner reads the setting when it starts, so it stops asking for them once it next starts (#1734).

### Components

An SDK session's agent has one Crow tool of its own, `mcp__crow_session_view__show_component`, on an in-process MCP server named `crow_session_view` that the runner adds beside your own MCP servers. The name is reserved: it isn't `crow`, the name [Crow's own MCP server](mcp.md) goes by in your MCP settings, and if one of your servers takes it the session warns "Components may not work in this query", on every query while the clash lasts, and the tool asks for approval like any other MCP tool. Rename your server to get components back. It is pre-approved, since showing a card changes nothing, and a short paragraph in the system prompt tells the agent when to use it: when you have to pick among items or act on a list. The [CI queue skill](../skills/crow-ci-queue/SKILL.md) shows its queue this way in an SDK session.

- **What a card holds.** A `key`, a `title`, up to 50 rows (an `id`, plain `text` up to 300 characters, an optional status chip: `ok`, `warn`, `error`, `info` or `running`, and up to 4 buttons), and up to 4 buttons below the rows. A button has a `label` (up to 40 characters) and the `message` it sends (up to 2,000). A spec over a cap, or with a field the tool doesn't know, is refused with the field named, and nothing shows.
- **Text only.** The view draws every string as text, never markup or markdown, so nothing an agent writes on a card can run in the page.
- **A click is a message.** The tool returns at once and never waits for a click. The click sends the button's message through the same path as the composer, with its own command id, so the agent reads it as your next message. To take it back while it is queued, remove it from the queue under the composer.
- **Updates.** A card shown again with the same `key` replaces the older one. Its buttons start fresh; the older card keeps no buttons, so a stale one can't be pressed.
- **SDK sessions only.** Terminal sessions and the [Chat view](web-chat-view.md) don't show components.

### The sidebar and the header

- **Status pill.** An SDK session's sidebar row shows one pill: **Needs you** for an approval or a question (**Plan ready** for a plan), **Working** with the time since the run started, **Agent exited**, the usage-limit label or **Failed**, then **Unread** for a run that finished since you last opened the session. A bot badge counts running subagents. With no turn open and background work running, the row reads "2 running" instead, counting it all. It still says **Working** beside that while a background subagent or workflow runs, but not for a command or Monitor alone, which may never end (#1979). Where the row sits is its [state](automation.md#the-sidebars-four-sections).
- **Quick actions.** **Fix Checks**, **Address Review**, **Rebase & Fix Conflicts** and **Re-review** say what came of the click over the view, in a terminal session too. A line at the top says the prompt was sent, and that a busy agent gets it when its current turn ends. A dialog gives the reason when Crow holds it (the agent waits on you, or is at its usage limit), refuses it or fails (#1979).
- **Runtime pill.** A work session's, review's or Manager's header shows **Terminal** or **SDK**; click it to move the conversation to the other runtime. The session menu has the same as **Switch to SDK runtime** / **Switch to terminal runtime**. The pill shows while the SDK runtime is on, and always on a session already on the SDK, so you can bring it back. It shows for a session `set-runtime` can move, as `crowd` says on each session row (`runtime_switchable`): a Claude Code or Codex work session, review or Manager ([crow#1874](https://github.com/corveil/crow/issues/1874)), never an [OpenCode](#opencode), [Grok Build](#grok-build) or [Antigravity](#antigravity) one.
- **Usage.** An agent that reports no cost per turn (Codex) shows **Tokens** and **Context** in the header, never **Est. cost**, from its first turn on. That goes by the agent, not by what its turns carry: Claude leaves the cost out of a resumed query's first result, and keeps its **Est. cost** all the same. Tokens is the whole session's: `crowd` sums every turn into the snapshot's `usage_total`, so it doesn't change as you page back through a long session.

### On a phone

Every part of the SDK view has a phone layout. Buttons and rows are at least 44 px tall, the message box uses a 16 px font so iOS doesn't zoom, and the composer clears the home indicator. The message box is shorter, to leave room for the log. The model switcher's button is the agent's mark alone and opens a bottom sheet, the context meter is the ring alone, a card's buttons wrap under their row's text, image thumbnails scroll sideways, a suggested next message has a **Use suggestion** chip, floating just above the box so it moves nothing when it goes, since a phone has no Tab key, and every state is spelled out in text, since a phone has no hover. Settings → Integrations' Claude Code card works at 360 px, so you can sign in from a phone.

On an iPad or iPhone the view ends at the top of the on-screen keyboard while you type, and the page stays put: Safari no longer scrolls it to follow the caret. When the keyboard leaves too little room, as on most phones, the session's header, release card and Artifacts strip hide while you type and come back with the keyboard gone, so the box is never under it; the Chat view and the terminal do the same. A log showing its latest message keeps showing it as the box grows a line, the suggestion chip goes or a tray opens, instead of scrolling up and offering "↓ Latest". With the on-screen keyboard, Enter is a new line and **Send** sends. With a hardware keyboard, such as a Magic Keyboard, Enter sends and Shift+Enter is a new line, as on a desktop. A page can't ask which keyboard is in use, so Crow reads it off the screen: a box with focus and no keyboard-sized area covered means a hardware keyboard. A floating (undocked) on-screen keyboard doesn't shrink the visible area, so it counts as a hardware one and Enter sends; use Shift+Enter there for a new line (#1751). The Chat view behaves the same way.

## The Inbox

The **Inbox** lists everything on this machine that waits on you on one board, oldest first, so you can answer it without opening each session (#1714, #1987). It has the sessions under the sidebar's **Needs you** heading, and the same count. Open it from the sidebar's **Inbox** pill, or at `#/inbox`.

- **What can't be answered here.** A terminal session's question, an agent that failed or exited, a review with no verdict, a blocked merge and a stuck rebase each say what is wrong, in crowd's words, with **Open session**.
- **Dismiss** puts away a card with nothing to answer. A merge alert, a failing job and a release record that can't be read go in every browser, and come back only for something new: another number that jumps, a job that succeeded and then kept failing again, another reason ([`crow inbox dismiss`](cli-reference.md#crow-inbox-dismiss)). A session's card [snoozes](automation.md#snooze) it until something new needs you; a review with no verdict is finished. An approval, a dispatch run, a second PR and an approved PR have their own answers instead. An AWS sign-in and a release that waits on you have no Dismiss, because a session is stopped on each. Nor does any card of a session whose agent waits for an approval: Crow won't snooze it until you answer.
- **What a question or approval card shows.** Its kind (Question, Command approval, File change approval, Plan approval, …), its session (its name and **Open session** go to it), the session's ticket, and how long it has waited. A question shows its text, its options with their descriptions and a field for an answer of your own; a request with several questions shows them all at once. An approval shows the whole request, as its row in the timeline does.
- **Answer in place.** **Approve**, **Decline** and the **…** menu work as in the session view. A question takes a pick, or an answer you type (Enter submits), then **Submit answer**. A card leaves once its answer is sent; a send that fails stays, with the reason. A question whose agent restarted while it waited goes to the agent as an ordinary message, or **Dismiss** puts it away. A half-answered question carries over to the session view, and back.
- **The ten-second brief.** The runner's system prompt asks the agent to open every question with a brief for someone who hasn't read the session: what it is working on, what it found that needs your decision, the options and what each costs, and the one it recommends and why. Claude Code itself lists the recommended option first, marked "(Recommended)". A plan opens with a short summary too. How well an agent follows it is up to the model; the question's text shows as the agent wrote it.
- **What it leaves out.** Snoozed sessions, which are under Later; the requests of an agent that exited, which are stale (it has an **Agent exited** card); finished sessions, but for a review with no verdict; and other machines' sessions.
- **The count.** The Inbox pill counts the sessions that wait on you, once each, plus each dispatch run, AWS sign-in, failing job, merge alert and release record that can't be read. On a phone, while a session or board is open, the ☰ that brings the sidebar back carries the same count.
- **Fresh.** The Inbox follows the session list, which `crowd` pushes as requests open and close, and reads a session again only when its requests change. **Refresh** reads every waiting session again.

- **Jobs that keep failing.** A scheduled job that failed at least twice in a row shows as a **Job failed** card with its last error, since when, and **Open job** (Settings → Jobs), until a run succeeds, the job is turned off or you dismiss it ([crow#1980](https://github.com/corveil/crow/issues/1980)). A run that was skipped, or is still running, counts as neither. These cards show whether or not the SDK runtime is on.
- **Repos whose merges cost more than usual.** One **Pipeline** card per repo when a number on the Scorecard is well above that repo's normal, or a held PR got a CI suite nobody asked for, until it recovers ([crow#1982](merge-numbers.md#when-a-number-jumps)). These show without the SDK runtime too.

## Drive it from the CLI

Everything in the view has a verb, so a Manager or a script can drive an SDK session. The [CLI guide](cli-reference.md) has each verb's flags, output and refusals.

```bash
crow send --session <uuid> "Also run the linter before you push."          # steers the running turn
crow send --session <uuid> --queue "Then summarise what changed."           # runs as the next turn
crow approve --session <uuid> --decision accept                             # or always, decline, cancel
crow approve --session <uuid> --decision decline --feedback "Use rg instead."
crow answer-question --session <uuid> --answers '[{"selected":[0]}]'          # option indexes, per question
crow interrupt --session <uuid>                                             # --force kills the agent's processes
crow stop-agent-task --session <uuid> --task <task_id>                     # one background task; --all for every one
crow queue list --session <uuid>
crow set-agent-options --session <uuid> --model default --effort high --permission-mode acceptEdits
```

`crow list-sessions` and `crow get-session` report `agent_runtime` for every session, and for an SDK session its `agent_runner`, `doing_now`, `pending_request`, `running_subagents` and `background_tasks` ([Background work](#background-work)). `crow send` (plain or `--queue`) starts an SDK session's stopped runner first ([Completed and archived sessions](#completed-and-archived-sessions)), and refuses while its runner is starting or reconnecting, the session is archived, or a request is open, and says which.

## Scheduled jobs

A [scheduled job](cli-reference.md#scheduled-jobs) that runs in a repo can run on the SDK runtime. Each run still gets a fresh worktree and session, but no terminal: the session opens in the SDK view, and Crow sends the job's prompts as turns.

```bash
crow agents set --sdk-runtime true --job-runtime sdk   # the default for every job
crow job edit --id <job-uuid> --runtime sdk            # or one job: terminal|sdk|default
crow job get --id <job-uuid> | jq .job.agent_runtime   # null = follows --job-runtime
```

Or in the web: **Settings → Experimental → Scheduled jobs run in**, and each job's **Runtime** in **Settings → Jobs** (shown while the SDK runtime is on).

- **When a run uses it.** Only while the SDK runtime is on, the job (or, when the job says `default`, `--job-runtime`) says `sdk`, and the agent for jobs (`crow agents set --job`) is Claude Code, or Codex or OpenCode where this host can start it ([crow#1875](https://github.com/corveil/crow/issues/1875), [crow#2039](https://github.com/corveil/crow/issues/2039)). With another agent, or one the host check holds back, the run uses a terminal and `crowd`'s log says why. A Codex or OpenCode run due before `crowd`'s first host check has answered waits for it (20 s at most). A Manager job runs on its Manager's runtime instead ([below](#jobs-that-run-in-a-manager)), so it can't pick `sdk`.
- **One prompt, one turn.** The first prompt starts the conversation. Each next prompt goes out only after the last one's turn completed: no fixed gap and no polling a terminal for readiness. A run with three prompts is three turns in one conversation.
- **It finishes with the last turn.** When the last prompt's turn completes, with no approval or question open, the session is marked completed, as a terminal run's is when its agent goes idle.
- **It stops, and stays open, on a problem.** A turn that fails, or one you stop, ends the run: the remaining prompts aren't sent and the session stays active for you to look at or carry on. An open approval or question pauses the run until you answer it; Crow never answers it for you. A run still going after 12 hours is no longer driven.
- **Permission mode.** A run starts in **Auto** when **Run scheduled jobs in auto permission mode** is on (Settings → Jobs), else in **Supervised** (`default`), where tool calls wait for your approval. Since Claude Code 2.1.347, a read-only Bash command with `$`, brackets, a comment, an assignment, a newline or a non-ASCII letter is no longer approved by itself: in Supervised it waits on an approval like any other call, so a Supervised run pauses more often. Crow never starts a run in **Auto-accept edits** or `dontAsk`, where such a call (or, since 2.1.340, an `mv`) would ask or be refused. A Codex run takes the same two: Codex's `auto` (on-request approvals with its auto-reviewer) or `default`, never approvals off with full access. An OpenCode run starts in `default`, whatever that setting says, unless you let OpenCode's jobs [run without asking](#opencode-without-asking).
- **It survives a restart.** Each prompt is sent under a fixed id, `job:<session-uuid>:<n>`, and `crowd` stores a receipt for it. After a `crowd` restart, the run picks up at the first prompt with no receipt and no turn, once the runners are reattached, so no prompt goes out twice. A turn the runner's exit cut short follows [the restart rules](#crowd-restarts-and-runner-crashes): its continuation counts as the prompt's turn.
- **A run keeps its prompts.** The prompts are copied into the run's session when it starts. Editing the job mid-run changes the next run, not this one.
- `crow job run` returns `agent_runtime` (`terminal` or `sdk`) and the run's `terminal_id`, which is `null` for an SDK run. **Run now** in Settings → Jobs (the `run-job` RPC) picks the runtime the same way.
- Turning the SDK runtime off moves a running job's session to a terminal at its next idle moment, like any SDK session; the run's remaining prompts aren't sent. An OpenCode job's conversation doesn't come along, and no terminal opens: run the job again.

### Jobs that run in a Manager

A job with `--manager` runs on the runtime of the Manager it runs in ([crow#1980](https://github.com/corveil/crow/issues/1980)). With a workspace name, each run's fresh Manager gets the runtime new Managers get (`crow agents set --manager-runtime`), unless the job says `--runtime terminal`. An agent with no SDK runtime keeps its terminal, and its jobs are typed in as before.

- **One prompt, one turn,** as above: the next goes out once the last one's turn completed and the Manager is idle. A fresh Manager's first prompt is its first message, behind the workspace brief.
- **The run finishes with its last turn; the Manager stays open.** Until then the job's run history says it is still running, and no other job's run goes into that Manager. A turn that fails makes the run `failed`, with the turn's error. One you stop ends it without a failure.
- **A busy Manager is waited for,** as in a terminal: up to 30 minutes for a scheduled run, then it skips. A run asked for by hand fails at once. A Manager whose runner stopped, or was parked while idle, isn't busy: the prompt starts it.
- **It survives a restart.** Prompt *n* goes in under `job:<run-uuid>:<n>` (a fresh Manager's first under `seed:<session-uuid>`), and `crowd` keeps a small file per run in its data folder. After a restart the run goes on from the first prompt with no receipt and no turn, or ends as failed if `crowd` was down for more than 12 hours. A run whose job was deleted, disabled or retargeted before its first prompt went in is `skipped`.
- **A Manager that no longer exists is replaced,** and the jobs aimed at it stay with the new one: a Settings page opened before the change doesn't put the old one back, and a restart while the new one opens goes on in it. See [Job Commands](cli-reference.md#job-commands).

## Switch back and forth

```bash
crow set-runtime --session <uuid> sdk
crow set-runtime --session <uuid> terminal
crow set-runtime --session <uuid> terminal --force   # interrupts a running turn first
```

Or click the header's **Terminal** / **SDK** pill, or use **Switch to SDK runtime** / **Switch to terminal runtime** in the session menu. Mid-turn, the web asks first and offers **Switch anyway**.

- **The conversation comes along.** Crow stops the agent on one runtime and resumes the same conversation by its id on the other. To the terminal, a managed terminal runs `claude --resume <id>` in the session's permission mode. To the SDK, Crow closes the agent's terminals (Shell tabs stay), waits for them to exit, then starts the runner.
- **So do its earlier turns, the first time.** When a runner starts on a conversation Crow has no turns of yet, as on a session's first switch to the SDK, it reads the earlier turns from Claude Code's transcript before anything else, and the SDK view opens with them: your messages, the replies, thinking, tool calls with their results and subagent rows, each turn folded with how long it took. Nothing reads as working and no approval is open. It reads past compactions, to the conversation's start.
  - **History, not status.** The session's status stays as it was before the switch: idle, with no Completed or Failed badge from a turn that ended in the terminal. The first turn it runs on the SDK sets it.
  - **Bounded.** The newest turns that fit in 1,500 events and 16 MiB come in; a row at the top, "Earlier turns are in the transcript only.", says when older ones were left out. Tool output is capped as it is live.
  - **A subagent of those turns** shows its row, prompt and result; its own steps are in its own transcript, which isn't read, and its thread says so.
  - **Once.** Turns are read back only while Crow has none of the session's: never on a reconnect, a restart or the next switch. Turns you run in a terminal after the session has been on the SDK aren't added when you switch back; they stay in the transcript, and the agent still remembers them.
  - **When the transcript can't be read,** a notice says so, and the session starts anyway, on the same conversation. A transcript that holds Claude's messages but reads as no turns, the sign that a Claude Code update changed how it writes transcripts, gets a notice of its own (code `transcript_format`).
- **One agent at a time.** If the runner fails to start, the session stays on a terminal that resumes the conversation.
- **Refused, with nothing changed,** for `sdk` while the SDK runtime is off, for a job session, an agent other than Claude Code and Codex ([OpenCode](#opencode), [Grok Build](#grok-build) and [Antigravity](#antigravity) don't switch, and the error says why), a Codex thread the other runtime can't resume ([Switch a Codex session](#switch-a-codex-session)), for a session with no conversation yet, and mid-turn without `--force`. Background work counts as mid-turn: stopping the runner would end it ([Background work](#background-work)). `--force` ends it, and records it as interrupted. Managers switch too: see [Managers](#managers).
- **A review** is made safe for the terminal before its agent starts there ([Move a review to a terminal](#move-a-review-to-a-terminal)).
- A completed or archived session switches without opening a terminal. `crow` and the web wait up to 90 seconds for a switch.
- While a session is on the SDK, `crow relaunch-agent` and `crow new-terminal --managed` are refused, so no terminal agent runs next to the runner. `crow handoff-agent` moves the session to the terminal first.

### Turn it all off

```bash
crow agents set --sdk-runtime false
```

Or turn off **Run sessions on the Agent SDK** in Settings → Experimental. `crowd` then moves every SDK session back to a terminal at its next idle moment (and at its next start), resuming each conversation ([OpenCode](#opencode)'s, [Grok Build](#grok-build)'s and [Antigravity](#antigravity)'s aren't resumed there). When it can't finish a move, it sends an **SDK Runtime Fell Back** notification naming the session. A review whose clone can't be made safe for a terminal agent stays on the SDK ([Move a review to a terminal](#move-a-review-to-a-terminal)). New sessions start in a terminal. Your `byKind` choice is kept for when you turn it back on.

## Managers

The primary Manager and extra Managers can run on the SDK runtime too. A Manager on the SDK has no tmux terminal for its agent: it opens in the SDK view (phone layout included), and every input Crow sends it arrives as a turn.

```bash
crow agents set --sdk-runtime true --manager-runtime sdk      # new Managers start on the SDK
crow create-manager --workspace Corveil --runtime sdk --prompt-file brief.md
crow set-runtime --session 00000000-0000-0000-0000-000000000000 sdk   # move the primary over
```

Or in **Settings → Experimental**, set **New Managers run in** to **Agent SDK**. The sidebar's **New Manager** uses that setting.

- **When a Manager runs on the SDK.** Only while the SDK runtime is on, its runtime is `sdk`, and its agent is Claude Code, or Codex or OpenCode where this host can start it ([crow#1875](https://github.com/corveil/crow/issues/1875), [crow#2039](https://github.com/corveil/crow/issues/2039)). A new Manager takes **New Managers run in**; the primary Manager takes it when it is first created, and after that you move it with `crow set-runtime` or its header pill (not an OpenCode one, which [doesn't switch](#opencode)). A Manager on another agent stays in a terminal; a Codex Manager moves between runtimes as a Claude Code one does ([Switch a Codex session](#switch-a-codex-session)). A Codex or OpenCode Manager made with no `--runtime`, the primary included, waits for `crowd`'s first host check when it starts before that check has answered (20 s at most), so it takes the setting too. Where the check says its agent can't start here, it gets a terminal, and `crowd`'s log says why. When the primary Manager's agent setting changes while its runner is still running (a runner outlives `crowd`), that runner finishes its turn and is replaced by one for the new agent, which starts a new conversation. The old agent's conversation id is never recorded on the Manager, neither from the runner nor from its hooks (an SDK session's hooks only refresh the conversation its runner reported), so the new agent never tries to resume it. If the SDK runtime can't start the new agent (one it doesn't run, or a Codex this host can't start), the Manager moves to a terminal running it.
- **A Codex Manager** gets the Manager's gateway rule, as its terminal does. An extra Codex Manager gets the development root as a sandbox writable root, Codex's form of `--add-dir`.
- **An OpenCode Manager** starts in `default`, even while **Manager: auto permission mode** is on, and a notice in the view says so: it asks before each command and edit, unless you let OpenCode's Managers [run without asking](#opencode-without-asking). An extra one works in the development root without being asked about it for being outside its own folder. Crow's terminal plugin is removed from its folder before it starts.
- **Startup and restart.** When `crowd` starts, it first reconnects to the runners a previous `crowd` left running, then starts the SDK Managers that have none, each resuming its conversation by id. `crow restart-manager` stops the primary Manager's runner and starts a new one on the same conversation; a runner that won't stop is reported and left running, not doubled.
- **When a runner won't start.** With the SDK runtime turned off, nothing starts, and each SDK Manager moves back to a terminal at its next idle moment. Otherwise a refused start is tried again a few times, since some refusals clear in a moment (a previous runner still stopping). If it is still refused and none of the Manager's runners may be running, Crow moves the Manager back to a terminal that resumes its conversation, and sends an **SDK Runtime Fell Back** notification. If one may still be running, Crow tells you and leaves the Manager on the SDK, because a terminal on the same conversation would be a second agent. The crash-loop fallback moves a Manager to a terminal too, so the primary Manager stays usable. An OpenCode Manager with a conversation stays on the SDK, stopped, in both cases, since no terminal could resume it: send it a message to try again.
- **Auto mode is kept ([ADR 0004](adr/0004-manager-auto-permission-mode.md)).** A Manager starts in `auto` while **Manager: auto permission mode** is on (the default), else in `default`: the mode its terminal would launch with. Never with permissions bypassed. An extra Manager runs in its own folder and may also use the development root, as its terminal's `--add-dir` allows; no other folder is added. A read outside those, like any request the classifier doesn't allow, arrives as an approval in the SDK view, never answered for you. The gateway, hooks and `CLAUDE_CODE_AUTO_MODE_SERVER` match the terminal launch. A call that auto mode can't check at all is refused, not asked: the runner doesn't set the SDK's `askWhenAutoModeCannotCheck`, because the Corveil gateway forwards the check, so the option would never fire ([#1760](https://github.com/corveil/crow/issues/1760)).
- **Every input path.** These reach an SDK Manager as one queued turn each, with a command id, through the session's input route: `crow send`, `crow todo talk`, `crow todo explore` / `ticket` (a new Manager's brief, or the pointer to a live one), and MCP `explore_todo` and `ticket_todo` (with the same rate limit, audit and opt-out as before). A start from a ticket link reaches no Manager at all ([Starting from a ticket link](automation.md#starting-from-a-ticket-link)).
- **Scheduled jobs that run in a Manager** run on its runtime ([crow#1980](https://github.com/corveil/crow/issues/1980)): see [Jobs that run in a Manager](#jobs-that-run-in-a-manager).
- **Seeded means acknowledged.** A Manager's brief (from `create-manager --prompt`, `todo explore`, an MCP spawn or a `crow:auto` dispatch) is its first message. `seeded: true` means the runner acknowledged that message; it is sent once, however often the Manager restarts. A `warning` points at the session view and `crow send`, since there is no terminal to look at.
- **No terminal-only commands.** Renaming an SDK Manager doesn't type `/rename`, and remote control doesn't apply.
- **Its earlier turns.** A Manager moved to the SDK opens with the turns it ran in its terminal, as a work session does ([Switch back and forth](#switch-back-and-forth)), read from the transcript under its own folder; a Codex Manager's are read back from Codex, as a Codex work session's are ([Switch a Codex session](#switch-a-codex-session)).
- **Flip back.** `crow set-runtime --session <manager-id> terminal` stops the runner, then opens the Manager's terminal with `claude --resume <id>` (a Codex Manager's with `codex resume <thread id>`), in the permission mode the Manager last ran in on the SDK (never with permissions bypassed), as a work session comes back; `sdk` closes that terminal (Shell tabs stay) and starts a runner on the same conversation. With the runtime turned off, every SDK Manager moves back to a terminal at its next idle moment. An agent handoff of an SDK extra Manager moves it to a terminal first; the new agent's brief carries the Manager's recent messages instead of terminal scrollback.

## Background work

Claude can leave work running after its turn ends: a command run in the background, a Monitor, a background subagent, a workflow. Crow tracks each as a task (#1695) and reads the session by it (#1696).

- **What it reads as.** `background_tasks` on `crow get-session`, `list-sessions` and MCP's `get_session_activity` lists the live ones, turn or no turn. A background command, subagent or workflow keeps the session `working`: `doing_now` names it ("1 background command: make", "Running 1 subagent"), `running_subagents` counts its subagents, and there's no `unseen_completion` until the last one ends. Then it reads as the turn's end did, after a 5 s hold for the run Claude Code wakes the agent with to read the end. The agent is at its prompt meanwhile: `agent_state` reads `idle`, so a message starts a run beside the work, and `crow send --wait-ready` and `crow wait --until idle` don't wait on a command that may never end. A job run doesn't complete while one runs: a job that leaves a dev server running stays active, and Crow stops watching it after 12 hours. A Monitor is listed but never holds the session: it reports for as long as it is asked to, so the session reads `done` beside it. Housekeeping tasks Claude Code runs on its own are never listed.
- **Nothing on Crow's side ends it unasked.** The runner's idle stop (a `crowd` upgrade that replaces it) and its 24-hour exit with no `crowd` wait for every listed task, Monitors included, and for the turn Claude Code starts to read a task's end. So does a completed session's 10-minute stop, and `crow set-runtime` refuses as mid-turn. Archiving the session, `crow set-runtime --force`, `crow restart-manager` and a runner crash end it, and it ends as `interrupted`, with the call that launched it.
- **Stopping one.** `crow stop-agent-task --session <id> --task <task_id>` (or `--all`) stops background work and leaves the session running (#1697). The `task_id`s are in `background_tasks`. Once the last one has stopped, the session reads as the turn's end did, and a switch or a completed session's stop goes ahead.
- **Stop ends the turn, not the work.** The runner tells Claude Code that Crow stops background tasks one at a time (the Agent SDK's `perTaskStopAffordance`, #1698), so an interrupt (the view's **Stop**, `crow interrupt`) ends only the turn. Without that declaration Claude Code also stopped every background subagent and workflow on an interrupt. Background commands and Monitors outlived one either way. Force stop still ends everything, and when the runner has to interrupt a turn because `crowd` hasn't stored its events for too long (`journal_full`), it stops background subagents and workflows too, as before.

### In the view

- **The status line, after the turn.** While a task runs and no turn is open, the line above the composer reads "Running · {description} · 3m 12s" for one task, or "Running 2 subagents and 1 command" with the time since the first began. A subagent's newest progress follows as its detail. **Details** and **Stop** (**Stop all** for several) sit on the line. It takes the place of the finished state, shows a Monitor whatever the session's activity says, gives way to a turn while one runs, and goes when the last task ends. A full command line never shows here, in Details or on the sidebar row: a task goes by its description.
- **Details** opens above the line and lists each running task: a command, Monitor or subagent icon, its description, its progress, its time and its own **Stop**. The description links to the call that launched it; a subagent's opens its thread. A task whose launch is older than what the view has loaded has no link (a subagent's thread still opens while its own work is loaded), and such a subagent goes by "Earlier subagent", with its progress under it. A stopped task reads "Stopping…" until it leaves the list. A refusal says why ("This kind of task can't be stopped from here", "It didn't stop within 5 s"). **Stop all** stops every task and never the session.
- **The sidebar row** reads "2 running" while background work runs with no turn open ([The sidebar and the header](#the-sidebar-and-the-header)).

## Completed and archived sessions

- **A completed session still takes your messages**, as a terminal session's agent does after it completes. Send from the SDK view or with `crow send`: if the session's runner has stopped, Crow starts a new one that resumes the same conversation by its id, then delivers the message. The session stays **Completed**. Moving it back to active isn't needed, and doesn't change this.
- **Queued and waiting sends start it too.** `crow send --queue` (or the composer's queue) starts the stopped runner, then queues the message, which goes at once since no turn runs. A paused queue starts nothing: the message waits behind it, as any queued message does. `crow send --wait-ready` doesn't wait on a stopped runner (it would never become idle on its own); it sends, and the send starts it. The CLI and the web UI give `send` 90 seconds, so the runner's start fits.
- **Its runner stops once it is idle.** A completed session's runner keeps running while a turn runs, an approval or question is open, or background work it started still runs ([Background work](#background-work)), and stops after 10 minutes with none of these. Your next message starts it again. Only your own messages do that, and a [child notice](automation.md#child-notices) from one of its children (crow#1831): Crow's prompts (CI, reviews, quick actions), Crow's lines to a completed Manager (Scratch), MCP `send_prompt` and restart recovery never start a completed session's runner. Those to a Manager are refused with a message that says to send it a message or move it back to active.
- **If it crashes mid-turn,** Crow closes what it left open, as for any session, and says "Stopped when the runner exited. Send a message to continue." It doesn't resume the conversation on its own.
- **An archived session takes no messages.** Crow stops its runner at once, and a message is refused with "Session … is archived". Move it back to active (`crow set-status --session <id> active`) to talk to its agent again.

## Parked sessions

Each SDK runner and its `claude` process hold about 350 MB for as long as the session is open. So `crowd` **parks** an open session's runner once it has been idle for 10 minutes: it stops the runner and keeps the conversation, and the next input that must reach the agent starts a new runner that resumes it. Parking is not a state you see: the session reads as idle.

- **Which sessions.** Every SDK session that isn't completed or archived, whatever its status (active, in review), extra Managers included. The primary Manager is never parked, and terminal sessions aren't touched. A completed session keeps its own rule ([Completed and archived sessions](#completed-and-archived-sessions)), and an archived one's runner stops at once.
- **When.** After 10 minutes with nothing going on, the same window as a completed session's stop; there is no separate setting. Crow doesn't park a runner while:
  - a turn runs, or a Stop is on its way;
  - an approval or question is open;
  - background work runs: a background command, a Monitor or a subagent ([Background work](#background-work)), or a daemon or schedule that [Antigravity](#antigravity) left running;
  - the agent scheduled something in its session that hasn't happened yet, which a park would drop with the `claude` process: a `/loop` wakeup (`ScheduleWakeup`) until it is due, or a cron (`CronCreate`) until it is deleted, a one-shot at a plain time has fired, or 30 days have passed, when Claude Code runs a recurring one a last time and expires it. Claude Code keeps every such job in the process only (`CronCreate`'s `durable` has no effect), so one an earlier process armed holds nothing. Crow reads these from the agent's tool calls (from the event store after a `crowd` restart);
  - a message waits in its queue and the queue isn't paused;
  - one of Crow's prompts is on its way to it, or is held for anything but the runner (an open request, the usage limit);
  - its SDK view is open in a browser, for up to 4 hours: after 4 hours idle, an open view no longer keeps it.
- **What wakes it.** Any input that must reach the agent: your message (the SDK view or `crow send`), Crow's prompts (failing CI, a change request, a failed self-review, quick actions, the merge notice, and prompts held before it parked), Crow's lines to a Manager (Scratch) and MCP `send_prompt`. Crow starts a runner that resumes the conversation by its id, then delivers the input once, under the same command id. Reads never wake it: `crow get-session`, `crow list-sessions`, `crow wait`, the sidebar and opening the SDK view leave it parked.
- **Typing starts it early.** When you type a message in the SDK view, Crow starts the parked agent on the second key, so most or all of its start-up is over when you press Send. That saves the most in a session with MCP servers, which Claude Code waits for. Typing sends nothing to the agent or to the model, and the session stays recorded as parked until your message goes.
  - **Only typed keys count.** One stray key, a draft the view restores, a paste, dictation, autofill and a `/` command you are still picking start nothing. `crow send` starts the agent with its message, as before.
  - **Only a session that Crow parked,** with a conversation to resume. A snoozed, paused, completed or archived one, one at its usage limit, and one that the crash limit stopped wait for your message.
  - **If you send nothing, it parks again** 5 minutes after your last key, also with the view open. After that, typing doesn't start it again until a message has gone.
  - **Your hooks and MCP servers start with it.** A `SessionStart` hook can so run without a message being sent, at most once for each message you do send. It runs as the worktree has it now, as it would on your message.
  - **A start that fails costs nothing.** It is only logged, it counts toward no crash limit, and your message starts the agent itself.
  - **Other agents.** Claude Code's runner starts `claude` itself ahead of the message. For Codex, OpenCode, Grok Build and Antigravity, starting the runner already starts the agent and loads its thread, so that is all typing does.
- **What it reads as.** `agent_state` reads `idle`, never `exited`, as for any idle session, and no field or label says it is parked. `crow wait --until idle` returns at once. Only `crowd`'s log says when it parks a runner.
- **What a wake costs.** The new runner starts before the input goes (or while you [type](#parked-sessions)), and `crowd`'s log says how long it took ("the parked SDK runner of session … started in 4.2s"). The first turn after a wake can read the conversation uncached (its usage's `cache_creation_input_tokens`): a 5-minute prompt cache has expired by then, and a 1-hour one may not carry over to the new process.
- **Not a crash.** A park counts toward no crash window, sends no "Continue where you left off." prompt and posts no "Stopped when the runner exited" notice.
- **Across restarts.** The park is kept on the session, so it survives a `crowd` restart: the next `crowd` doesn't start a parked Manager's runner, and the first input afterwards does. A runner that starts clears the park, except one that typing started, which does so with your message. If `crowd` restarts while you type, that runner keeps running and then parks by the 10-minute rule.
- **A snoozed session.** A [snoozed](automation.md#snooze) session's runner parks as soon as nothing in the list above holds it, with no 10-minute wait. Crow's prompts still start it, and it parks again once their turn ends. Those prompts don't end the snooze; your own message does.

## crowd restarts and runner crashes

- **A `crowd` restart or upgrade changes nothing.** The runner keeps going while `crowd` is down, and the next `crowd` reconnects to it. The turn in progress, open approvals and questions are all still live. Events the runner produced meanwhile are kept in its journal and stored when `crowd` is back, so the timeline has no gap.
- **When the runner itself is gone** (it crashed, or the machine rebooted), `crowd` closes what it left open: the turn ends as failed (`runner_exited`), its approvals expire ("The runner stopped before this request was answered."), and an open question stays answerable: you answer it with an ordinary message. Background commands, Monitors and subagents it ran end as interrupted, with the calls that launched them, whether `crowd` saw the runner go or found it gone at its next start. Then Crow resumes the conversation by its id in a new runner.
- **Continuing the cut turn.** If no approval or question was open, Crow then asks the agent to continue, with a message that starts "Continue where you left off." and asks it to check the result of any step that changes something before it repeats it. It does this at most 3 times in 5 minutes, and not for a session that is completed, archived or [set aside with no end time](automation.md#snooze). Otherwise the session says "Stopped when the runner exited. Send a message to continue." To always wait for you instead: `crow agents set --sdk-continue-after-restart false`.
- **A crash loop falls back to the terminal.** Three runner or Claude Code start failures in ten minutes move the session back to the terminal runtime, which resumes the same conversation, and send an **SDK Runtime Fell Back** notification. Crow doesn't move it back to the SDK on its own; see [Troubleshooting](#troubleshooting). An [OpenCode](#opencode) session, a [Grok Build](#grok-build) or [Antigravity](#antigravity) work session, and a review whose clone can't be made safe for a terminal, stay on the SDK runtime, stopped: Crow doesn't resume them or continue the cut turn, also after a restart. A message from you or another session starts them again. Crow's own messages, a [child notice](automation.md#child-notices), an AWS sign-in result and a release card's approval included, wait for that.
- A runner with no `crowd` connected for 24 hours, and nothing running or waiting (background work included), exits on its own.

## Where data lives

| What | Where |
|---|---|
| The conversation | Claude Code's JSONL transcript under `~/.claude/projects/` (or the account's `CLAUDE_CONFIG_DIR`), as for a terminal session. Log sync, handoff and resume read it, and a runner reads it once to show a switched session's earlier turns. Crow never writes it. |
| An OpenCode session's conversation, and Crow's OpenCode sign-ins | `~/.local/share/crow/opencode/` (0700): `crow.db`, which OpenCode writes, and `data/`. Your own OpenCode's data is elsewhere. Crow's sessions don't use it; [log sync](session-log-collector.md#opencodes-databases) and backfill read the sessions in it. |
| A Grok Build session's conversation | Your own Grok's data (`$GROK_HOME`, else `~/.grok`), as from a terminal. |
| An Antigravity session's conversation | Your own Antigravity's data (`~/.gemini/antigravity-cli/`), as from a terminal. |
| Runtime state | `agent-runtime.sqlite` beside `store.json` in Crow's data folder (`~/Library/Application Support/crow/` on macOS): events, items, turns, requests and each session's status row. Owner-only (0600), since it holds full tool inputs. It exists only once the SDK runtime has been on. [The event store](agent-event-store.md) describes it. |
| Per-session settings | `store.json`: the session's runtime, its permission mode, model and effort, and its message queue. |
| Runner files | `~/.local/share/crow/rt/` (0700): per session, `<session-uuid>.sock`, `.json` (the runner's record), `.journal` (events not yet stored) and `.log`, for Antigravity also the pid of the `agy` that has the conversation, plus `bundles/<version>/`, the copy of the runtime each runner runs from. A runner that stops cleanly removes its socket, record and journal; the log stays. |

## Troubleshooting

| Problem | What to do |
|---|---|
| Node missing or too old | `crow agents runtime-status` shows `node.ok: false`, and a start is refused ("No node to run the SDK runtime with."). Install Node 18.14.0 or newer where your login shell finds it, or start `crowd` with `CROW_AGENT_SDK_NODE=/path/to/node`, then **Recheck** in Settings → Experimental. |
| `claude` missing | `claude.found: false`. Install Claude Code, or set `defaults.binaries.claude-code` to its path ([configuration](configuration.md#agent-selection)). |
| `codex` missing or older than 0.171.0 | `codex.found: false`, or `codex.ok: false` with a `codex.problem`, and `harnesses.codex` is false: new Codex sessions stay in a terminal, and `new-session --runtime sdk` or a Codex session's start is refused ("The SDK runtime can't start codex here: …"). Install or update Codex, or set `defaults.binaries.codex`, then **Recheck**. Claude Code sessions are unaffected. |
| `opencode` missing or older than 2.6.7 | `opencode.found: false`, or `opencode.ok: false` with an `opencode.problem`, and `harnesses.opencode` is false: new OpenCode sessions stay in a terminal, and `new-session --runtime sdk` is refused ("The SDK runtime can't start opencode here: …"). Install or update OpenCode, or set `defaults.binaries.opencode`, then **Recheck**. |
| "Crow's OpenCode isn't signed in" | It keeps its own sign-ins, apart from yours. Run the command the message shows ([Sign-in](#sign-in)), then **Recheck**. Ignore it when the workspace has a gateway, or when your OpenCode config holds the provider's key. |
| `grok` missing or too old | `grok.found: false`, or `grok.ok: false` with a `grok.problem`, and `harnesses.grok` is false: new Grok Build work sessions stay in a terminal, and `new-session --runtime sdk` is refused ("The SDK runtime can't start grok here: …"). Install or update Grok Build, or set `defaults.binaries.grok`, then **Recheck**. |
| "Grok Build isn't signed in" | Run `grok login` in a terminal on this machine, then **Recheck**. Ignore it when the workspace has a gateway, or when your Grok config has a model with its own key. |
| A Grok Build session in a gateway workspace won't start, and the message names a file | That Grok config file names an address of its own, which could send requests around the gateway. Remove it, or use a workspace without a gateway. |
| `agy` missing or older than 1.6.1 | `antigravity.found: false`, or `antigravity.ok: false` with an `antigravity.problem`, and `harnesses.antigravity` is false: `new-session --runtime sdk` is refused ("The SDK runtime can't start antigravity here: …"), and so is a session on a ticket. Install or update Antigravity, or set `defaults.binaries.antigravity`, then **Recheck**. |
| "Antigravity isn't signed in" | Run `agy login` in a terminal on this machine, then **Recheck**. Ignore it when you use an API key of your own. |
| An Antigravity session won't start: its workspace has a gateway | Crow can't send Antigravity through a gateway yet. Use another agent, or a workspace without a gateway. |
| "An earlier Antigravity process of this session is still running" | Crow waited for it and it didn't end. Send your message again in a moment. If it stays, end that `agy acp` process yourself. |
| "This Crow's SDK runtime runner can't start codex (it runs claude)" | This Crow's runner doesn't start Codex yet ([crow#1870](https://github.com/corveil/crow/issues/1870)), so there is nothing to install or rebuild: run Codex in a terminal (`--runtime terminal`, or leave `--runtime` off and the default keeps it there). `new-session` says it ("The SDK runtime can't start codex here: …") before creating anything, and Settings → Experimental shows it as a warning beside a working Claude Code. A start that says it adding "Its bundle and versions.json disagree" means the runner's files changed under `crowd`: rebuild with `make daemon`, or reinstall Crow. |
| Claude Code older than the bundle's | `claude.warning` is set and `ready` stays true. Sessions run; update Claude Code when you can. |
| Claude Code older than 2.1.327 | `claude.ok: false` with a `claude.problem`, and `ready` is false: a start is refused ("The SDK runtime can't run on this host: Claude Code … is older than 2.1.327…"). Update Claude Code, then **Recheck** in Settings → Experimental. |
| Bundle missing or the wrong protocol | `bundle.present: false`, or a `bundle.problem`: `crowd` and its runtime bundle come from different builds. Rebuild with `make daemon` (it needs `npm`), or reinstall the release. A runner left by an older `crowd` finishes its turn, then a new runner resumes the conversation. |
| Signed out | `crow agents auth-status` shows `signed_in: false` for the session's account. Sign in from Settings → Integrations → Claude Code, or run `claude auth login` yourself. |
| A runner that won't start, or keeps exiting | Read its log, `~/.local/share/crow/rt/<session-uuid>.log`: the runner's and Claude Code's own output. `crowd`'s log (`~/Library/Logs/crow/crowd.log` under autostart) has an `agent runner for <session-uuid> …` line for each start, reconnect and exit. |
| A review stays on the SDK after you turn the runtime off, or after a crash loop: "Crow couldn't make this review's clone safe for a terminal agent…" | Something in the clone stops the re-strip, such as a `.claude` committed as a symlink. Crow won't start a terminal agent there. Remove the symlink with `rm` (it isn't followed), or end the review. |
| A review won't start on the SDK: "Crow couldn't build this review's runner options…" | `crowd` had no user-only settings sources for the review's runner, so it refused to start one that could load the clone's config. Restart Crow; if it persists, run `crow set-runtime --session <review-uuid> terminal` and report it. |
| A review won't start on the SDK: "The SDK runtime bundle is older than crowd…" | The runner didn't report applying the review's settings sources, so it could have loaded the clone's config; Crow stopped it. Rebuild with `make daemon`, or reinstall the release. |
| No `mcp__claude-in-chrome__*` tools in an SDK session | Turn on Chrome's **Enabled by default** (`/chrome` in a terminal `claude`), check the extension is connected and the account signs in with a Claude subscription, then restart the runner: `crow set-runtime --session <uuid> terminal`, then `sdk`. Reviews never get them ([Claude in Chrome](#claude-in-chrome)). |
| The session fell back to the terminal | That was the crash-loop fallback. Fix what the runner log shows, then `crow set-runtime --session <uuid> sdk` moves it back, same conversation. |
| "Claude ended this conversation." | Claude closed the conversation itself, which it does after sustained abuse or when asked to, and Claude Code sends nothing more for it. Start a new session, or send `/clear` to go on in this one with an empty conversation. |
| "Agent not responding to Stop" | Use **Force stop**, or `crow interrupt --session <uuid> --force`. The session stays on the SDK, ready for your next message. |
| A message is refused | The runner isn't attached yet (starting or reconnecting), an approval or question is open (answer it first, or send with `--queue`), or the session is archived (move it back to active). |
| Turn it all off | `crow agents set --sdk-runtime false`. Every SDK session moves back to a terminal at its next idle moment; `crow list-sessions \| jq '.sessions[] \| select(.agent_runtime == "sdk") \| .name'` lists any still waiting to move. |

## Not in v1

- **Plan mode's own plan card, and checkpoints with rewind.** A session can plan, and its plan arrives as an approval (Keep planning or Approve), but there is no plan card that follows it, and no rewind.
- **Moving an OpenCode session between the runtimes.** It is [refused](#opencode), since the two keep their conversations in separate databases. Moving a Grok Build or an Antigravity session is refused too, for now.
- **Grok Build and Antigravity reviews, job runs and Managers.** They run in a terminal.
- **Antigravity through a gateway.** It needs a relay that speaks Gemini's format, and a gateway that takes it.
- **Other agents.** The SDK runtime runs Claude Code, Codex, OpenCode, Grok Build and Antigravity only. Muse Code is a [no for now](agent-harness-matrix.md#muse-code-no-for-now-2026-12-29), and Grok Build is to replace Cursor ([ADR 0050](adr/0050-terminal-only-agents-verdicts.md), [crow#2035](https://github.com/corveil/crow/issues/2035)).
- **Signing Codex, OpenCode, Grok Build or Antigravity in from Crow.** Codex signs in with `codex login`, Grok Build with `grok login`, Antigravity with `agy login`, and Crow's OpenCode with the command Crow shows: Crow shows the state and never starts a sign-in.
- **Rewind.** A Codex thread can't be rolled back from Crow ([crow#1637](https://github.com/corveil/crow/issues/1637)).
- **Auto-compact.** Crow's opt-in compaction before the prompt cache expires ([context-compaction.md](context-compaction.md)) skips SDK sessions.

## Check it works

The checks to run after a release, in the [ticket standard's format](ticket-standard.md#acceptance-and-verification). Agent checks only read; the human checks turn the feature on and use it.

- **The runtime is off by default**
  - needs: `agent`
  - how: `crow agents list | jq .agents.sdk_runtime.enabled`, on a Crow where nobody turned it on
  - expect: `false`
- **This host can run it**
  - needs: `agent`
  - how: `crow agents runtime-status --refresh | jq '{ready, node: .node.ok, claude: .claude.ok, bundle: .bundle.present}'`
  - expect: all four `true`, on a host with Node 18.14.0 or newer and Claude Code installed
- **Sign-in status reads without a credential**
  - needs: `agent`
  - how: `crow agents auth-status | jq '.accounts[] | {name, signed_in, label}'`
  - expect: one entry per Claude account, with `signed_in` and a `label` such as "Claude Max Subscription"; no token or key anywhere in the output
- **The spike's asset is gone**
  - needs: `agent`
  - how: `curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1:8787/chat-sdk.js`
  - expect: `404`, while the same request for `/chat.js` returns `200`
- **Turn it on and start a session**
  - needs: `human`
  - how: `crow agents set --sdk-runtime true --work-runtime sdk`, then from a Manager `/crow-workspace <issue-url>`
  - expect: the session opens in the SDK view, its sidebar row shows **Working** with a timer, and the agent's reply streams in
- **Approve and answer from the view**
  - needs: `human`
  - how: in an SDK session in **Supervised** mode, ask for a change that needs a command, then approve it from the bar above the composer; ask the agent to ask you a question with options
  - expect: the row shows Approved and the command runs; the question panel takes a pick and the agent continues with it
- **The `/` menu lists and runs skills**
  - needs: `human`
  - how: in an SDK work session, type `/` in the composer, narrow the list, pick one of your skills, add an argument and send; then type `/compact` and send
  - expect: a list of skills, commands and built-ins appears and narrows as you type; picking puts `/name ` in the box; the agent runs the skill rather than replying to the literal text; `/compact` shows "Compacting the conversation." then "Conversation compacted."
- **The sidecar asks for suggestions**
  - needs: `agent`
  - how: `gh api "repos/corveil/crow/contents/Packages/CrowDaemon/agent-runtime/runner-core.mjs?ref=<tag>" -H "Accept: application/vnd.github.raw" | grep -n promptSuggestions`
  - expect: `promptSuggestions` in `runnerQueryOptions`, on unless crowd's `start` sends `prompt_suggestions: false`
- **A suggestion shows after a reply**
  - needs: `human`
  - how: in an SDK session, send a message and wait for the reply to finish, leaving the box empty
  - expect: a gray suggested message in the box. Tab or Option+click turns it into real text, and typing hides it.
- **The setting turns it off**
  - needs: `human`
  - how: clear **Suggest your next message** in Settings → Experimental, then finish another turn in a session whose runner started after the change
  - expect: no gray suggestion
- **Stop works**
  - needs: `human`
  - how: during a long turn, click **Stop**
  - expect: the turn ends as stopped within about 10 seconds, or **Force stop** appears and ends it
- **An SDK review loads nothing from the PR**
  - needs: `human`
  - how: `crow agents set --sdk-runtime true`, then `crow start-review --url <pr-url> --runtime sdk` for a PR whose head has a `CLAUDE.md` and a `.claude/settings.json` hook
  - expect: the review opens in the SDK view, posts its review, and the hook never runs; `crow set-runtime --session <review-uuid> terminal` then resumes it in a terminal
- **An SDK session gets Claude in Chrome**
  - needs: `human`
  - how: with Chrome's **Enabled by default** on and the extension connected, start an SDK Manager and ask it to run `ToolSearch` with `select:mcp__claude-in-chrome__tabs_context_mcp`, then call that tool
  - expect: the tool loads and lists a tab group; with **Enabled by default** off, a new SDK session has no Chrome tools and starts normally
- **Switch back, same conversation**
  - needs: `human`
  - how: click the header's **SDK** pill and confirm, then send `/status` in the terminal that opens
  - expect: a terminal runs `claude --resume` on the same conversation, with the earlier messages in its history
- **A switched session shows its earlier turns**
  - needs: `human`
  - how: in a terminal session that has run a few turns (one with a tool call), click the header's **Terminal** pill and confirm the switch to the SDK
  - expect: the SDK view opens with those turns, each folded as "Worked for …" with its final reply outside, nothing reads as working, no "No messages yet", and the sidebar row shows no Completed or Failed badge; a new message then runs as the next turn, and the earlier turns aren't shown twice after `crow set-runtime --session <uuid> terminal` and back to `sdk`
- **A crowd restart keeps the turn**
  - needs: `human`
  - how: during a long turn in an SDK session, quit and reopen Crow (or restart `crowd` however you run it)
  - expect: the timeline picks up where it was and the turn finishes, with no duplicate messages
- **A scheduled job runs on the SDK, one turn per prompt**
  - needs: `human`
  - how: with the SDK runtime on, `crow job add --name sdk-job-check --workspace <ws> --repo <owner/repo> --interval-seconds 86400 --prompt "Reply with the word one." --prompt "Reply with the word two." --runtime sdk`, then `crow job run --id <job-uuid>`
  - expect: the output has `agent_runtime: "sdk"` and `terminal_id: null`; the session opens in the SDK view with two turns, the second sent after the first finished; the session is marked completed after the second
- **An SDK Manager takes work**
  - needs: `human`
  - how: `crow agents set --manager-runtime sdk`, then `crow create-manager --workspace <ws> --prompt "Say hello, then wait."`, then `crow send --session <manager-id> "/crow-workspace <issue-url>"`
  - expect: `create-manager` answers `"agent_runtime": "sdk", "seeded": true` and the Manager opens in the SDK view with the prompt as its first message; it runs `/crow-workspace` as a new turn; `crow list-terminals` shows no agent terminal for it
- **The doc works from scratch**
  - needs: `human`
  - how: on a Mac with Crow from the release, follow this page from [Turn it on](#turn-it-on) through [Switch back and forth](#switch-back-and-forth)
  - expect: every command works as written, an SDK work session starts, and switching it back to the terminal resumes the same conversation
