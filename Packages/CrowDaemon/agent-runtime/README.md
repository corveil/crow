# Agent SDK runtime sidecar

crow#1615, part of the SDK runtime epic (crow#1612). First built as the crow#1524 spike ([ADR 0033](../../../docs/adr/0033-agent-sdk-chat-typescript-sidecar.md)).

`crowd` starts one `node agent-runtime.mjs` per Crow session that runs on the Claude Agent SDK, and talks to it over stdio:

- **stdout** starts with one `hello` line, then carries one JSON event per line:
  - `{"type":"hello","protocol":1,"sdk_version":"…","node_version":"v…"}` comes first. `crowd` reads it before it sends any command, and refuses and kills a sidecar whose `protocol` differs from the bundle's `versions.json`.
  - The kinds Web Chat already renders: `user`, `assistant`, `tool_call`, `tool_result`, `turn_end`, `notice`.
  - The SDK's own: `ready`, `delta`, `permission`, `question`, `resolved`, `error`, `exit`, `command_error`.
- **stdin** carries one JSON command per line:
  - `{"op":"message","text":…}`
  - `{"op":"respond","request_id":…,"behavior":"allow"|"deny","message"?,"answers"?}`
  - `{"op":"interrupt"}`

`bridge.mjs` holds the logic: the `query()` options, SDK messages to events, and `canUseTool` to `permission` / `question` and back. `PROTOCOL_VERSION` lives there too; it is the runtime event contract's version (`AgentRuntimeProtocol.version`, [ADR 0035](../../../docs/adr/0035-sdk-runtime-for-claude-sessions.md)), and a Swift test fails if the two differ. `sidecar.mjs` is the stdio entry point.

The options match the terminal agent (the `claude_code` prompt; user, project and local settings) with one exception: **hooks are off** (`settings: {disableAllHooks: true}`). Crow's hooks live in the worktree's `settings.local.json` and name the Crow session, so an SDK turn would otherwise repoint the session's recorded conversation at the SDK one. Request ids are unique per sidecar.

## What it runs, and as whom

- **Node 18.14.0 or newer** on the host. Crow does not ship Node; `crowd` checks the version at startup (`crow agents runtime-status`).
- **The operator's own Claude Code.** `crowd` always passes `--claude` (from the Claude agent's resolved binary, so `defaults.binaries` applies). The SDK is installed with `--omit=optional`, so it has no `claude` of its own.
- **Sign-in** is whatever that `claude` already uses: an SDK session runs under the same login as a terminal session (see ADR 0035).
- **Environment.** `crowd` builds the child's environment with `AgentRuntimeEnvironment` (CrowEngine). It starts from `claudeProcessEnvironment(account:)` (crow#1616): the login-shell environment without a parent Claude Code session's variables, `CLAUDE_CODE_ENTRYPOINT=crow` unless Claude's settings set it, and `CLAUDE_CONFIG_DIR` for a workspace's own Claude account (never `HOME`). Then `CROW_SESSION_ID` and `CROW_ARTIFACTS_DIR`, the OTEL variables when Crow's receiver is up, and the workspace gateway rule that the terminal launch applies. Gateway header values never enter the environment; Claude Code reads them from the worktree's `.claude/settings.local.json`. The sidecar strips the same parent-session list again (`INHERITED_SESSION_VARS`; a Swift test keeps the two equal).

## Probe mode

`node agent-runtime.mjs --probe --claude <path>` (crow#1616) tells `crowd` which Claude account an environment signs in as, for `crow agents auth-status` and Settings → Integrations. It writes `hello`, then one line, and exits:

```json
{"type":"probe","ok":true,"account":{"email":…,"organization":…,"subscription_type":…,"token_source":…,"api_key_source":…,"api_provider":…},"usage":{"rate_limits_available":true,"rate_limits":{…}}|null}
```

It runs one isolated `query()`: `persistSession: false`, user / project / local settings with `disableAllHooks`, no tools (`allowedTools: []`), no MCP servers (`mcpServers: {}`, and `strictMcpConfig` unless a managed MCP config exists, which forbids it), the child's stderr ignored, and `ENABLE_CLAUDEAI_MCP_SERVERS=false`, `CLAUDE_CODE_AUTO_CONNECT_IDE=0`, `CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL=1` and `MISE_OFFLINE=1` in its environment. The prompt never yields, so no message is sent and no model request is made. It reads `initializationResult().account`, then, only if the query has the SDK's experimental usage method, its plan rate limits (`skipBehaviors: true`, 4 s limit). The whole probe stops after 25 s (`{"ok":false,"error":…}`).

## Build

`scripts/build-agent-runtime.sh` (run by `make daemon` and `scripts/package-release.sh`):

1. runs `npm ci --no-audit --no-fund --omit=optional` here;
2. bundles `sidecar.mjs` with esbuild into one ESM file, `Packages/CrowDaemon/Sources/CrowDaemon/Resources/agent-runtime/agent-runtime.mjs`;
3. writes `versions.json` beside it (`protocol`, `sdk_version`, `claude_code_version`, `node_min`);
4. copies the licence file of every third-party package in the bundle into `THIRD_PARTY_LICENSES/`;
5. fails if any output file is Mach-O;
6. runs the built `agent-runtime.mjs` as `crowd` starts it, and fails unless it says `hello` first, with this build's protocol and SDK version, and exits 0. esbuild can defer a failure to run time (a bundled package's `require()` of a non-built-in module), so this is what proves the shipped file starts. CI also builds and runs it on Node 18.14, the floor.

The generated files are gitignored. Without `npm`, or when `npm ci` fails (offline), `make daemon` warns once and still builds `crowd`, which keeps the bundle it had or reports "bundle missing". A node older than 18.14 skips step 6 with a warning. A release build (`--require`) fails in all three cases instead.

In development, `CROW_AGENT_RUNTIME_DIR` points `crowd` at another folder holding `agent-runtime.mjs` and `versions.json`, like `CROW_WEB_DIR` for the web UI.

## Run it (the chat spike)

The crow#1524 chat spike still drives this sidecar until crow#1632 removes it. Start a `crowd` from this branch *instead of* your usual one (quit Crow first; two crowds share the store, the tmux cockpit and the dev root's scaffolding):

```bash
make daemon                                         # builds the bundle too
CROW_AGENT_SDK_SPIKE=bundled .build/debug/crowd     # the shipped bundle
CROW_AGENT_SDK_SPIKE="$PWD/Packages/CrowDaemon/agent-runtime" .build/debug/crowd   # from source (npm ci here first)
```

Then turn on Chat view (`crow ui set --chat-view true`), open a Claude work session, switch it to **Chat** once (that is when the browser asks `crowd` whether the spike is on), and pick **SDK** in the header's **Terminal | Chat | SDK** toggle.

## Tests

- `npm ci --no-audit --no-fund --omit=optional && npm test` here runs `bridge.test.mjs`: the bridge against a fake `query()` (streaming, approval, question, deny, interrupt and errors), probe mode's isolated options, environment, usage and deadline, and the real `sidecar.mjs` for its `hello` line. No network. CI runs it on Node 22 and on Node 18.14.
- `bash scripts/build-agent-runtime_test.sh` tests the build script's licence and Mach-O checks.
- `swift test --package-path Packages/CrowDaemon --filter AgentRuntimeBundle` tests how `crowd` finds the bundle and checks the handshake.
- `swift test --package-path Packages/CrowDaemon --filter AgentSDKSpike` runs `crowd`'s half of the spike (a fake launcher, plus `/bin/sh` standing in for node).
- `CROW_LIVE_AGENT_SDK=1 swift test --package-path Packages/CrowDaemon --filter AgentSDKSpike` also runs one real turn through this sidecar. It calls the model and costs a few cents.
- `node Packages/CrowDaemon/web-tests/chat-sdk.test.js` runs the web UI's SDK mode in jsdom.
