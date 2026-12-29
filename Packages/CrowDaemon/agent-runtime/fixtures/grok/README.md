# Grok Build recordings

Raw ACP traffic between a small test client and a real `grok agent stdio`, recorded on 2026-12-28 and 2026-12-29 for [#2040](https://github.com/corveil/crow/issues/2040). They are for the shared ACP client's tests ([#2041](https://github.com/corveil/crow/issues/2041)). `acp-recordings.test.mjs` plays them through its bridge.

- **Folders:** `recordings/<grok version>/<scenario>.ndjson`. 1.0.122 is the 1.x engine and 2.0.31 is the 2.x ("unified") one.
- **Format:** the same line types as `fixtures/codex/transcripts/`. A header says what the scenario does. After it, `expect_outbound` is a frame the client sent, `emit_inbound` a frame Grok sent, and `runtime_exit` its end. `at_ms` counts from the first frame.
- **The model was a scripted stand-in** on loopback, so what the agent says is the script's and the token counts are made up. Grok was signed out.
- **What was replaced:** scratch paths (now `/scratch` and `/tmp`), the host name, and the agent and instance ids. Session, turn and event ids are as recorded. The key in the client's environment was a fake one.
- **`/Users/admin/…` in 1.0.122's frames** is from xAI's build machine. Grok sends it.

- **`plan-mode` differs between the versions.** On 1.0.122 the agent finishes a plan, and the client refuses `_x.ai/exit_plan_mode`. On 2.0.31 the recording ends at the refused edit, so that request isn't in it.

## Making them again

No script in the repo makes these, unlike the Codex and OpenCode ones. They came from throwaway scripts, which are gone. To record a new version:

- Give the binary a `HOME` of its own, so that a real `~/.grok` is never touched.
- In that home's `.grok/config.toml`, set `[models] default` to a `[model.<name>]` entry with a loopback `base_url`, `api_backend = "chat_completions"` and `env_key`, and put a made-up key in that variable. Grok then needs no sign-in. Also set `auto_update = false` under `[cli]`.
- Serve scripted streaming replies at that address. Answer the request that carries the `session_title` tool separately, or it uses up a reply meant for the turn.
- Take the names and arguments of the tools the script calls from the `tools` list in Grok's own request. They weren't the same in each setup: a command was `Shell` in some and `run_terminal_command` in others.
- Allow more than 60 seconds for 2.x to start on a busy Mac.

What these runs showed is in [the harness matrix](../../../../../docs/agent-harness-matrix.md#grok-build-over-acp-probed-2026-12-29).
