# Corveil release profile

The product knowledge `crow-release` needs for `corveil/corveil`: hosts, auth, read endpoints, safe test-object recipes, waits, and what must never change on the real org. Learned in the v0.5.25 pass and read at that tag. Routes change between releases, so for anything new check the tag's own OpenAPI output (`corveil openapi`, which prints YAML) and the handlers, at the tag.

Helpers live beside this file in `profiles/corveil-corveil/` (below, `P` = `.claude/skills/crow-release/profiles/corveil-corveil`, and `D` is the run folder):

| File | What |
|---|---|
| `api.py` | HTTP on curl. The key goes through a curl config on stdin, never argv; `redact()` hides it in anything printed. Parses SSE and skips the proxy's `Connection Established` block. |
| `testobjs.py` | Test key, key-scoped guardrails, and a `TEST` custom role with the standing test member moved onto it. Ids are written to a state file at once, there's the 75 s wait, cleanup runs in `finally` (members back first, then roles archived), and `left()` lists again. |
| `mcp_client.py` | A minimal MCP JSON-RPC client for `/mcp` and per-connector endpoints, with header variants. |
| `workers.py` | Claims a worker run before the fleet does, then drives it with the run token. |
| `logs_insights.sh` | The read-only ops runner: one CloudWatch Logs Insights query over a window, waited for, printing only `{"status":"ok","count":N}`, or exit 3 when the SSO sign-in has expired. Never prints a log line or a credential. See **Ops**. |
| `local_stack.sh` | A throwaway local Corveil built from the tag and run in containers whose only published port is the API on `127.0.0.1`, for `test-org` and `staging` cases: `up`, `identity owner/member/org/empty`, `use`, `curl`, `flag`, `sql`, `workers stop/start`, `status`, `down`. Secrets are generated, kept in a 600 file and never printed; it refuses a remote Docker. See **Local stack**. |

## Domains

- **App, API, model gateway and MCP:** `https://corveil.io`. The UI lives under `/ui/dashboard/...`.
- **Marketing site and docs:** `https://corveil.com` (`/docs/...`). Case writers put docs on corveil.io last time; check every URL.
- **Staging:** retired (Dec 2026). There is no staging host to probe: `staging` cases run on the local stack (**Local stack**).

## Release facts

- **Prod runs the tag:** `curl -s https://corveil.io/api/version` returns `{version, commit, built_at}`. `version` must equal the tag, and `commit` must match `git -C {clone} rev-parse {tag}^{commit}`. `/auth/status` is public.
- **The release's own CLI**, not the one on PATH (in v0.5.25 the PATH copy was a July build missing whole verb groups):

  ```bash
  gh release download {tag} -R corveil/corveil-releases -p 'corveil-darwin-arm64' -p checksums.txt -D D/cli
  ```

  Then, from `D/cli`: `shasum -a 256 -c checksums.txt --ignore-missing`, `chmod +x corveil-darwin-arm64`, and `./corveil-darwin-arm64 --version`. It needs `dangerouslyDisableSandbox: true` (in the sandbox it fails with `x509: OSStatus -26276`).
- **The release run:** `gh run list -R corveil/corveil --workflow release-orchestrator.yml`, then `gh run view {id} --json jobs` and `--log-failed`. A skipped migrate step or a failing post-deploy smoke shows up there.
- **Playwright** for tiers 2 and 6 (and `T sign-in`): `PLAYWRIGHT_PATH={clone}/ui/node_modules/playwright`, under Node 22 or newer. Its Chromium must be installed for that package (`npx playwright install chromium` from `{clone}/ui`, on the operator's OK if it is missing).

## Auth

- The key is the operator's own corveil CLI login: `~/.config/corveil/config.json`, `profiles[default_profile] = {url, api_key}`. Inspect that file's *shape* only, with values blanked; never print it. `api.py` reads it and passes the key to curl on stdin.
- Other profiles in that file belong to other orgs. Using them, even read-only, needs the operator's explicit OK; the auto-mode classifier blocks it as unauthorized access.
- The org id and a test team id come from the operator (asked once) or `GET /api/keys` / the CLI; record them in `release.json` under `access`, not here.
- **Sign-in cases (`corveil login`, `corveil connect …`, sign-up) run only as a test identity**, never against the operator's own config or org:
  - Point the CLI at throwaway config homes: `XDG_CONFIG_HOME=D/xdg` (the CLI then writes `D/xdg/corveil/config.json`, not `~/.config/corveil/config.json`) and, for `connect claude-code`, `CLAUDE_CONFIG_DIR=D/claude` (it writes Claude Code's settings there, not `~/.claude`). Unset `CORVEIL_URL` and `CORVEIL_API_KEY`, which override the config file. Never run them without these.
  - The approving browser must be signed in to the **test org** (a trial org from sign-up, or a local stack identity). Before the operator approves, read `/auth/me` in that browser: `org` must be the test org. If it is the real org (Corveil, Inc.), **stop and say so**: approving there deactivates the operator's own key (Gotchas 13).
  - Start the sign-in with `run_in_background` and tell the operator which browser and which org to approve in **before** it starts: `corveil login` waits 90 s, `corveil connect` 10 minutes (Gotchas 14).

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

- **Test key:** `POST /api/keys {name: 'TEST … (delete me)', kind: 'gateway', team_id, max_budget: 1, expires_at: +1 day}`. `team_id` is required. A `gateway` key gets 401 on `/mcp`: for MCP cases make `kind: 'full'`. Remove with `PATCH {is_active: false}`, then `DELETE`: a `DELETE` on an active key gets 409 (Gotchas 15). The secret comes back once: keep it in memory and register it with `add_secret`.
- **Cleanup that fails keeps its ids:** `testobjs.cleanup()` drops an id from the state file only once its DELETE succeeds (or 404s), prints what is left with ids, and returns it; `python3 testobjs.py cleanup <state.json>` retries exactly that and exits 1 while anything is left.
- **Key-scoped guardrail:** `POST /api/guardrails` with `config.scope_type: 'api_key', scope_id: <test key id>`, so only the test key's traffic is affected.
  - Types: `keyword_blocklist`, `regex_filter`, `pii_filter`, `spend_limit`, `mcp_header_match`, `tool_policy`. `apply_to_mcp: true` opts a content rule into connector calls.
  - Updates are **PATCH**; PUT returns 405. The same goes for keys and connectors.
- **Decoy OAuth app** for a connector's Allowed apps: create `TEST … (delete me)` in `/api/oauth/apps`, then `PATCH /api/mcp/servers/{id} {allowed_client_app_ids: [decoy]}` on a connector a real client uses. Call it and expect a refusal. Then restore `[]` and **check** that the restore took. This touches a real connector: name it in the OK.
- **TEST custom role + standing test member** for `member` cases (capability gates such as `webhooks.manage`):
  - `testobjs.create_role('TEST no-webhooks (delete me)', [caps…])` → `POST /api/roles {name, description, capabilities}`. It returns the role's `key` (`custom:<id>`). The read floor is added on its own. The description can be at most 500 characters.
  - `testobjs.assign_member('D/release.json', role_key)` → `PATCH /api/organizations/{org}/memberships/{user} {role}`. It moves only `identities.member` (`org_id`, `user_id`), only onto a role this run's state created, and never an `owner` or `admin`. It saves the member's previous role to state first. Run both in a `try`, with `cleanup()` in the `finally`.
  - Then open a new member context (`newCtx({identity: 'member'})`): its `me.role` must be the role's `custom:` key before you read the gated pages. A Chrome Manager, when one runs member cases, reloads the member window and checks `/auth/me` the same way.
  - Cleanup (`testobjs.cleanup()`) puts each member back on the saved role, then archives each role (`POST /api/roles/{id}/archive`, refused with 409 `role_in_use` while anyone holds it), then re-lists both.
  - The **standing test member** is `identities.member` in `release.json`, with its `org_id` and `user_id` recorded by `T sign-in` from `/auth/me` (in Dec 2026, the +viewer account "Danny Viewer"). Its default role is Viewer. Never use a real teammate.
- **Throwaway action** for worker and webhook tests: `channel_type none`, prompt "Reply OK", named `TEST … (delete me)`. Read and record its run, *then* delete it: deleting an action deletes its runs.
- **Sensor backfills** with invalid bodies are refusal-only (`auth-read`); valid ones write, and were classifier-blocked until the tier-4 OK. A backfill POST takes about 117 s: call it with `timeout=180`.
- Test emails go only to the operator.
- **Never** do a prod sign-up (`POST /auth/signup/start`), and never post to Slack. Sign-up cases run on the local stack with the WorkOS staging environment (**Local stack**).

## Spend and org-wide (tier 5, an OK per item)

- Model traffic: the cheapest model (for example `claude-haiku-4-5-20251001`) with a small `max_tokens`, on the test key.
- Enabling a model for the org (`control models models-orgToggle --model_name X --enabled true|false`): enable briefly, disable again, and verify.
- Custom roles can't be deleted: archive them (`roles-archive --yes`).

## Waits

- **Guardrails: 75 s.** Rules are cached per pod and refresh every `GUARDRAIL_REFRESH_INTERVAL` (60 s). Wait 75 s after any guardrail create, PATCH or delete, and after enabling a model, before asserting (`testobjs.wait_propagation()`). A rule tested after 3 s looked like a spoofed-header bypass; after 75 s it blocked every time. A deleted rule can keep enforcing for up to 60 s.
- **Sensor Poll now** (`POST /api/sensors/{id}/poll`) sat `pending` for 12–15 min. Watch it in the background.

## Identities

- **Sign-ins are saved with `T sign-in`** (the release config seed's `sign_in` block): a headed Chromium opens at the dashboard, which should send a signed-out browser on to sign-in (if it doesn't, pass the sign-in page with `--url`). The operator signs in; the agent never types. Only `corveil.io` cookies are kept (the `corveil_session` cookie), not WorkOS's.
  - `/auth/me` gives `user.email`, `user.active_org_role` (a `custom:<id>` key on a custom role), `user.active_organization_id`, `user.id` and `session.expires_at`, so `T sign-in` records the member's `org_id` and `user_id` itself.
  - It names the org by id, not by name: the real org (Corveil, Inc.) is whatever `org_id` `T sign-in` recorded for the admin.
- **Admin:** the operator's own account. Check it with `/auth/me`, never by a window title. In Dec 2026 its Chrome window was "Personal Mac Corveil Profile", for `needs: chrome` cases.
- **Member:** the standing test member (above), signed in with `T sign-in --identity member` (in Chrome, in its own window).
- **Staff:** `/ui/staff` needs a separate Google sign-in. Route Staff Control Room cases `needs: chrome`, and put the sign-in with the other sign-ins, before the first test.
- **Ops:** see **Ops**.

## Ops

Read-only, and only once the read-only checks are approved (`T card`). Every call needs `dangerouslyDisableSandbox: true` (the sandbox hides `~/.aws`).

- **The account:** AWS profile `corveil-prod`, region `us-east-1`. Probe it with `crow aws check --profile corveil-prod`. If it isn't signed in, wait for it with `crow aws wait` (the skill's `references/testing.md`, **AWS sign-ins**): the operator signs in from Crow's Inbox, and Crow tells this session. It expires within a day, so a check that is due days later often meets an expired sign-in: that is `waiting_on: access`, not a fail.
- **Log groups** (CloudWatch Logs):
  - `/ecs/corveil-prod-corveil-api`: the API, the gateway and MCP;
  - `/ecs/corveil-prod-corveil-workers`: workers, sensors, purges and other scheduled jobs;
  - `/aws/rds/instance/corveil-prod-spotlight-db/postgresql`: Postgres (slow queries, errors).
- **The runner:** `P/logs_insights.sh`, `ops.runner` in the seed below. A check's `query` is a Logs Insights query without `stats` (`filter @message like /entity list failed/`): the runner appends `| stats count(*) as n` and prints the count. A query with its own stats must name its count `n` (`stats count(*) as n by bin(1d)`); the counts are summed. It waits up to 300 s, then stops the query. It never prints rows, so a count is all that reaches the transcript; read a sample of matching lines yourself only when a check fails, and quote none that hold a key or a token.
- **Writing queries:** match the log text at the tag (`git -C {clone} grep -n '<message>' {tag}`), not the PR's wording. The v0.5.27 queries, with their baselines:
  - F16 commit warnings: 240 to 787 a day before the deploy, 0 after (`drops`);
  - partnerships `entity list failed`: 568 before, 0 after (`drops`);
  - merge-ontology `bands AS`: 274 before, 4 or fewer after (`drops` with a `limit`, which counts matches per day);
  - the daily prompt purge (`prompts_cleared`): readable only the day after the deploy (`present`, `when: deploy+1d`).
- **The database:** the repo's read-only `run-query.sh` (db-ops) is an ops read too, run by hand within the same approval line; it has no count runner here, so route a database expectation as `how: ops` only when a log line shows it.

## Results mirror

The operator chose a Corveil dashboard as the results surface in both v0.5.26 and v0.5.27, so the mirror is an **HTML dashboard in the operator's own org** (the CLI's default profile, as in **Auth**; never another profile). It is a read-only render of `T mirror`'s `D/mirror.html`: statuses are still clicked on the checklist page. It goes on the one approval list as its own line ("results mirror: a dashboard named `{tag} release test results` in your org, updated after each tier, kept after the pass"). Every call needs `dangerouslyDisableSandbox: true`; run `--help` on a verb before its first use in a pass.

- **Create it** right after the page's first publish. On a page with no results yet, `mkdir -p D/dbdump/results` first, so `T mirror --dir D` renders every case as "not run yet":

  ```bash
  corveil control knowledge dashboards-create --name "{tag} release test results" --template_format html --template "$(cat D/mirror.html)" --idempotency-key "release-test-{slug}-mirror"
  ```

  Save the reply's `id`, `url` and `updated_at` as `mirror` in `release.json`. Use the reply's `url`; never build the link yourself. Then `crow add-link --secondary` it to the session.
- **Update it after each tier**, pinned to the last `updated_at` you saved, and save the new one from the reply:

  ```bash
  corveil control knowledge dashboards-update {id} --template_format html --template "$(cat D/mirror.html)" --if-match "{updated_at}"
  ```

- **An unclear write is re-read before any retry** (gotcha 5): a reply that doesn't parse, a timeout, or a 409. Run `corveil control knowledge dashboards-get {id}`; if its `updated_at` is newer than yours, the update landed: save it and move on. Retry only with the fresh `updated_at`, once.
- **Keep it after the pass.** It is the operator's record. Archive or delete it only on their word.

## Local stack

`P/local_stack.sh` builds the tag and runs it on this machine, so cases that need a second org, a member, an empty org or a risky org setting never touch the real org. It reads the clone only through `git archive` of the tag. On 2026-12-12 the v0.5.25 gap run passed the MCP policy (Warn and Require with an exception), OAuth client approval, the provider-MCP org setting card, PQ TLS badges and the readiness page, gateway-only key creation and worker read-only grants this way, on v0.5.26, with no WorkOS, no prod writes and no model spend.

```bash
bash P/local_stack.sh up --dir D --tag {tag} --clone {clone}     # run_in_background, sandbox off; minutes
bash P/local_stack.sh identity --dir D member                     # then org, empty, as the cases need
bash P/local_stack.sh curl --dir D owner /api/keys
bash P/local_stack.sh flag --dir D org stdio_mcp on
bash P/local_stack.sh down --dir D
```

- **Build:** the UI static export (`STATIC_EXPORT=true npm run build`; `npm ci` needs `fonts.googleapis.com` and `fonts.gstatic.com`; Node 22+), `go run ./cmd/docsbundle`, then a static linux `go build -tags embed_ui` for the Docker server's architecture, as the Dockerfile does. **Run `up` outside the sandbox:** inside it `next build` exits 0 with no output and no `ui/out/`, and the script stops there. `--no-ui` skips the UI for API-only cases.
- **Loopback only:** Corveil binds `":" + PORT` on every interface, and `/auth/dev-login` signs anyone in. So `serve` and `workers` run in containers (`crow-rt-serve-{slug}-{run id}`, `crow-rt-workers-{slug}-{run id}`, on `alpine:3.24` with the binary, `migrations/` and the CA bundle copied in) on a private network, `crow-rt-net-{slug}-{run id}`. The run id is a hash of the run folder's path, in every object's name and in a `crow.release-test.run` label, so two folders testing the same tag (two workspaces) never share or remove each other's stack. The only published port is the API's, `127.0.0.1:PORT`. The database and the workers' `/health` publish nothing. `status` lists every published port.
- **Database:** its own `pgvector/pgvector:pg16` container, `crow-rt-pg-{slug}-{run id}`, on that network only, with a random password. It is never the testcontainers `corveil-test-pg`, and has no volume: `down` drops it with every local identity.
- **Run:** `serve` (it migrates from `migrations/` on start) and `workers`, with only `D/local/run.env` as their environment: `ENVIRONMENT=development DEV_AUTH=true CORVEIL_EMAIL_PROVIDER=log`, `MCP_RUNNER_ALLOWED_HOSTS=localhost` and generated `SECRET_KEY`, `UI_SESSION_SECRET` and `MCP_RUNNER_INTERNAL_SECRET`. Workers run beside it because emails go through queued jobs; with the `log` provider an email shows in `docker logs crow-rt-workers-{slug}-{run id}` (or `crow-rt-serve-…`; `status` prints the container names), not an inbox. `up` waits for `/health/ready` and the workers' `/health` (inside their container) and fails unless both answer: check its schema line says current.
- **Identities, without WorkOS:** `/auth/dev-login` is always one user (`dev@corveil.local`) in one org (`dev_org_local`). `identity` parks the current dev user under its label (`owner@corveil.local`, …) and points `dev_org_local` where the next sign-in should land, so the next dev-login makes a fresh user: `member` joins the owner's org as a member, `org` and `empty` each found a new org (owner). Sessions are keyed by user id, so a parked identity's session keeps working; every `identity` call checks `/auth/me` and the membership row. `use {identity}` makes a browser's `/auth/dev-login` land as that identity.
- **Requests:** `curl {identity} {path} -- {curl args}` sends that identity's session cookie through a curl config on stdin. The sessions are curl jars in `D/local/jars/{identity}.txt` (local, throwaway): a headless Playwright check reads the `corveil_session` line and passes it to `ctx.addCookies` for `localhost`, with `PLAYWRIGHT_PATH=D/local/src/ui/node_modules/playwright` once `up` has built the UI. A key for gateway or `/mcp` cases is created over the API as the owner, as on prod (`kind: 'full'` for `/mcp`).
- **Flags:** per org, through `org_feature_flags` (`flag {identity} {flag} on|off`), for example `stdio_mcp`, `audit_log`, `key_issuing`.
- **Workers:** to claim a run yourself (`workers.run_and_claim`), `workers stop` first, or the local daemon races the claim; `workers start` after.
- **Sign-up cases** (six in v0.5.26) need WorkOS: self-serve sign-up refuses without a WorkOS client. They use the **WorkOS staging environment** (as `docs/plg-dark-launch.md` and `docs/COMMERCIAL_E2E_RUNBOOK.md` do). Ask once, before the first test; the **operator** writes `CORVEIL_WORKOS_API_KEY` and `CORVEIL_WORKOS_CLIENT_ID` for staging to `D/local/workos.env` (mode 600) before `up`. Never write, copy or print them yourself. The script refuses any live (`sk_live`) key however it is quoted, accepts only a plain `sk_test_` key and `client_` id (one pair of quotes stripped, letters, digits, `_` and `-`), refuses any other line in that file, and writes the stripped values to the server's environment. Email stays on the `log` provider.
- **Labelling:** notes start `Local {tag} (YYYY-MM-DD, DEV_AUTH, local database; not prod): …`. A local pass proves the tag, not the deploy: a prod-only half of a case (a real connector, the deployed config) stays open.
- **What it can't do:** anything that needs prod data, real third-party connectors, a real provider credential (creating one probes the provider: see Gotchas), or the deployed infrastructure (TLS at the edge, the MCP runner task).

## Never change

On the real org, these stay as they are. Their cases run on the local stack (**Local stack**), and are `blocked: needs a test org` only if it can't come up:

- the provider-MCP policy;
- the post-quantum policy;
- "Approve new apps before they connect";
- any guardrail, key, connector or sensor the operator owns (unless they name the exact one, and its id and name match).

## Gotchas

1. **Workers:** the claimed run is the default for action cases: trigger the action and claim its run within about 0.2 s (`workers.run_and_claim`), before the fleet does, then drive it with the run token. It needs no model spend; ask for spend only when a case needs real model output. The trigger answers `{"status": "accepted"}` with no run id, so `run_and_claim` diffs `GET /api/actions/{id}/runs` before and after and claims only the one new run; it never claims by worker definition, which another (live) action may share. Action runs are kind `action`, not `run-action`. On the local stack, `local_stack.sh workers stop` first, or its own daemon races the claim.
2. **Local `corveil migrate`:** a trust-auth Postgres needs `require_auth=none` in the DSN; run it from the repo root (it finds `migrations/` relative to the cwd); a killed psql client doesn't release an advisory lock (use `pg_terminate_backend`). `initdb` and the socket need the sandbox off.
3. **MCP replies:** `/mcp` is stateless, SSE needs `data:` extraction, and the proxy adds an `HTTP/1.1 200 Connection Established` block before the real headers. `api.py` handles all three.
4. **The claude.ai Corveil connector is a real client**: a decoy Allowed-apps test refuses it too, which is the point, but restore at once.
5. **Ambiguous write results:** a `dashboards-update` succeeded but its reply didn't parse, so the retry got 409 on a stale `--if-match`. Re-read with `dashboards-get` or `dashboards-versions-list` before retrying.
6. **Customer trackers** are Corveil ontology dashboards of ActionItem cards. Updating one (`ontology_update_entity` with `reason` and `user_question`) is optional, off by default, and only on the operator's ask.
7. **The SSRF guard refuses loopback upstreams** (`blocked IP 127.0.0.1`), on the local stack too. A case about a plain-`http://` connector needs a public host: `http://example.com/mcp` worked.
8. **Creating a provider credential probes the provider:** a fake key fails with `probe_unauthorized`. Provider-TLS cases need a real credential, so they stay on prod (or `blocked`).
9. **A `gateway`-kind key gets 401 on `/mcp`.** Make a `full` key for MCP cases. `POST /api/keys` needs `team_id`.
10. **"Once per server" notices are deduplicated:** a server already announced under Warn gets no email when it later gets an exception under Require. Use a fresh object (a new server, a new key) for each deduplicated expectation.
11. **The MCP read-only override** (`PUT /api/mcp/servers/{id}/read-only-tools`) applies only to tools the server's live `tools/list` advertises. Test it on a public MCP server that needs no sign-in (DeepWiki worked). A new server also needs a tool permission (`POST /api/mcp/servers/{id}/permissions`) before calls get past RBAC.
12. **Exports:** fetch them through the API (for example `GET /api/orgs/{org}/crypto-inventory?format=csv`), never by clicking a file name or Download control in a browser, which saves into the operator's Downloads.
13. **A same-org `login` or `connect` deactivates the operator's CLI key.** Each sign-in mints a key named "CLI on <hostname>" and first deactivates every active key with that name for the same user and org (`DeactivateActiveAPIKeysByName`). In v0.5.27 a `connect claude-code` retry approved in a browser signed in to Corveil, Inc. (not the test26 trial org) deactivated the operator's real CLI key; their config file was unchanged, only the server-side key. Approve only in the test org, from a throwaway `XDG_CONFIG_HOME`. If it happens, the operator signs in again from their own terminal (`corveil login`), not as a `!` command.
14. **Sign-in waits:** `corveil login` gives up 90 s after it starts (`cliLoopbackTimeout`), `corveil connect` after 10 minutes (`connectSignInTimeout`). Have the operator ready before you start either.
15. **Deleting a key:** `DELETE /api/keys/{id}` returns 409 until the key is disabled with `PATCH {is_active: false}`. A disabled key can't authenticate, so it can't delete itself: disable and delete with another key (the operator's), never with the key itself.

## Release config seed

Merge into `D/release.json` then adjust `section_order` to the release's areas.

`smoke-workflow` has no `does` yet, so it never runs as it is. Pick the workflow, then write which one it runs, what a run costs, and where it delivers. With none that may send its output, take the entry out.

```json
{
  "product": "Corveil",
  "app_url": "https://corveil.io",
  "site_url": "https://corveil.com",
  "cli_release_repo": "corveil/corveil-releases",
  "sign_in": {
    "url": "https://corveil.io/ui/dashboard",
    "identity_url": "https://corveil.io/auth/me",
    "fields": {"email": "user.email", "role": "user.active_org_role", "org_id": "user.active_organization_id",
               "user_id": "user.id", "expires_at": "session.expires_at"}
  },
  "ops": {
    "runner": ["bash", ".claude/skills/crow-release/profiles/corveil-corveil/logs_insights.sh", "--profile", "corveil-prod", "--region", "us-east-1"],
    "signin": "the operator signs in to corveil-prod from Crow's Inbox (`crow aws wait` puts it there), or with `aws sso login --profile corveil-prod`",
    "log_groups": ["/ecs/corveil-prod-corveil-api", "/ecs/corveil-prod-corveil-workers", "/aws/rds/instance/corveil-prod-spotlight-db/postgresql"]
  },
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
     "expected": ["version is the tag and commit matches the tag's commit."],
     "checks": [{"expect": 0, "how": "public", "needs": "none"}]},
    {"id": "smoke-signin", "title": "Sign in and the dashboard loads",
     "steps": ["Sign in at https://corveil.io/ui/login as an org admin.", "Open Usage, API keys, Guardrails and Dashboards."],
     "expected": ["Each page loads with data and no error toast."],
     "checks": [{"expect": 0, "how": "browser-auth", "needs": "auth-read"}]},
    {"id": "smoke-gateway", "title": "A model request goes through the gateway",
     "steps": ["Send one small /v1/messages request with a normal key.", "Open Usage."],
     "expected": ["HTTP 200 with a reply.", "The request shows in usage within a minute with cost and key."],
     "does": "Sends one small model request (at most 50 output tokens, a cent at most) with the operator's own key. It stays in the usage log.",
     "checks": [{"expect": 0, "how": "api", "needs": "cost"}, {"expect": 1, "how": "api", "needs": "auth-read"}]},
    {"id": "smoke-mcp", "title": "MCP gateway serves connectors",
     "steps": ["List tools on https://corveil.io/mcp.", "Call one read-only tool."],
     "expected": ["The org's tools are listed.", "The call succeeds and shows in the MCP audit log."],
     "checks": [{"expect": 0, "how": "api", "needs": "auth-read"}, {"expect": 1, "how": "api", "needs": "auth-read"}]},
    {"id": "smoke-workers", "title": "Sensors are polling",
     "steps": ["Open Sensors and check last-poll times."],
     "expected": ["Recent successful polls, no new error state."],
     "checks": [{"expect": 0, "how": "browser-auth", "needs": "auth-read"}]},
    {"id": "smoke-workflow", "title": "A workflow runs and delivers",
     "steps": ["Run one existing workflow."],
     "expected": ["The run completes.", "Its output arrives where it delivers."],
     "checks": [{"expect": 0, "how": "api", "needs": "prod-write"}, {"expect": 0, "how": "api", "needs": "cost"}, {"expect": 1, "how": "api", "needs": "external"}]},
    {"id": "smoke-public", "title": "Public site and docs load",
     "steps": ["Open https://corveil.com and https://corveil.com/docs."],
     "expected": ["Pages render with no console errors or broken images."],
     "checks": [{"expect": 0, "how": "browser-public", "needs": "none"}]}
  ]
}
```
