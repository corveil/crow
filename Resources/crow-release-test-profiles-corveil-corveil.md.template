# Corveil release-test profile

The product knowledge `/crow-release-test` needs for `corveil/corveil`: hosts, auth, read endpoints, safe test-object recipes, waits, and what must never change on the real org. Learned in the v0.5.25 pass and read at that tag. Routes change between releases, so for anything new check the tag's own OpenAPI output (`corveil openapi`, which prints YAML) and the handlers, at the tag.

Helpers live beside this file in `profiles/corveil-corveil/` (below, `P` = `.claude/skills/crow-release-test/profiles/corveil-corveil`):

| File | What |
|---|---|
| `api.py` | HTTP on curl. The key goes through a curl config on stdin, never argv; `redact()` hides it in anything printed. Parses SSE and skips the proxy's `Connection Established` block. |
| `testobjs.py` | Test key, key-scoped guardrails, and a `TEST` custom role with the standing test member moved onto it. Ids are written to a state file at once, there's the 75 s wait, cleanup runs in `finally` (members back first, then roles archived), and `left()` lists again. |
| `mcp_client.py` | A minimal MCP JSON-RPC client for `/mcp` and per-connector endpoints, with header variants. |
| `workers.py` | Claims a worker run before the fleet does, then drives it with the run token. |

## Domains

- **App, API, model gateway and MCP:** `https://corveil.io`. The UI lives under `/ui/dashboard/...`.
- **Marketing site and docs:** `https://corveil.com` (`/docs/...`). Case writers put docs on corveil.io last time; check every URL.
- **Staging:** `staging.dev.corveil.io`. It didn't resolve on 2026-12-10; probe it in preflight before routing anything to `staging`.

## Release facts

- **Prod runs the tag:** `curl -s https://corveil.io/api/version` returns `{version, commit, built_at}`. `version` must equal the tag, and `commit` must match `git -C {clone} rev-parse {tag}^{commit}`. `/auth/status` is public.
- **The release's own CLI**, not the one on PATH (in v0.5.25 the PATH copy was a July build missing whole verb groups):

  ```bash
  gh release download {tag} -R corveil/corveil-releases -p 'corveil-darwin-arm64' -p checksums.txt -D D/cli
  ```

  Then, from `D/cli`: `shasum -a 256 -c checksums.txt --ignore-missing`, `chmod +x corveil-darwin-arm64`, and `./corveil-darwin-arm64 --version`. It needs `dangerouslyDisableSandbox: true` (in the sandbox it fails with `x509: OSStatus -26276`).
- **The release run:** `gh run list -R corveil/corveil --workflow release-orchestrator.yml`, then `gh run view {id} --json jobs` and `--log-failed`. A skipped migrate step or a failing post-deploy smoke shows up there.
- **Playwright** for tier 2: `PLAYWRIGHT_PATH={clone}/ui/node_modules/playwright`, under Node 22 or newer.

## Auth

- The key is the operator's own corveil CLI login: `~/.config/corveil/config.json`, `profiles[default_profile] = {url, api_key}`. Inspect that file's *shape* only, with values blanked; never print it. `api.py` reads it and passes the key to curl on stdin.
- Other profiles in that file belong to other orgs. Using them, even read-only, needs the operator's explicit OK; the auto-mode classifier blocks it as unauthorized access.
- The org id and a test team id come from the operator (Phase 0 survey) or `GET /api/keys` / the CLI; record them in `release.json` under `access`, not here.

## Surfaces

| Surface | Headers |
|---|---|
| `/api/...` | `Authorization: Bearer <key>` |
| `/mcp`, `/mcp/{slug}/mcp` | Bearer, plus `Accept: application/json, text/event-stream` and `MCP-Protocol-Version: 2025-06-18`. Modern 2026-07-28 requests also carry `Mcp-Method` / `Mcp-Name`. Stateless (no `Mcp-Session-Id`); replies may be SSE. |
| `/v1/messages` | `x-api-key: <key>` and `anthropic-version: 2023-06-01` (`api.req(..., auth='x')`) |
| `/v1/chat/completions` | Bearer |
| `/v1/responses` | `Authorization` carries the **provider** token (a dummy `Bearer sk-TEST-not-a-real-key` is enough for refusal tests); the Corveil key goes in `X-Corveil-Key`. The model must be enabled for the org. A Corveil key in `Authorization` gets 401 "Authorization carries a Corveil credential". |
| worker-run endpoints | The **run token** from claiming the run (`workers.py`). A normal key gets 401, and so do the `corveil worker-run …` CLI verbs. |

## Read endpoints

- Guardrails `GET /api/guardrails`; keys `GET /api/keys`; logs `GET /api/logs?api_key_id=&since=&limit=` and `GET /api/logs/{id}` (bodies; the daily body-capture budget can run out).
- MCP servers `GET /api/mcp/servers` (with PQ TLS badges) and `GET /api/mcp/servers/{id}/logs` (no CLI op; use `api.py`).
- Per-user OAuth: `GET /api/mcp/me/oauth-tokens`, `GET /api/mcp/servers/{id}/user-tokens`, `GET /api/mcp/servers/{slug}/oauth/status`. Disconnecting is the operator's, in Profile → Connected accounts.
- OAuth client apps `GET /api/oauth/apps`; provider credentials `GET /api/provider-credentials`.
- Worker runs `GET /api/worker-runs?claimable=true&kind=action`.
- Who a session is: `GET /auth/me` (in a browser tab, per window), which carries the session's capability list. Roles: `GET /api/roles?include_archived=true`. Members: `GET /api/organizations/{org}/memberships` (no params: the whole roster, under `members`).
- The CLI groups verbs as `control knowledge|automation|identity|governance|integrations|models|observability …`. **Run `<verb> --help` before using any flag.** A guessed flag once made a cleanup loop swallow 8 errors and then delete the evidence.

## Test objects

Only after the operator's tier-4 OK. Use `testobjs.py`: every id goes to `D/state/`, cleanup deletes in `finally`, and `left()` lists again.

- **Test key:** `POST /api/keys {name: 'TEST … (delete me)', kind: 'gateway', team_id, max_budget: 1, expires_at: +1 day}`. Remove with `PATCH {is_active: false}`, then `DELETE`. The secret comes back once: keep it in memory and register it with `add_secret`.
- **Cleanup that fails keeps its ids:** `testobjs.cleanup()` drops an id from the state file only once its DELETE succeeds (or 404s), prints what is left with ids, and returns it; `python3 testobjs.py cleanup <state.json>` retries exactly that and exits 1 while anything is left.
- **Key-scoped guardrail:** `POST /api/guardrails` with `config.scope_type: 'api_key', scope_id: <test key id>`, so only the test key's traffic is affected.
  - Types: `keyword_blocklist`, `regex_filter`, `pii_filter`, `spend_limit`, `mcp_header_match`, `tool_policy`. `apply_to_mcp: true` opts a content rule into connector calls.
  - Updates are **PATCH**; PUT returns 405. The same goes for keys and connectors.
- **Decoy OAuth app** for a connector's Allowed apps: create `TEST … (delete me)` in `/api/oauth/apps`, then `PATCH /api/mcp/servers/{id} {allowed_client_app_ids: [decoy]}` on a connector a real client uses. Call it and expect a refusal. Then restore `[]` and **check** that the restore took. This touches a real connector: name it in the OK.
- **TEST custom role + standing test member** for `member` cases (capability gates such as `webhooks.manage`):
  - `testobjs.create_role('TEST no-webhooks (delete me)', [caps…])` → `POST /api/roles {name, description, capabilities}`. It returns the role's `key` (`custom:<id>`). The read floor is added on its own. The description can be at most 500 characters.
  - `testobjs.assign_member('D/release.json', role_key)` → `PATCH /api/organizations/{org}/memberships/{user} {role}`. It moves only `identities.member` (`org_id`, `user_id`), only onto a role this run's state created, and never an `owner` or `admin`. It saves the member's previous role to state first. Run both in a `try`, with `cleanup()` in the `finally`.
  - The Chrome Manager then reloads the member window and checks `/auth/me` before reading the gated pages.
  - Cleanup (`testobjs.cleanup()`) puts each member back on the saved role, then archives each role (`POST /api/roles/{id}/archive`, refused with 409 `role_in_use` while anyone holds it), then re-lists both.
  - The **standing test member** is `identities.member` in `release.json`, with its `org_id` and `user_id` read from the member list (in Dec 2026, the +viewer account "Danny Viewer"). Its default role is Viewer. Never use a real teammate.
- **Throwaway action** for worker and webhook tests: `channel_type none`, prompt "Reply OK", named `TEST … (delete me)`. Read and record its run, *then* delete it: deleting an action deletes its runs.
- **Sensor backfills** with invalid bodies are refusal-only (`auth-read`); valid ones write, and were classifier-blocked until the tier-4 OK. A backfill POST takes about 117 s: call it with `timeout=180`.
- Test emails go only to the operator.
- **Never** do a prod sign-up (`POST /auth/signup/start`), and never post to Slack.

## Spend and org-wide (tier 5, an OK per item)

- Model traffic: the cheapest model (for example `claude-haiku-4-5-20251001`) with a small `max_tokens`, on the test key.
- Enabling a model for the org (`control models models-orgToggle --model_name X --enabled true|false`): enable briefly, disable again, and verify.
- Custom roles can't be deleted: archive them (`roles-archive --yes`).

## Waits

- **Guardrails: 75 s.** Rules are cached per pod and refresh every `GUARDRAIL_REFRESH_INTERVAL` (60 s). Wait 75 s after any guardrail create, PATCH or delete, and after enabling a model, before asserting (`testobjs.wait_propagation()`). A rule tested after 3 s looked like a spoofed-header bypass; after 75 s it blocked every time. A deleted rule can keep enforcing for up to 60 s.
- **Sensor Poll now** (`POST /api/sensors/{id}/poll`) sat `pending` for 12–15 min. Watch it in the background.

## Identities

- **Admin:** the operator's own account, in the "Personal Mac Corveil Profile" Chrome window in Dec 2026. Check it with `/auth/me`, never by the window title alone.
- **Member:** the standing test member (above), in its own window.
- **Staff:** `/ui/staff` needs a separate Google sign-in. Put it in the Phase 0 sign-in block if any case needs the Staff Control Room.
- **Ops:** `aws sts get-caller-identity` for the corveil-prod read-only profile. If the SSO token has expired, start the device sign-in outside the sandbox during Phase 0. The repo's read-only `run-query.sh` (db-ops) is a tier-3 read once the ops line of `D/approvals.md` covers it.

## Never change

On the real org, these stay as they are; their cases are `blocked: needs a test org`:

- the provider-MCP policy;
- the post-quantum policy;
- "Approve new apps before they connect";
- any guardrail, key, connector or sensor the operator owns (unless they name the exact one, and its id and name match).

## Gotchas

1. **Workers:** to test grants deterministically, trigger the action and claim its run within about 0.2 s (`workers.run_and_claim`), before the fleet does. The trigger answers `{"status": "accepted"}` with no run id, so `run_and_claim` diffs `GET /api/actions/{id}/runs` before and after and claims only the one new run; it never claims by worker definition, which another (live) action may share. Action runs are kind `action`, not `run-action`.
2. **Local `corveil migrate`:** a trust-auth Postgres needs `require_auth=none` in the DSN; run it from the repo root (it finds `migrations/` relative to the cwd); a killed psql client doesn't release an advisory lock (use `pg_terminate_backend`). `initdb` and the socket need the sandbox off.
3. **MCP replies:** `/mcp` is stateless, SSE needs `data:` extraction, and the proxy adds an `HTTP/1.1 200 Connection Established` block before the real headers. `api.py` handles all three.
4. **The claude.ai Corveil connector is a real client**: a decoy Allowed-apps test refuses it too, which is the point, but restore at once.
5. **Ambiguous write results:** a `dashboards-update` succeeded but its reply didn't parse, so the retry got 409 on a stale `--if-match`. Re-read with `dashboards-get` or `dashboards-versions-list` before retrying.
6. **Customer trackers** are Corveil ontology dashboards of ActionItem cards. Updating one (`ontology_update_entity` with `reason` and `user_question`) is optional, off by default, and only on the operator's ask.

## Release config seed

Merge into `D/release.json` in Phase 0, then adjust `section_order` to the release's areas.

```json
{
  "product": "Corveil",
  "app_url": "https://corveil.io",
  "site_url": "https://corveil.com",
  "cli_release_repo": "corveil/corveil-releases",
  "section_order": [
    "Release, migrations & CI",
    "Sign-up & trials",
    "Dashboards, chat & app shell",
    "Sensors & Google Drive",
    "Workers & actions",
    "MCP gateway",
    "Guardrails & tool policy",
    "Post-quantum TLS",
    "Marketing site & SEO",
    "Docs",
    "Dependency bumps"
  ],
  "area_aliases": {
    "depend": "Dependency bumps",
    "docs": "Docs",
    "marketing": "Marketing site & SEO",
    "seo": "Marketing site & SEO",
    "post-quantum": "Post-quantum TLS",
    "worker": "Workers & actions",
    "action": "Workers & actions",
    "sensor": "Sensors & Google Drive",
    "drive": "Sensors & Google Drive",
    "dashboard": "Dashboards, chat & app shell",
    "chat": "Dashboards, chat & app shell",
    "sign-up": "Sign-up & trials",
    "signup": "Sign-up & trials",
    "trial": "Sign-up & trials",
    "migration": "Release, migrations & CI",
    "release": "Release, migrations & CI",
    "guardrail": "Guardrails & tool policy",
    "tool policy": "Guardrails & tool policy",
    "mcp": "MCP gateway"
  },
  "smoke": [
    {"id": "smoke-version", "title": "Production runs the release",
     "steps": ["Open https://corveil.io/api/version."],
     "expected": ["version is the tag and commit matches the tag's commit."]},
    {"id": "smoke-signin", "title": "Sign in and the dashboard loads",
     "steps": ["Sign in at https://corveil.io/ui/login as an org admin.", "Open Usage, API keys, Guardrails and Dashboards."],
     "expected": ["Each page loads with data and no error toast."]},
    {"id": "smoke-gateway", "title": "A model request goes through the gateway",
     "steps": ["Send one small /v1/messages request with a normal key.", "Open Usage."],
     "expected": ["HTTP 200 with a reply.", "The request shows in usage within a minute with cost and key."]},
    {"id": "smoke-mcp", "title": "MCP gateway serves connectors",
     "steps": ["List tools on https://corveil.io/mcp.", "Call one read-only tool."],
     "expected": ["The org's tools are listed.", "The call succeeds and shows in the MCP audit log."]},
    {"id": "smoke-workers", "title": "Workers and sensors are running",
     "steps": ["Open Sensors and check last-poll times.", "Run one existing workflow."],
     "expected": ["Recent successful polls, no new error state.", "The run completes and delivers."]},
    {"id": "smoke-public", "title": "Public site and docs load",
     "steps": ["Open https://corveil.com and https://corveil.com/docs."],
     "expected": ["Pages render with no console errors or broken images."]}
  ]
}
```
