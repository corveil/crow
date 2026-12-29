# Antigravity recordings

Raw ACP traffic between a small test client and a real `agy acp`, recorded on 2026-12-29 for [#2043](https://github.com/corveil/crow/issues/2043). `antigravity-profile.test.mjs` plays them through [Antigravity's profile](../../README.md#the-antigravity-profile-crow2044), and `scripts/write-antigravity-runner-goldens.mjs` writes the `antigravity-*.json` goldens from them.

- **Folders:** `recordings/<agy version>/<scenario>.ndjson`, the same 14 scenarios on 1.6.1 and 1.6.5.
- **Format:** the same line types as `fixtures/grok/recordings/`. A header says what the scenario does. After it, `expect_outbound` is a frame the client sent, `emit_inbound` a frame `agy` sent, and `runtime_exit` its end. `at_ms` counts from the first frame.
- **The model was a scripted stand-in** on loopback, so what the agent says is the script's and the token counts are made up. `agy` was signed out.
- **What was replaced:** scratch paths (now `/scratch` and `/tmp`). In `auto-compaction`, a long run of `pad pad pad` in the prompts was cut to a few words. In `gateway`, the list of the command's parent processes was cut after `agy` itself. Session, message and tool call ids are as recorded. The gateway's key was a fake one.
- **`two-clients`** is the second of two processes on one conversation. The first one's traffic isn't here.

## Making them again

No script in the repo makes these. They came from throwaway scripts, which are gone. To record a new version:

- Give the binary a `HOME` of its own, so that a real `~/.gemini` is never touched, and set `AGY_CLI_DISABLE_AUTO_UPDATE=true`.
- In that home's `.gemini/antigravity-cli/settings.json`, set `"modelProvider": "gemini"`. Put a made-up key in `GEMINI_API_KEY` and a loopback address in `GOOGLE_GEMINI_BASE_URL`. `agy` then needs no sign-in. For `gateway`, set `AGY_LLM_GATEWAY_URL` and `AGY_LLM_GATEWAY_API_KEY` instead.
- Serve scripted replies there in Gemini's `streamGenerateContent` format, and a list of models at `/v1beta/models`.
- Take the names and arguments of the tools the script calls from the tool list in `agy`'s own request.
- An automatic compaction can be forced with `AGY_CLI_AUTO_COMPACT_OVERRIDE`.
- Auto mode isn't offered with an API key. It is through a gateway, and on a signed-in account.

What these runs showed is in [the harness matrix](../../../../../docs/agent-harness-matrix.md#antigravity-over-acp-probed-2026-12-29).
