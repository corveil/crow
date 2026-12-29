# Grok Build recordings

Raw ACP traffic between a small test client and a real `grok agent stdio`, recorded on 2026-12-28 and 2026-12-29 for [#2040](https://github.com/corveil/crow/issues/2040). They are for the shared ACP client's tests ([#2041](https://github.com/corveil/crow/issues/2041)). No test reads them yet.

- **Folders:** `recordings/<grok version>/<scenario>.ndjson`. 1.0.122 is the 1.x engine and 2.0.31 is the 2.x ("unified") one.
- **Format:** the same line types as `fixtures/codex/transcripts/`. A header says what the scenario does. After it, `expect_outbound` is a frame the client sent, `emit_inbound` a frame Grok sent, and `runtime_exit` its end. `at_ms` counts from the first frame.
- **The model was a scripted stand-in** on loopback, so what the agent says is the script's and the token counts are made up. Grok was signed out.
- **What was replaced:** scratch paths (now `/scratch` and `/tmp`), the host name, and the agent and instance ids. Session, turn and event ids are as recorded. The key in the client's environment was a fake one.
- **`/Users/admin/…` in 1.0.122's frames** is from xAI's build machine. Grok sends it.

What these runs showed is in [the harness matrix](../../../../../docs/agent-harness-matrix.md#grok-build-over-acp-probed-2026-12-29).
