# Codex app-server protocol schema (vendored)

Generated; don't edit by hand. `schema.json` is the part of Codex's JSON schema for `codex app-server` that Crow's runner uses (crow#1869), cut from the bundle `codex app-server generate-json-schema --experimental` writes (`codex_app_server_protocol.schemas.json`) at the tag in its `x-crow.source`:

- **Tag:** `rust-v0.171.0`, the oldest Codex Crow runs on the SDK runtime (`CODEX_VERSION_FLOOR` in `codex-app-server.mjs`; ADR 0042 set the floor, crow#1870 moved it from 0.166.0). Vendoring at the floor means every frame the runner sends is one every accepted Codex reads. What newer Codex adds arrives through the client's tolerant decoding, never through this file.
- **What's kept:** the methods in `RUNNER_METHODS` (`scripts/refresh-codex-schemas.mjs`), their params, results and notifications, and every definition those reach. `x-crow.methods` lists them by kind; `x-crow.allMethods` lists every method the tag defines, so the tests can tell a method Crow doesn't vendor from one Codex never had.
- **Experimental fields too** (`x-crow.source.experimental`). The runner sends some: `turn/start`'s `additionalContext` carries Crow's brief (ADR 0042, decision 5), and the client initializes with `experimentalApi`. Codex's published files leave them out, so this one comes from the official rust-v0.171.0 release binary (`--codex … --experimental`), not from GitHub.

`x-crow.source.sha256` is the generated bundle's hash, so a refresh from the same tag changes nothing.

## Refreshing

```sh
node scripts/refresh-codex-schemas.mjs                 # the default tag, from GitHub
node scripts/refresh-codex-schemas.mjs --tag rust-vX.Y.Z
node scripts/refresh-codex-schemas.mjs --codex /path/to/codex [--experimental]
```

The vendored file is the `--experimental` one: run the release binary of the floor's tag with `CODEX_HOME` pointed at an empty folder (generating the schema reads no account and calls no model).

Run from `Packages/CrowDaemon/agent-runtime`. Moving the tag means moving the floor: `codex-app-server.test.mjs` fails unless the tag, `DEFAULT_TAG`, `PROTOCOL_TAG` and `rust-v` + `CODEX_VERSION_FLOOR` agree, and unless `KNOWN_SERVER_NOTIFICATIONS`, `KNOWN_SERVER_REQUESTS` and `KNOWN_ENUMS` match the schema. A method the runner starts to send or answer goes in `RUNNER_METHODS` first: the tests refuse a transcript's request that isn't vendored. A notification the runner doesn't read is checked only for being one the tag defines.

## Licence

Codex is Copyright 2025 OpenAI, under the Apache License 2.0. `LICENSE` and `NOTICE` are upstream's, fetched at the same tag. The files are used in tests only and never bundled.
