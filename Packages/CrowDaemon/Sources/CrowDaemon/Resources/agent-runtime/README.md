# Agent SDK runtime bundle (generated)

`scripts/build-agent-runtime.sh` writes the files next to this one from `Packages/CrowDaemon/agent-runtime/`. They are gitignored; this README is committed so `swift build` works without npm.

- `agent-runtime.mjs`: the sidecar and the Claude Agent SDK, bundled into one ESM file. `crowd` runs it with the host's `node`.
- `versions.json`: `protocol`, `sdk_version`, `claude_code_version` and `node_min`.
- `THIRD_PARTY_LICENSES/`: the licence file of every third-party package in the bundle.

`crowd` finds them through `AgentRuntimeBundle` (`Bundle.module`, subdirectory `agent-runtime`), or in `CROW_AGENT_RUNTIME_DIR` in development. See `Packages/CrowDaemon/agent-runtime/README.md`.
