# Brief: manual test cases for {PRODUCT} {TAG}

You write test cases for one slice of the {PRODUCT} release **{TAG}** ({REPO}, commit `{COMMIT}`, previous release {PREV_TAG}). It may not be tagged yet. Once it is live, the lead tests it on production, automates everything it can and asks the operator to do the rest, so how each expected result can be checked matters as much as the steps. The operator approves the tests before the tag, from the words you write.

## Inputs (already downloaded; read them, don't fetch them again)

- PRs: `{RUN}/prs/<N>.md` (title, labels, `closes:` on line 3, changed files, body), and `<N>.json` for the same data as JSON.
- Closing issues: `{RUN}/issues/<N>.md`.
- The product profile: `{RUN}/profile.md`. It says which host serves what, how the API authenticates, and what must never change on the real org.
- Code **at the release's commit only**, from the local clone `{CLONE}`:
  - `git -C {CLONE} show {COMMIT}:<path>`
  - `git -C {CLONE} grep -n <pattern> {COMMIT} -- <path>`

  Don't check out, edit, or create branches or worktrees. The clone may have local changes.

Use the code to find the *real* UI route, button labels, setting names, CLI verbs and flags, env vars and API paths. Don't invent labels. If you can't confirm one, write "(label unconfirmed)".

**Which host serves what:**

{DOMAINS}

Check numbers against that commit rather than copying them from PR text: migration counts, limits, version strings. An earlier pass copied a migration count from a PR (434) when the tag had 435, and left out that a command had to run from the repo root. Say where to run commands from.

## Output

Write ONE JSON file at `{RUN}/cases/{SLICE}.json`. It is an array of cases. One PR can give 1–3 cases if it has distinct behaviours; trivial PRs can share one case. **Every PR in your slice must be in some case's `prs`.** For one nobody can check, write no case and name it in your final reply with the reason, in one line: the lead records it as `no_test`.

```json
{
  "id": "short-kebab-id",
  "area": "{AREA}",
  "title": "short title of what is tested",
  "prs": [5861], "issues": [5799],
  "what_changed": "1–3 plain sentences: what users or admins get now, or what bug is fixed.",
  "where": "UI route + nav path, CLI command, API endpoint, or public URL.",
  "setup": ["preconditions, incl. role (org admin, member, staff), flags, env vars, test data"],
  "steps": ["concrete steps"],
  "expected": ["observable results, incl. negative checks"],
  "testability": "ui | cli | api | public-page | ops-only | not-manually-testable",
  "risk": "high | medium | low",
  "checks": [
    {"expect": 0, "how": "public", "needs": "none", "note": "curl the page, grep the JSON-LD"},
    {"expect": 1, "how": "api", "needs": "prod-write", "note": "create a scoped TEST object, send one request, delete it"},
    {"expect": 2, "how": "ops", "needs": "ops", "query": "filter @message like /commit warning/", "log_groups": ["/ecs/acme-api"],
     "trend": "drops", "baseline": "7d", "when": "deploy+1d", "note": "the warning stops after the deploy"}
  ],
  "does": "Creates one TEST key with a $1 budget, sends one request with it, and deletes it.",
  "notes": "gotchas, cleanup, what NOT to do in prod"
}
```

`id` is the result's key in the page db: letters, digits and `_ - . ~ : @ +` only, unique, and never renamed later.

**`does`** is required on a case with a check that `needs` `prod-write`, `member`, `org-wide`, `cost` or `external`, and left out on the others. So is a case that `needs` `test-org` or `staging`, unless it runs on the local build (`how: local`) or a person does it: others share those systems. A case on the local build needs `does` only for money and messages, because those are real there too: a paid model call is `cost`, a real email is `external`. When an expected result needs two things, such as `test-org` and `external`, give it one check for each. In one or two sentences: what running it creates, changes, spends or sends, the limit, and how it is undone. The operator approves exactly these words, for one run, so write them for someone who hasn't read the case. Keep a case that changes something apart from one that only reads: a case is approved as a whole.

**`checks` routing.** Write one entry per `expected` item (`expect` is its 0-based index). It tells the lead how that item can be verified, so nothing has to be triaged again.

`how` is one of:
- `public`: no auth: curl or a public page
- `browser-public`: headless Playwright on a public page
- `api`: the product API with the operator's key
- `cli`: the release's own CLI
- `ci`: CI runs, logs, repo variables, or a script run on a `git archive` of the tag
- `local`: a throwaway local instance or database
- `browser-auth`: a logged-in browser. The lead reads these pages headless, with a sign-in the operator saved; Claude in Chrome only when the check `needs: chrome`
- `human`: the operator's own eyes, inbox, chat, phone or sign-in. Not what a non-admin sees: that is `browser-auth` + `member`
- `env`: only in an environment we may not have
- `ops`: a read-only query in the profile's ops tool: logs, metrics or the database (always with `needs: ops`, and the fields below)

`needs` is one of:
- `none`
- `auth-read`: read-only, or a request that is only refused (4xx, nothing written)
- `prod-write`: a temporary scoped object we create and delete
- `cost`: model tokens or other spend, or enabling a paid feature
- `org-wide`: changes a setting every user in the org feels
- `external`: sends email or chat messages, or posts something
- `member`: needs a non-admin view. Route a capability gate, a hidden button or a refusal page a non-admin sees as `how: browser-auth` + `needs: member`: the lead puts the profile's standing test member on a `TEST` role over the API, and reads the pages with the member's saved sign-in. Never `human`
- `chrome`: needs a real Chrome: the operator's own browser profile, a browser extension, or a third-party sign-in the operator completes in their own browser. Those go to a second agent in Claude in Chrome, the slowest route, so use it only when headless Playwright with a saved sign-in can't do the check (page reads, role-gated buttons and settings toggles it can)
- `test-org`: needs a second org we may break. On the local build, with `how: local`
- `staging`: the same. Any other `how` means a real, shared staging
- `ops`: database, logs, cloud console or cluster access. Route it `how: ops` with a query (below), not `env`
- `next-release`

**`when`, on any check:** when it can run, if not right away: `deploy` (as soon as the release is live), or `deploy+1d`, `deploy+3d`, `deploy+7d` (any `deploy+Nd`), counted from the deploy. Give it to anything time-bound (a daily purge, a weekly page, a nightly job) instead of calling it blocked: Crow starts a session for it on that day, and the page shows it waiting on time until then.

**Ops checks (`how: ops`)** carry what the lead needs to run them unattended, days later:

- `query`: the query in the profile's ops tool, exactly as it runs (Corveil: a CloudWatch Logs Insights query, such as `filter @message like /entity list failed/`; the runner counts its matches). Find the real log text at the commit with `git grep`, and quote it.
- `log_groups`: where it runs, from the profile's ops section.
- `trend`: what the count does after the deploy, against the days before it:
  - `drops`: fewer matches, to at most `limit` a day (default 0);
  - `rises`: more matches a day than before (judged on a full day: never before `deploy+1d`);
  - `present`: at least one match (or `limit`) after the deploy, like a purge that logs each run;
  - `steady`: about the same a day as before (within a factor of 2; also never before `deploy+1d`).
- `baseline`: the days before the deploy to compare with, as `Nd` (default `7d`). The lead counts the query over it once the release is live. A `drops` query that matches nothing before the deploy is a routing error: it can't tell "fixed" from "the query never matched", so pick a query that matches the old behaviour.
- `when`: required on an ops check.
- `limit`: optional, see `trend`.

These names follow the ticket standard's `baseline` and `when`.

Pick the cheapest route that really proves the item: if the API shows what the UI shows, route it `api`, and keep `browser-auth` for what only the screen shows.

## Rules

- Steps must be concrete enough to follow without reading the PR. Use `$API_KEY`-style placeholders in examples, never real secrets.
- At least one negative or edge check per feature where the PR describes one: refusals, error messages, limits.
- For things only logs, the database or CI can show, use testability `ops-only`. A log or database read gets a `how: ops` check with its `query`, `trend` and `when` (above); CI goes to `ci`. Purely internal or test-only PRs need no case (above).
- **One fresh object per deduplicated expectation.** When an effect fires once per object (a notice per server, an email per key), a later step on the same object shows nothing new. Have the steps create a new test object for each expectation that rides on such an effect.
- **Cases the real org can't host** (a second org, a member, an empty org, anything under the profile's "Never change") get `needs: test-org`. When the profile has a local stack, give them `how: local`, because the lead runs them there: write the steps so they work on a fresh local org.
- **Exports:** have the steps fetch a file through the API, never by clicking a file name or a Download control.
- Flag anything destructive or risky on prod in `notes`. Prefer a `TEST … (delete me)` object scoped as narrowly as the profile allows over changing real objects or org-wide settings. Anything the profile lists under "Never change" needs `test-org`.
- Plain, short wording.
- Final reply: the output path, the number of cases, and any PR you couldn't cover and why (≤10 lines). Don't paste the JSON.

## Your slice: {SLICE}

{SLICE_DETAILS}
