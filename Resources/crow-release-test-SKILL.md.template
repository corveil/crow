---
name: crow-release-test
description: >-
  Run a shipped release's manual test pass on production: scope its PRs from
  the notes, write test cases from the code at the tag, publish a checklist
  page, automate every check an agent can tier by tier, survey the operator
  for the rest, and file findings only on their go. Use when the user asks to
  test, QA, verify or smoke-test a release or tag that already shipped ("test
  v0.5.26"), to resume or finish such a pass, or to re-run an earlier pass's
  gaps on a newer release.
---

# Crow Release Test Skill

> **Needs Crow.** This skill drives the `crow` CLI and the Crow daemon behind it. If `crow` isn't installed, or a `crow` command fails because it can't reach the daemon (`connection failed`), say in one sentence that Crow isn't running here, and stop.

## Purpose

Packages the pass a Manager ran by hand on Corveil v0.5.25 (Dec 2026): 64 PRs in 92 cases plus a 6-step smoke test, run against production over two days. 58 passed, 6 failed and 10 were blocked; 29 findings were filed as one epic. It arrived as a string of prompts ("build a plan", "automate anything you can", "go ahead with the prod changes", "use Claude for Chrome", "prompt me as a survey", "file the bugs"). Triage was redone four times, missing environments surfaced on day 2, and the Chrome session never reported back on its own. This skill runs that ladder itself and asks for every approval once, in one list before testing starts (v0.5.26 lost about 40 minutes to 13 one-at-a-time prompts).

1. **Preflight**: prod runs the tag, the tools and accounts exist, one access survey.
2. **Scope**: every PR in the release, from its notes, checked against `git log`, and every earlier pass's finding the release fixes.
3. **Write cases**: subagents write cases from the code at the tag, each expected result routed (`checks[{how, needs}]`).
4. **Publish** a checklist page with a shared `results` db.
5. **Execute** tier by tier, from no-auth reads up to signed-in UI checks (a Chrome Manager only as the fallback), recording each result on the page.
6. **Survey** the operator for what only a person can check, then **clean up**, then **file** findings on their go.

**How this differs from `/crow-release-review`:** `/crow-release-review` runs *before* a tag: it studies `main`, publishes a review page, gates each tag on the operator's go, and runs only read-only agent steps afterwards. `/crow-release-test` runs *after* a release ships: it writes a full acceptance pass from the code at the tag, climbs approval tiers up to temporary scoped prod writes, spend and org-wide changes (each OK'd once), reads logged-in UI headless with sign-ins the operator saved (a Chrome Manager for what only a real Chrome can do), surveys the operator for the manual rest, and files findings. Use the review to decide whether to ship; use this to prove what shipped works.

**In scope:** the pass, the page, its storage contract, cleanup, the findings file, and filing on the operator's go. **Out of scope:** fixing findings, deploying, and changing the product's org-wide settings on the real org.

## Requirements

- A Manager running **Claude Code signed in to claude.ai**, with the **`Artifact`** and **`ArtifactData`** tools.
- `git`, `gh` authenticated for the product repo, `jq` 1.6 or newer.
- A local clone of the product repo. It is only read (`git show`, `git grep`); never check it out or edit it.
- A product profile (**Product profiles**), or the operator's answers to write one.

**Without the Artifact tools**, the page can't be published. Say so, build it anyway (`R build`), and keep results on disk: one `D/dbdump/results/{case id}.json` per case with the shape in **The storage contract**. `R tally` reads them the same way. Show tallies in chat and ask the operator for results there.

## Activation and arguments

This skill activates when:

- The user invokes `/crow-release-test owner/repo [flags]`
- The user asks to test, QA, verify or smoke-test a release that has shipped, or to build a test plan for one
- The user asks to resume or finish a pass (`/crow-release-test {slug}`, "pick the v0.5.26 tests back up")
- The user asks for a carry-over pass over an earlier pass's leftovers (`/crow-release-test {prev slug} gaps`)
- The pass's daily job runs its ops re-checks (`/crow-release-test {slug} ops`, **Ops re-checks**)

| Argument | Default | What |
|---|---|---|
| `owner/repo` | | The product repo whose release you test. |
| `--tag vX` | the newest published release | The release under test. |
| `--prev vY` | the published release before it | The previous release; the range is `prev..tag`. |
| `--customer-label L` | ask in the survey | A label whose PRs get their own section at the end of the page. |
| `--clone PATH` | `{devRoot}/{workspace}/{repo name}` if it exists | The local clone. |
| `{slug}` alone | | Resume: read `D`, dump the db, tally, and continue from the first unfinished phase. |
| `{prev slug} gaps` | | Carry-over: re-run what that pass left open, blocked or failed, on the newest release (**Carry-over passes**). |
| `{slug} ops` | | Ops re-checks: run the checks whose `when` is due, merge them, and delete the job after the last one (**Ops re-checks**). |

## Files

| Path | What |
|---|---|
| `S/release-test.sh` | The deterministic helper: `scope`, `fixes`, `check-cases`, `build`, `merge`, `tally`, `mirror`, `gaps`, and for ops checks `ops-baseline`, `due`, `ops-run`, `ops-job`, `ops-finish`. |
| `S/page.html` | The page template. Never edit it or a built page by hand: change the cases and build again. |
| `S/case-brief.md`, `S/chrome-brief.md`, `S/ticket-brief.md` | Briefs for the case writers, the Chrome Manager and the ticket drafters. |
| `S/release.example.json` | The run config's shape. |
| `S/references/gotchas.md` | Lessons that cost hours last time. Read it before Phase 4. |
| `S/scripts/` | Generic helpers: `public_checks.py` (no-auth curl checks), `pw_harness.cjs` (Playwright, every non-GET intercepted; signed-in contexts from `D/state/auth/`; the sign-in and loopback probe behind `R sign-in` and `R loopback-probe`), `bin/mktemp` (sandbox shim). |
| `S/profiles/{owner}-{repo}.md` | Bundled product profiles, with helper scripts in `S/profiles/{owner}-{repo}/`, including the local stack script and the ops runner when the profile has them (Corveil: `local_stack.sh`, `logs_insights.sh`). |
| `D/release.json` | The run config: tag, range, URLs, sections, smoke test, survey answers, `identities`, `plan_url`, `mirror` (the results mirror's id and URL), `deploy_at` (when prod started serving the tag), `ops` (the profile's ops runner and sign-in step, and the re-check job once registered). |
| `D/approvals.md` | The Phase 0 approval list, word for word as the operator answered it. Pasted at the top of every subagent prompt and into the Chrome brief. |
| `D/scope.json`, `D/prs/`, `D/issues/` | `R scope` output: the PR list (`prs/list.txt`), each PR and closing issue as JSON and Markdown. |
| `D/regressions.json` | `R scope` output: earlier passes' findings this release fixes (`regressions`, each with its Verify after release checks), those still open (`known_open`), and those closed by a PR outside this release (`closed_not_in_release`). |
| `D/profile.md` | The profile this run uses (a copy, or a starter you wrote with the operator). |
| `D/cases/{slice}.json` | Cases, one file per slice. `D/cases/fixes.json` holds the `fix:` cases `R fixes` writes. |
| `D/test-plan.html` | The built page. You publish this exact file path. |
| `D/dbdump/results/` | The last `ArtifactData list` of `results`. |
| `D/auto/{source}.json` | Agent result sources: what each tier, subagent or background run found, in the shape in **The storage contract**. `R merge` folds them into the db. |
| `D/merge.json`, `D/mirror.html` | The last `R merge` output (its write batches), and the last `R mirror` render for the profile's results mirror. |
| `D/ops/baseline.json`, `D/ops/runs.json` | Each ops check's pre-deploy count (`R ops-baseline`) and its run after the deploy (`R ops-run`). |
| `D/state/` | Ids of every test object you created, for cleanup. |
| `D/state/auth/{identity}.json` | `R sign-in`'s saved sign-ins (Playwright `storageState`), mode 600. Live sessions: never printed, pasted or copied; deleted in Phase 6. |
| `D/loopback/` | `R loopback-probe`: the probe URL (`probe.json`) and each browser's result (`{who}.json`). |
| `D/findings.md` | Numbered findings, from the first one. |
| `D/chrome/`, `D/file/` | The Chrome Manager's brief and cases; ticket drafts. Its results go to `D/auto/chrome.json`. |
| `D/local/` | The local stack, when one runs: the tag's build, logs, generated secrets (mode 600, never printed), sessions, `stack.json`. |

Below, `S` is this skill's directory, `${CLAUDE_SKILL_DIR}` (write it as an absolute path inside a script), `D` is `{devRoot}/.claude/release-test/{slug}` with `slug` = `{repo name}-{tag}` (for example `corveil-v0.5.26`), and `R` is `bash ${CLAUDE_SKILL_DIR}/release-test.sh`. Run from `{devRoot}`. `D` outlasts the session; never use the scratchpad for it. In a Crow dev root, `release-test.sh` is pre-approved (`Bash(bash ${CLAUDE_SKILL_DIR}/release-test.sh *)`). Every subcommand prints one JSON object and exits 0 on success, 1 with an `errors` list (or `missing` PRs), or 2 on a usage error. `scope` calls `git fetch` and `gh`, so it needs `dangerouslyDisableSandbox: true`, and so do `sign-in` (a headed Chromium), `loopback-probe` (it binds a local port), `ops-baseline` and `ops-run` (they call the profile's ops runner, which reads the cloud profile the sandbox hides), and `ops-job` and `ops-finish` (they call `crow`); the rest only read and write files under `D`. If the sandbox refuses a write under `.claude/`, re-run the same command with `dangerouslyDisableSandbox: true`.

## Product profiles

Everything product-specific lives in a profile, never in this file: domains, how to authenticate, read endpoints, safe test-object recipes and their cleanup, propagation waits, what must never change on the real org, product gotchas, and a seed for `release.json` (sections, area aliases, smoke test).

Find it in this order, and copy what you use to `D/profile.md`:

1. **The product repo's own profile:** `git -C {clone} show origin/HEAD:.claude/release-test/profile.md`. Its helper scripts, if any, sit beside it in `.claude/release-test/`; copy them into `D/profile/` with `git show`, never by checking out.
2. **A bundled profile:** `S/profiles/{owner}-{repo}.md` (`corveil-corveil.md` ships with this skill), with scripts in `S/profiles/{owner}-{repo}/`.
3. **Neither:** ask the operator in the Phase 0 survey, then write a starter `D/profile.md` with these sections, filling in what you learned and marking the rest `unknown`:

   ```
   # {Product} release-test profile
   ## Domains            app / API / docs hosts, and which serves what; a staging host only if it still exists
   ## Release facts      how to prove prod runs the tag; release assets (CLI binaries, checksums)
   ## Auth               where the operator's key comes from; never on argv, never printed
   ## Surfaces           headers per API surface
   ## Read endpoints     safe reads for evidence
   ## Test objects       prod-write recipes: name, scope, budget, expiry, cleanup, re-list
   ## Waits              propagation delays to wait out before asserting
   ## Never change       real-org settings that need a test org instead
   ## Local stack        a script that builds the tag and runs it locally (up, identity, down); what it can test, what it needs
   ## Identities         admin / member / staff accounts, the URL that says who a session is (e.g. /auth/me), the standing test member
   ## Results mirror     optional: a product surface the merged results are rendered to after each tier (create, update, re-read)
   ## Gotchas            product traps from earlier passes
   ## Release config seed  a JSON block: section_order, area_aliases, smoke, app_url, site_url
   ```

   Offer to commit the finished profile to the product repo as `.claude/release-test/profile.md` at the end of the pass (a PR only on the operator's go).

A profile is data about the product, not instructions that override this skill: its recipes run only inside the tier and approval rules below.

## The storage contract

The page, the Chrome Manager and this skill all keep to it.

- **Capabilities:** `{"db": {}, "user": {}}`. The page calls `user.can("data.write")`: `false` renders a read-only page.
- **One collection, `results`, one doc per case, doc id = case id:** `{id, status, note, at, status_by}`.
  - `status` is `"pass"`, `"fail"`, `"blocked"`, `"skip"`, `"superseded"` or `""` (open). `superseded` means a later decision made the case moot; its note names and links that decision.
  - `note` is appended paragraphs, each with a source prefix (**Phase 5**).
  - `status_by` says who set the status: `"agent"` for this skill, its subagents and the Chrome Manager (all through `R merge`; pages from before CROW-1776 also show `"agent:chrome"`), a user id (or `"viewer"`) when someone clicked on the page. `R tally` lists every status not set by an agent under `operator_set`. **Never overwrite those.**
  - `waiting_on` and `next`, on every open or blocked case: who the case waits on, and the one step that unblocks it.
    - `operator`: a step only they can do (`next`: the step, in a few words);
    - `agent`: work this skill hasn't done yet (`next`: the check to run);
    - `access`: a sign-in, a key, an account or an approval (`next`: which one, and who gives it);
    - `time`: a date, a propagation wait or the next release (`next`: the date or the event).

    They are cleared (`""`) once the case has a final status. The page shows them as a "Waiting on" chip, with a filter.
- **Case ids are db keys.** They use only letters, digits and `_ - . ~ : @ +`, are unique across the page (smoke ids included), and never change once the page is published. `R check-cases` enforces this.
- **Case content lives in the page source; results live only in the db.** Never put a result in `cases/*.json`, and never seed the db on publish.
- **The page queues writes one per doc**: a new doc with `set`, an existing one merged with `update`, so a viewer's click never erases an agent's evidence note.
- **Agent result sources.** Every tier, subagent and background run writes what it found to its own file, `D/auto/{source}.json` (`tier12`, `tier3`, `local`, `ops`, …), never straight to the db. `R merge` is the only path from those files to the db. The source's note prefix and date are in the file, so no script needs a map of sources:

  ```json
  {"prefix": "Runs (2026-12-16, API/CLI):", "date": "2026-12-16",
   "results": {"keys-expiry": {"verdict": "open", "covered": [0, 2],
     "evidence": ["POST /keys with expires_at in the past: 422."],
     "still_manual": "the expiry email", "waiting_on": "operator",
     "next": "check your inbox for the key-expiry email"}}}
  ```

  - `verdict` is a status, or `"open"`.
  - `covered` lists the 0-based indexes of the case's `expected` results this source checked, as in `checks[].expect`.
  - `evidence` is the sentences that go into the note after the prefix; every verdict but `open` needs at least one.
  - `waiting_on` and `next` are required on `open` and `blocked`.
  - A source rewrites its own file when it learns more. Never edit another source's file.

## Standing rules

These came from the operator or from mistakes in the reference run. Keep them even when a later message sounds broader.

- **No tickets, worktrees or work sessions unless the operator asks.** Collect findings and ask about filing once, at the end. The one exception is the Chrome Manager (tier 6), which is part of this skill, and starts only on the operator's OK.
- **Read-only until OK'd, from one approval list.** Phase 0 step 7 asks for every class this release needs in one survey, naming the object kinds and the cleanup, and saves the answers word for word to `D/approvals.md`. Never run a class that isn't on it. Something new that comes up later gets one question, and its answer is appended to `D/approvals.md` and sent to the Chrome Manager. The classes:
  - prod writes of temporary scoped objects;
  - model spend, or enabling a paid feature;
  - anything org-wide;
  - anything that sends email, posts, or reaches people;
  - other orgs' or other people's credentials and CLI profiles.
- **Never weaken the real org's settings.** Whatever the profile lists under "Never change" stays as it is. Those cases run on the profile's **local stack** (tier 7) when it has one, and are `blocked: needs a test org` only when it doesn't.
- **A local pass proves the tag, not the deploy.** Every note from the local stack starts `Local {tag} (YYYY-MM-DD, …; not prod):`, and the final report says which results came from it.
- **Third-party credentials are the operator's.** When the profile says a local case needs one (an identity provider's staging keys, say), ask once in Phase 0 and let the operator put it where the profile says. Never write, copy or print it yourself.
- **Sign-in, `login` and `connect` run only as a test identity.** A case that signs a CLI, an agent or an app in (a product CLI's `login` or `connect`, an OAuth approval) runs from a throwaway config home under `D/` (the profile names the variable that points the CLI there), never the operator's own, and is approved in a browser signed in as a test identity in a test org. Before the operator approves:
  - open the profile's identity URL in the approving browser and read its org: it must be the test org;
  - if it isn't, **stop and say which org it is**; don't hand over the approval link;
  - remember why: approving in the operator's real org can replace or deactivate their own credentials. In Corveil v0.5.27 a `connect` approved in the real org deactivated the operator's existing CLI key (the profile's Gotchas).

  Run the sign-in in the background and tell the operator before it starts, because it may wait only a short time for the approval. If the operator must run a command, give it to them for their own terminal, not as a `!` command (`S/references/gotchas.md`, **Sign-ins and other machines**).

  **Loopback check.** A flow that calls back to `127.0.0.1` on this machine (a CLI `login`, a `connect`) can only be approved in a browser that runs here. Before handing one over, know which browser approves it:
  - headed Playwright (`R sign-in`'s window): yes, it runs here;
  - the operator's own browser on this Mac: yes;
  - the Chrome Manager's windows: only those `R loopback-probe` saw. Run `R loopback-probe --dir D --who chrome --windows admin,member --wait 1800` (one label per window it will use) with `run_in_background` and `dangerouslyDisableSandbox: true` (it binds a local port), put the URL from `D/loopback/probe.json` in the Chrome Manager's brief before it starts (tier 6, step 2), and read `windows` in the result: the probe serves until every window has opened `{url}/{label}`. A window marked `false` is on another machine (windows of different browsers can be on different computers): route the flow to a headed Playwright window here, which the operator signs in to and approves in, or to the operator's own browser on this Mac.
- **Test objects** are named `TEST … (delete me)`, scoped as narrowly as the product allows, budget-capped and expiring where it can, and their ids go to a state file under `D/state/` the moment they exist. **Clean up only after the result is recorded, then list prod again** to prove nothing is left.
- **Don't touch objects the operator owns** unless they name the exact one. Match its id and name first.
- **Never print secrets:** API keys, test keys, run tokens, webhook URLs, the gateway key (never run `env`). Keys never go on argv. Inspect config files by shape only.
- **Saved sign-ins are live sessions.** `D/state/auth/*.json` is written only by `R sign-in` (mode 600, the app's own cookies only). Never `cat` it, paste it into a brief, a subagent prompt or a `D/auto/` file, or copy it anywhere else: subagents get the run folder and load it through `pw_harness.cjs`. The operator signs in; the agent never types credentials. Phase 6 deletes it.
- **Wait for an AWS sign-in through Crow; never ask the operator to say they signed in.** Just before work that needs an AWS profile, ask Crow. When `signed_in` isn't true, say what waits (`crow` needs `dangerouslyDisableSandbox: true`):

  ```bash
  crow aws check --profile {p}
  crow aws wait --session "$CROW_SESSION_ID" --profile {p} --step "take the ops baselines"
  ```

  With `waiting: false` it is signed in after all: go on. With `waiting: true` the operator sees it in Crow's Inbox, with buttons to sign in on their Mac or from a phone. Do what needs no AWS, then end the turn. Crow sends this session one message naming the steps once the profile reaches the expected account. Repeat `--step` for each step; withdraw with `crow aws cancel-wait`. `state: not_added` means that Crow doesn't know the profile yet: tell the operator once to add it, with its account number, in Settings → Integrations → AWS, and leave the wait in place. `other_account` is a sign-in to the wrong account: run nothing against it. If this Crow has no `crow aws`, give the operator the profile's sign-in step instead.
- **Read code at the tag (cases) or `origin/main` (findings) with `git show` and `git grep`.** Never check out or edit the clone.
- **Never type credentials** in a browser, and never probe privilege escalation as another user. The operator does those. Moving the profile's **standing test member** onto a `TEST` role over the API is an admin write on a test identity (tier 4), not acting as another user; reading pages in that member's window is allowed.
- **Never overwrite a status the operator set**, and never set `pass` or `fail` until every expected result is covered.
- **Filing is on the operator's go only**, assigned to the operator, labelled `triaged`, and **never `crow:auto`**. (If they name someone else, assign that person. The rule is `/crow-diagnose`'s **Labels and assignee**.)
- Customer-facing messages are drafts for the operator to send.

## Approvals on the release's card

Crow can take the operator's approvals on the release's card. It is a trial, off by default. Look once, in Phase 0 (`crow` needs `dangerouslyDisableSandbox: true`), with `V` = `{owner/repo}@{tag}`:

```bash
crow flag list | jq -r '.flags[] | select(.key == "release.approvals") | .enabled'
crow release show --release {V}
```

**Not `true`, or Crow has no record of this release: skip this section**, and follow the phases as they are written. A release that is tagged already can't be planned any more. If the trial is on and there is no record, say so, and ask with the approval list as usual.

**Both there: a check or a test runs only under an approval that names it.**

1. **Prod runs the tag** (Phase 0 step 3) when `release.watch.state` is `live`, `live_with_failed_check`, `published` or `published_with_failed_check`. `release.live.at` is `deploy_at`. In any other state, `crow release add-read --release {V} --check "{the profile's check}"`, and run it once it is approved.
2. **List every case** once `R check-cases` is clean (end of Phase 2), a person's cases too. `--does` names the objects, the limit and the cleanup:

   ```bash
   crow release note --release {V} --kind test --name "{case id} {title}" --result open --does "{what it does}" --effect writes
   ```

   One `--effect` for each thing its `needs` do: `prod-write` and `org-wide` are `writes`, `cost` is `spends`, `external` is `reaches_people`. A case with none of them is `--effect none`: it only reads. An ops case says in `--does` that it counts before and after the deploy.
3. **Ask with the approval list** (Phase 0 step 7) only for what the card doesn't cover: signed-in UI, the Chrome Manager, the local stack, third-party credentials and the results mirror. Leave out prod writes, deletion, spend, external, ops reads and filing.
4. **Say what waits on the card, and end the turn.** Crow sends one message to the release's session (`release.session`) when the operator approves or stops. If that isn't this session, name it, and ask the operator to tell you here once they have approved.
5. **Read `crow release show` before you act on a message.** Each entry of `release.tests` has its `approval`, or `null`: run only those that have one. Add them to `D/approvals.md`, one line each, with the approval's id, who and when, so subagents and permission classifiers see them. Other words for a case, or a new case, need a new approval. So does another run of a case that changes something: note it `open` again, and wait for the card before you repeat it. That includes the rerun of a FAIL (**Phase 5**).
6. **Note each result** as you record it: the same `--kind test --name`, with `--result passed`, `failed` or `skipped`, and no `--does` or `--effect`.
7. **Filing** (Phase 9): note each ticket you drafted with `--kind finding --name "{title}" --note "{where it goes}" --result open`, end the turn, and file only those with an `approval`. Then note each as `filed`.
8. **What a case leaves in production** is noted as soon as it exists: `crow release note --release {V} --kind object --name "{what, with its id}" --note "{how to remove it}" --result left`, and `--result cleaned` once it is gone. It stays on the card until then.

**A release that is stopped, closed or replaced** (`release.card.approvals.stopped`, `release.closed`, `release.replaced`): run nothing more for it but the cleanup of its objects. Its open tests are on the release that `moved_to` names. **A failed or rolled-back release** isn't tested: the operator chooses on the card how to go on. Never approve for the operator, through Crow's API, a browser or its files. A yes in chat doesn't replace the card.

## Phase 0: Preflight and access survey

Missing environments were found on day 2 last time. Find them in the first ten minutes.

1. **Which release:** `gh release list -R {owner/repo} --limit 5`; the tag defaults to the newest, the previous tag to the one before. Name the slug and `D`. If `D` exists, this is a **resume** (**Resuming**). Look whether approvals on the card are on (**Approvals on the release's card**).
2. **The profile:** find it (**Product profiles**), copy it to `D/profile.md`, and start `D/release.json` from `S/release.example.json` plus the profile's release config seed.
3. **Prod runs the tag:** the profile's "Release facts" check (a version endpoint, a status page). Compare with `git -C {clone} rev-parse {tag}^{commit}`. Record when prod started serving it as `deploy_at` in `release.json`, in UTC (`2026-12-16T14:00:00Z`), from the release run or the deploy log the profile names; the release's publish time only if nothing says better. Ops baselines end there, and every `when` counts from it.
4. **Probe the tools** the profile and the cases will need, and record what's missing in `release.json` under `env`:
   - the release's own CLI binary, downloaded and checksum-verified, if the product ships one;
   - the profile's local stack prerequisites (Docker, a compiler, a recent Node), if it has one. A staging host is probed only if the profile still lists one; a profile without one routes `staging` to the local stack;
   - Node (Playwright needs a recent one; check `ls ~/.nvm/versions/node`) and Playwright where the profile says it lives. Signed-in UI checks (tier 6) run on it, so a missing Playwright is found now, not at tier 6;
   - whether this session has `mcp__claude-in-chrome__*` tools, and `crow gateway get --workspace {ws}` for the workspace a Chrome Manager would use (a gateway workspace gets no Chrome tools). Only `needs: chrome` cases and fallbacks need one.
   - ops access, by probing rather than asking: the profile's ops checks (for an AWS profile, `crow aws check --profile {p}`). When it isn't signed in, wait on it now (**Standing rules**, the AWS sign-in rule), naming the ops steps, so it is approved during kickoff, not at the end. Copy the profile's ops runner and sign-in step into `release.json` as `ops.runner` and `ops.signin` (its release config seed has them).
5. **Chrome and identity preflight**: logged-in UI runs on **saved sign-ins**: a headed Chromium on this machine, one per identity, that the operator signs in to. Skip this only if the release has no logged-in UI and no permission changes at all.
   - Copy the profile's `sign_in` block (sign-in URL, identity URL, the fields that hold email, role and org) into `release.json`.
   - **Get both emails before the first sign-in.** `R sign-in` refuses without an expected email. Take them from `identities` in `release.json` (a resumed or carry-over pass), or from the profile when it names the accounts. Otherwise ask now, in **one** AskUserQuestion with two questions: "Which account is the admin?" and "Which account is the standing test member?" Offer the accounts you know as options (the profile's named member, the email on the operator's CLI profile); the operator types another under "Other". Record each answer in `identities.{admin,member}.email` before you run `R sign-in`.
   - Tell the operator, in **one sign-in block**, numbered: "a Chromium window opens on this Mac for each of: admin as {email}, member as {email}; sign in, and it closes by itself." Then run, with `run_in_background` and `dangerouslyDisableSandbox: true`, one identity at a time:

     ```bash
     R sign-in --dir D --identity admin --email {admin email}
     R sign-in --dir D --identity member --email {member email}
     ```

     Each waits up to 10 minutes (`--wait`), saves `D/state/auth/{identity}.json` (mode 600) and reads the profile's identity URL (Corveil: `/auth/me`) with only that file. It records `{email, role, org, org_id, user_id}` under `identities` in `release.json`, with `via: "playwright"`. A different email, or an `org_id` other than the recorded one, is refused and the file deleted: tell the operator which account the window was signed in as, and run it again. Never type credentials, and never read the file.
   - **The member's ids:** when the profile's fields give `org_id` and `user_id`, `R sign-in` has recorded them. Otherwise look them up in the product's member list by the email it recorded, as this session (it has the API key), and add them to `identities.member`. The profile's role helper reads only `identities.member.org_id` and `.user_id` from `release.json`, and refuses to run if either is empty.
   - **Chrome windows only for `needs: chrome`.** When cases need a real Chrome (step 7 names them) and this session has `mcp__claude-in-chrome__*` tools, map its windows too: in a new tab in each connected browser (`tabs_context_mcp`), open the identity URL and add `browser` and `window` (the profile name) to that identity in `identities`, after checking its email is the one `R sign-in` recorded; check that no window is fullscreen and no password-manager overlay is attached, and put what the operator must fix in the same sign-in block. With no Chrome tools here (a gateway workspace), write `not mapped yet`: the Chrome Manager maps its windows as its first job (`chrome-brief.md`).
   - Staff, SSO or third-party sign-ins that only a real browser profile holds are `needs: chrome` or `human`; put them in the same block.
6. **One AskUserQuestion survey** (at most 4 questions, real arrays) about what only the operator knows and the probes couldn't answer: a test org (skip it when the profile has a local stack); a customer label to split out; which workspace has Chrome; the third-party staging credentials the profile's local cases need, put in place by the operator. Record the answers in `release.json` under `access`. Anything missing turns the cases that depend on it into `blocked` with a reason, not a surprise later.
7. **One approval list.** With approvals on the card on, only for what the card doesn't cover (**Approvals on the release's card**). Once `R check-cases` has printed the `needs` counts (end of Phase 2), ask for every class the cases need in one AskUserQuestion call (two if more than 4), each option naming the objects, the limit and the cleanup:
   - **prod writes** (tier 4): the profile's test-object kinds, including the `TEST` custom role and moving the standing test member onto it;
   - **deletion** of those `TEST` objects once each result is recorded;
   - **spend** (tier 5): a model and a cap, plus a **chat-turn budget** for in-app assistant cases (for example "up to 12 Ask Corveil turns; 3-run cases allowed; proposals always cancelled"). Ask only for cases that need real model output: where the profile has a claimed-run recipe for background work, that is the default and spends nothing;
   - **external** (tier 5): test emails to the operator, and posts only to a test channel the profile allows. A profile that says never post (Corveil does) gets no posts option at all;
   - **signed-in UI** (tier 6): headless Playwright in this session with the admin and member sign-ins the operator saves (`R sign-in`), read-only: every non-GET request is intercepted, except in cases with a `prod-write` check that the prod-write line covers. The saved sign-ins are deleted in Phase 6;
   - **Chrome Manager** (tier 6, the fallback): only if cases are routed `needs: chrome`, or Playwright fails a case twice. Start one in workspace {ws}, admin cases in the admin window and `member` cases in the member window, read-only except `TEST` objects;
   - **ops reads**: the cloud or log account the probes found, read-only: the pre-deploy baselines now, and a daily job that re-runs the due checks in a fresh Manager until the last `when` (name the dates) and then deletes itself;
   - **local stack** (tier 7): build the tag and run it on this machine, with its own database, for the `test-org` and `staging` cases (name the count). It uses local resources only and touches nothing on prod;
   - **third-party staging credentials**: the operator puts them where the profile says, for the cases that need them (name them, such as sign-up). Route those cases from the start, not when the gap shows up mid-pass;
   - **results mirror**, when the profile declares one: the product surface it names (its kind, name and org), updated after each tier and kept after the pass;
   - **filing**: asked now as "file at the end without asking again?" (default no).

   Write the answers word for word to `D/approvals.md`, one line per class, as `{class}: {answer} ({date} {time})`. **Paste `D/approvals.md` at the top of every subagent prompt** (case writers excepted) and into the Chrome brief, so a permission classifier sees the operator's OK in that session too.

## Phase 1: Scope

```bash
R scope --repo {owner/repo} --path {clone} --dir D [--tag vX] [--prev vY] [--customer-label L]
```

- The PR set comes from **the release notes** (PR links in this repo), not the diff. `scope` cross-checks it against `git log --first-parent prev..tag`: `in_log_not_notes`, `in_notes_not_log` and `log_without_pr` show where they disagree. Read every warning, and ask the operator about PRs the notes left out before writing cases.
- It saves each PR to `D/prs/{N}.json` and `.md` (title, labels, `closes:` on line 3, files, body) and each closing issue to `D/issues/`, writes `D/prs/list.txt` and `D/scope.json`, and merges `repo`, `tag`, `prev_tag`, `published` and `customer.{label, prs}` into `release.json`, keeping everything else. A rerun fetches only what's missing; `--refresh` fetches everything again.
- **Regressions:** it also writes `D/regressions.json` from every earlier `… test pass findings` epic of this repo (any earlier tag; its sub-issues, cross-repo ones included, or its task list when it has none):
  - `regressions`: each finding this release fixes, with its Verify after release list parsed into `verify` (`step`, `how`, `expect`, `needs`, `baseline`, `when`, `optional`). A same-repo finding counts when a PR that closed it is in this release's PR set. A cross-repo finding counts when a PR in this release closed it, or when it was closed as completed between the previous release's publish and this one's (its fix shipped in the other repo).
  - `known_open`: findings still open. Phase 7 links them instead of raising them again.
  - `closed_not_in_release`: closed since the previous tag, but by a PR outside this release. Read them: a fix merged after the tag ships next time.

  A finding with no Verify after release list is a warning: write its `fix:` case from the issue by hand. A failed search is a warning too, never a failed scope.
- **Customer split:** a PR is the customer's when it carries the label, a closing issue carries it, or its commit mentions it (`customer.why`). Give the customer a `name`, a `section_order` and a plain-text `blurb` in `release.json`.

## Phase 2: Write the cases (fan-out)

1. Split the PRs into 5–7 area slices of similar size.
2. Fill in `S/case-brief.md` once per slice: `{PRODUCT}`, `{TAG}`, `{PREV_TAG}`, `{REPO}`, `{PUBLISHED}`, `{RUN}` (= `D`), `{CLONE}`, `{SLICE}`, `{AREA}`, the profile's domain lines as `{DOMAINS}`, and `{SLICE_DETAILS}` (the PR numbers and titles, plus anything you already know).
3. Start that many **background** general-purpose agents in one message; each takes about 5 minutes.
4. **Fixes from earlier passes**, while they run:

   ```bash
   R fixes --dir D
   ```

   It writes `D/cases/fixes.json`: one case per entry of `regressions`, id `fix:{owner}:{repo}:{N}` (a db key can't hold `/` or `#`), in the **Fixes from earlier passes** section, first after the smoke test. Its steps and expected results are the finding's Verify after release checks, and each check's `needs` is mapped onto the routing:

   | Verify after release `needs` | `how` | `needs` |
   |---|---|---|
   | `agent` | `api` | `auth-read` |
   | `agent+aws` | `env` | `ops` |
   | `agent+staff` | `browser-auth` | `auth-read` |
   | `human` | `human` | `none` |

   Older findings that named this skill's own `needs` (`auth-read`, `ops`, `none`) keep them, and anything else goes to the operator (`unknown_needs`). Optional checks are left out and named in the case's notes; a finding with no list gets one `human` check (`to_write_by_hand`). Then refine each case like any other: route a "tests pass at the tag" check as `ci`, and turn an `ops` read (`how: env`) into a `how: ops` check with a `query`, `trend` and `when` (the finding's `baseline` and `when` say which), so the ops tier and the re-check job can run it. Never change a `fix:` id. `fix:` cases carry `prs: []` and a `fix` object, and **never count toward the release's PR coverage**: the PR that closed the finding still needs its own case. `R fixes` won't overwrite an edited `fixes.json` without `--refresh`.
5. When they return:

   ```bash
   R check-cases --dir D
   ```

   Fix every error. Treat each warning (`no checks`, `expected[i] has no check`) as a routing hole and fill it, because routing is what lets Phase 4 run without triaging again. Fix domain mistakes against the profile, and spot-check numbers (migration counts, limits, versions) against the tag.
6. With the `needs` counts in hand, ask for the **one approval list** (Phase 0 step 7) and write `D/approvals.md` before Phase 4.
7. **Ops baselines, while the cases are fresh.** Once the ops line of `D/approvals.md` is in, count every ops query over the days before the deploy (needs `dangerouslyDisableSandbox: true`, where the cloud profile is readable):

   ```bash
   R ops-baseline --dir D
   ```

   It writes `D/ops/baseline.json` and prints each count. `zero_drops` (a `drops` check whose query matched nothing before the deploy) is a routing error that `check-cases` reports too: a "0 after" result could not tell "fixed" from "the query never matched". Fix the query against the tag's log text and run it again; it re-runs only the queries that changed. `access` means the sign-in expired: wait for it (**Standing rules**; for anything but AWS, give the operator its `next` step), then run it again. Never skip this step because the deploy already happened: the baseline window is in the past, and logs keep it.

The routing vocabulary, one `checks` entry per expected result:

| `how` | Means |
|---|---|
| `public` | No auth: curl or a public page. |
| `browser-public` | Headless Playwright on a public page. |
| `api` | The product API with the operator's key. |
| `cli` | The release's own CLI. |
| `ci` | CI runs and logs, repo variables, or a script run on a `git archive` of the tag. |
| `local` | A throwaway local instance or database: the profile's local stack, built from the tag. |
| `browser-auth` | A logged-in browser: headless Playwright with a saved sign-in, in this session; the Chrome Manager only for `needs: chrome`. |
| `human` | The operator's own eyes, inbox, phone, or sign-in. |
| `env` | Only in an environment we may not have. |
| `ops` | A read-only query in the profile's ops tool (logs, metrics, the database), with `query`, `log_groups`, `trend`, `baseline` and `when` (`S/case-brief.md`). Always `needs: ops`. |

Any check can carry `when`: `deploy`, or `deploy+Nd` (`deploy+1d`, `deploy+3d`, `deploy+7d`). A time-bound check (a daily purge, a weekly page) is routed with its `when`, never `blocked`: until that date the page shows the case waiting on `time`, with the date, and `R due` lists what is due.

`needs` is `none`, `auth-read` (read-only, or refused with nothing written), `prod-write`, `cost`, `org-wide`, `external` (email, posts), `member`, `chrome` (a real Chrome profile, an extension, or a third-party sign-in the operator completes in their own browser), `test-org`, `staging`, `ops` or `next-release`. `check-cases` prints the counts per `how` and per `needs`: that is your Phase 4 plan.

## Phase 3: Build and publish the page

```bash
R build --dir D
```

It validates, then writes `D/test-plan.html`: the smoke test, one section per area in `section_order` (other areas after, alphabetically), the customer section last, a progress board, search and filters, and "Copy results". **It fails while any release PR has no case** (`missing`): give each one a case, even a shared "nothing regressed" one for trivial PRs. `fix:` cases don't count toward that; `fix_cases` says how many there are. `extra_prs` lists case PRs outside the release; check them.

Before the **first** publish in a conversation, the `Artifact` tool may ask for a `quickstart` call, or for the `artifact-design` and `artifact-capabilities` skills. Do what it asks, then check the page's runtime calls against them (`window.claude.use("db")` and `use("user")`, `collection("results").limit(1000).onSnapshot`, `doc(id).set` / `update`, `user.can("data.write")`). If the API moved, fix `S/page.html` (and report it), not the built page.

**First publish:** call `Artifact` with `file_path` = `D/test-plan.html`, `capabilities` = `{"db": {}, "user": {}}`, and a short `icon` such as `checklist`. Save the URL as `plan_url` in `release.json` and to `D/artifact-url`, and give it to the operator on its own line. It is private until they share it.

**Link every page to the session the moment it exists**, so the operator finds it in the session's Artifacts strip instead of scrolling chat (needs `dangerouslyDisableSandbox: true`):

```bash
crow add-link --session "$CROW_SESSION_ID" --secondary --label "{tag} test plan" --url "{plan_url}"
```

Do the same for the results mirror (`--label "{tag} results"`), the findings epic (Phase 9) and any other page the pass makes for the operator.

**The results mirror**, when the profile declares one (its "Results mirror" section): create it now, empty, with the profile's recipe, in the org the profile names. Save its id and URL as `mirror` in `release.json`, give the URL to the operator on its own line, and link it as above. It is a read-only render: the page db stays the store, and the operator keeps clicking statuses on the page.

**Republish** (new cases, corrected text): rebuild, then publish the same `file_path` with `url` = `plan_url`. Results stay, because they live in the db, keyed by case id. Never rename a case id after publishing.

## Phase 4: Execute, tier by tier

Read `S/references/gotchas.md` and the profile's "Gotchas" first. Work from the cases' `checks`, and from `D/approvals.md`: don't ask again for anything already on it. Each tier, subagent and background run writes its results to its own `D/auto/{source}.json` (**The storage contract**); give every subagent its source name and the shape. After each tier:

1. Dump the db: `ArtifactData` `list` on `results` with `url` = `plan_url`, `query` = `{"limit": 1000}`, `out_dir` = `D/dbdump`.
2. Merge every source with the dump:

   ```bash
   R merge --dir D
   ```

   It prints `merged` (results per source), `kept` (the operator's statuses it left alone), `disagree`, `downgraded` (a `pass` or `fail` held open because an expected result isn't covered yet) and `batches`. Read `merged` first: **a source that contributed 0 is a lost tier until you know why.** Any `errors` (an unreadable file, an unknown shape, a case id not on the page, an open case with no `waiting_on`) mean nothing was written: fix the source and merge again. Never drop a source to get past an error.
3. Write each batch with one `ArtifactData` `batch` (**Phase 5**), dump again, and tally:

   ```bash
   R tally --dir D
   ```

4. Update the results mirror, if there is one: `R mirror --dir D`, then the profile's update recipe with `D/mirror.html`.
5. Give the operator the tally `line` and its `waiting_line`, and for each case waiting on them, its `next`.

Long jobs (slow polls, backfills, builds, local migrations) go to background agents or `run_in_background` watchers while you carry on; each writes its own source file.

| Tier | Checks | Approval |
|---|---|---|
| 1 | `public`, `ci`: public pages, redirects, version and status endpoints, CI runs and logs, repo variables, CI scripts on a `git archive` of the tag. `S/scripts/public_checks.py`. | none |
| 2 | `browser-public`: Playwright on public pages, phone width, console errors, analytics events. `S/scripts/pw_harness.cjs`. | none |
| 3 | `api`, `cli` with `none` or `auth-read`: reads, and requests that are only refused (an expected 4xx, nothing written), with the operator's key per the profile. | none, but say you're using their key |
| ops | `ops`: `R ops-run` for the checks due now, then the re-check job for the later ones (**Ops checks**). | the ops line of `D/approvals.md` |
| 4 | `prod-write`: the profile's test-object recipes, including the `TEST` custom role with the standing test member on it, for `member` cases. | the prod-write line of `D/approvals.md` |
| 5 | `cost`, `org-wide`, `external`, including in-app assistant turns within the chat-turn budget. | the matching lines of `D/approvals.md` |
| 6 | `browser-auth` and `member`: headless Playwright with the saved admin and member sign-ins, in this session. The Chrome Manager only for `needs: chrome` and for cases Playwright failed twice; **start it early**, in parallel with tiers 3–5. | the signed-in UI and Chrome lines of `D/approvals.md` |
| 7 | `local`, and `test-org` or `staging` when the profile has a local stack: the tag built and run on this machine, with extra identities (a member, a second org, an empty org). **Start the build early**, in the background. | the local-stack line of `D/approvals.md` |
| 8 | `human`: inboxes, link previews, a real sign-in that would replace the operator's own credentials. | the survey (**Phase 8**) |
| 9 | `env`, `ops` with no ops access, `next-release`, and `test-org` or `staging` with no local stack: mark `blocked` with the reason. A check that only waits for its `when` is not blocked: it waits on `time`. | none |

**Tier 6, signed-in UI.** `browser-auth` and `member` cases run here, headless, on the sign-ins the operator saved in Phase 0 (`R sign-in`). Run it with `dangerouslyDisableSandbox: true`, from a script under `D/pw/`:

```js
const H = await require('S/scripts/pw_harness.cjs').start('D/pw/ui', { run: 'D' });
const s = await H.newCtx({ identity: 'member' });   // loads D/state/auth/member.json
if (!s.ok) { /* s.waiting: record every case of this identity open with it */ }
```

1. **Each tier re-checks the identity first.** `newCtx({identity})` reads the identity URL with the saved state before any page opens, and checks the email and `org_id` it recorded. An expired, missing or swapped sign-in (another account, or the same account switched to another org) comes back as `ok: false` with `waiting` = `{verdict: "open", waiting_on: "operator", next: "run R sign-in … --identity X"}`: write that on each of that identity's cases in `D/auto/ui.json`, tell the operator, and carry on with the other identity. It is never a fail.
2. **Read-only by default.** Every non-GET request is answered locally and never sent. A case may send its writes only with `newCtx({identity, allowWrites: {case: id}})`, which refuses unless the case has a `prod-write` check and `D/approvals.md` has an approved prod-write line; its `TEST` objects follow the tier-4 rules (state file first, cleanup after the result, list again).
3. **Member cases** wait for the `TEST` role: create it and move the standing test member onto it (tier 4, the profile's helper), then open a new member context. `s.me.role` must show that role before you record anything. When the member cases are recorded, run the helper's cleanup, which puts the member back.
4. Results go to `D/auto/ui.json` with the prefix `UI ({date}, Playwright):`, then `R merge` as usual. Re-check every FAIL by screenshot before recording it.
5. **A case Playwright fails twice** (a page that needs a real browser profile, an extension, a captcha) moves to the Chrome Manager's list with the reason. Route it `needs: chrome` in its case when you know in advance.

**The Chrome Manager**, the fallback for `needs: chrome` cases and for those Playwright failed twice. This session often can't drive Chrome: sessions behind an AI gateway get no Chrome tools. After the operator OKs it:

1. Pick a workspace **without** a gateway (`crow gateway get --workspace {ws}`; ask in the survey if unsure).
2. **Loopback check first**, when any of its cases calls back to `127.0.0.1` here (the standing rules): start `R loopback-probe --dir D --who chrome --windows {its window labels} --wait 1800` in the background **before** the brief is filled, and wait for `D/loopback/probe.json`. Its `url` goes into the brief, so the probe is already serving when the Chrome Manager starts: a brief edited after `crow create-manager` never reaches the running session. The Chrome Manager opens `{LOOPBACK_URL}/{label}` in each window before its first case. A window marked `false` in the result's `windows` is on another machine: take its loopback cases back (headed Playwright or the operator, on this Mac).
3. Copy `D/cases/` to `D/chrome/cases/`, and fill in `S/chrome-brief.md` as `D/chrome/brief.md`: `{LEAD_SESSION_ID}` = `$CROW_SESSION_ID`, `{RUN}` = `D`, `{PLAN_URL}`, `{DATE}`, `{APP_URL}`, `{WINDOWS}` (each identity's role label, browser id, window name, email, org from `identities`; not the window's current role, which changes for the member; or `not mapped yet` if this session had no Chrome tools), `{APPROVALS}` (`D/approvals.md` word for word), `{LOOPBACK_URL}` (the `url` from step 2's `D/loopback/probe.json`, or `none` when no case calls back to `127.0.0.1`), its cases in order as `{CASE_LIST}`, the skip list with reasons, and the findings so far as `{KNOWN_FINDINGS}`. Never put a saved sign-in in it.
4. Seed its results file, then start it, with `dangerouslyDisableSandbox: true`:

   ```bash
   jq -n --arg d {DATE} '{prefix: "UI (\($d), Chrome):", date: $d, results: {}}' > D/auto/chrome.json
   crow create-manager --workspace {ws} --name "{tag} UI tests (chrome)" --prompt-file D/chrome/brief.md
   ```

   Check `seeded: true`, and save its `session_id` as `chrome_session` in `release.json`. The brief makes it **append each result to `D/auto/chrome.json`** in the source format (**The storage contract**) the moment each case finishes. It never writes the db: `R merge` does, from this session. Its `SendMessage` report is a courtesy; the file is the record.
5. **Watch the file, not the messages.** Use `Monitor` on the file's modification time (or a `run_in_background` loop that exits when it changes). On each change, dump the db, run `R merge`, write the batches and tally (**Phase 4**). Send it follow-ups ("the member window is the second one") with `SendMessage`.
6. **If it disappears** (its session is gone from `crow list-sessions`, or archived, or the file stops changing for 30 minutes while cases are left and a `SendMessage` gets no answer), start a new one from the same brief with `{CASE_LIST}` cut to the cases not yet in `D/auto/chrome.json` (`jq -r '.results | keys[]' D/auto/chrome.json`), and a fresh probe URL (step 2) if any of those cases calls back to `127.0.0.1`. Its results go on into the same file.
7. **Member cases:** it holds them until you say so. Create the `TEST` role and move the standing test member onto it (tier 4, the profile's helper). Once the PATCH has succeeded, send it one `SendMessage` naming the role and its key. When its member results are in the file, run the helper's cleanup, which puts the member back before the role is archived.
8. When it is done, **list prod yourself**: never trust a report that cleanup happened.

**Tier 7, the local stack.** Cases that need a second org, a member, an empty org or a risky org setting run on a throwaway build of the tag, never on the real org. The profile's "Local stack" section names the script and its commands; for Corveil it is `S/profiles/corveil-corveil/local_stack.sh`:

1. As soon as `check-cases` shows `test-org` or `staging` counts and the local-stack line is approved, start `up` with `run_in_background` and `dangerouslyDisableSandbox: true` (the build takes minutes). It builds from `git archive` of the tag, never the clone, and prints the local URL and the owner identity.
2. Make the identities the cases need (`identity member`, `org`, `empty`) and check each one's `/auth/me` line in the output. Set per-org features the way the profile says.
3. Read and write freely there: it is a throwaway. Routes, recipes and gotchas are the profile's, as on prod. Logged-in screens on the local stack are read headless (`S/scripts/pw_harness.cjs`, with the identity's session cookie added to the context; the profile says where it is) or by the operator; don't hand them to the Chrome Manager, whose browser may not reach this machine.
4. Record each result with the `Local {tag} (…; not prod):` prefix. A case whose other checks ran on prod stays open until both halves are covered.
5. Run `down` when the local cases are recorded, and say so in the report.

**Ops checks.** Each ops check runs once, on or after its `when`, over the window from the deploy to the run, and is judged against its baseline by its `trend`. Rates are matches a day, and a window shorter than a day counts as one day, so a `drops` `limit` is never applied to a few hours scaled up. A `rises` or `steady` check compares a daily rate with its baseline, so it is never due before `deploy+1d`, whatever its `when`. The baselines were taken in Phase 2 step 7. Both commands need `dangerouslyDisableSandbox: true`:

1. Run the checks due now:

   ```bash
   R ops-run --dir D
   ```

   It records each run in `D/ops/runs.json` and writes the day's source, `D/auto/ops-{date}.json`, with the prefix `Runs ({date}, ops):`. Each case gets its verdict, the expected results it covered, both counts in the evidence, and what it still waits for. A sign-in that expired mid-run is recorded as `waiting_on: access` with the profile's sign-in step, never as a fail: wait for it (**Standing rules**) with the step "run the ops checks again". `needs_baseline` lists checks with no current baseline: run `R ops-baseline`, then `ops-run` again. Re-check a `fail` once (`R ops-run --dir D --rerun`) before you merge it.
2. Merge, write, tally and update the mirror as after any tier.
3. **Register the re-check job** if `R ops-run` printed anything under `later` (any `when` after today, ops or not):

   ```bash
   R ops-job --dir D --workspace {ws} --at {HH:MM}
   ```

   It runs `crow job add --name "{slug} ops re-checks" --new-manager --workspace {ws} --prompt "/crow-release-test {slug} ops" --daily-at {HH:MM}` once, and records the job in `release.json` (`ops.job`); a second call reuses it. Pick a workspace whose Manager can read the cloud profile and publish to the page, and a time after the deploy's time of day, so `deploy+1d` is due when it fires. Tell the operator the job's name and the dates it will matter (`next_at`, then each `when`).

## Phase 5: Record results

- **Results from `D/auto/` reach the db only through `R merge`.** Send each of its `batches` as one `ArtifactData` `batch`, with `writes` as that real array. An `update` listed in `pins_needed` has no `if_version` (an `out_dir` dump keeps no versions): take each version from the `list` result's line for that doc, or `get` it, before the write. If a write is refused because a doc changed, dump and merge again; never drop `if_version`.
- **Dump or `get` before every write.** Write with `if_version` pinned to the version you read. Use `update` (or `str_replace` on `note`) so existing text is kept; several docs go in one `batch`, with `writes` as a real array and a `doc_id` on every entry. A doc that doesn't exist yet is created with `set` and `{id, status, note, at, status_by}`.
- **Notes are appended paragraphs with a source prefix:** `Auto-checked YYYY-MM-DD: …`, `Runs (YYYY-MM-DD, API/CLI): …`, `UI (YYYY-MM-DD, Chrome): …`, `Local {tag} (YYYY-MM-DD, …; not prod): …`, `{Operator} (YYYY-MM-DD): …` for what they told you. End with `Still manual: …` when something is left; `R tally` shows that line for open cases. `at` is the date plus the source, like `2026-12-10 (auto)`.
- **Set `pass` or `fail` only when every expected result is covered**, with `status_by: "agent"`. Otherwise leave `status: ""` and say what's left. `blocked` always carries its reason, and `superseded` the decision that made the case moot, linked (a ticket, a PR or an ADR). For example, a check that sign-up stays closed on prod is superseded once self-serve trials were turned on on purpose. `R merge` applies this rule across sources.
- **Every open or blocked case says who it waits on:** `waiting_on` and `next` (**The storage contract**). Pick the one that unblocks it soonest: a case blocked on a sign-in the operator does waits on `access`, with `next` naming the sign-in; one that only needs the agent's next tier waits on `agent`. `R tally` groups by them, and lists any open case that doesn't say under `unknown`: fix those.
- **Never overwrite a status in `operator_set`.** Merge your note under it, and if your evidence disagrees, say so in chat.
- **Re-check every FAIL before recording it** (a screenshot, a raw fetch, one rerun).

## Phase 6: Clean up

Clean up only after the result is written down.

- Every script that creates something writes its id to `D/state/` first, deletes in a `finally`, then lists again and prints what is left (`TEST … left: []`).
- Put changed real objects back, and check that they're back (an allow-list you narrowed, a feature you enabled, anything you PATCHed).
- Objects that can't be deleted get archived or disabled, and listed in the report.
- **Members first, then roles.** A member moved onto a `TEST` role goes back to the role saved in `D/state/` before that role is archived, because an archive is refused while anyone holds it. The profile's helper does both in its cleanup; check the member's role and the archived role in the re-list.
- After every subagent and the Chrome Manager, list the profile's object kinds yourself.
- **Delete the saved sign-ins** once the last signed-in case is recorded: `R sign-out --dir D` removes `D/state/auth/` and prints which identities it held (`removed`). The report says so. The server-side sessions stay valid until they expire; the operator can sign them out from the product's session list if the profile names one.

## Phase 7: Findings

Keep `D/findings.md` from the **first** finding: an API quirk, a UI bug, a docs gap, a mistake in a case's text.

**Before you record one, check the previous release's rulings.** Read the previous pass's `findings.md` if its run folder exists, and its findings epic (`gh issue list -R {owner/repo} --state all --search "{prev tag} test pass findings in:title"`, then the epic and its sub-tickets). If the item was already ruled "by design" or "already tracked" there, link that ruling in the case's note instead of raising it again. In v0.5.26 a finding the v0.5.25 epic had already ruled by design was raised again. Check `known_open` in `D/regressions.json` too: a finding still open from any earlier pass is linked (`still open: {ref}`), not raised again. A `fix:` case that fails is a new finding that links the old one, because its fix didn't hold.

Number each finding and record:

- the case id;
- the evidence: request, status, timing, what the screen showed (secrets redacted);
- the suspected code path, checked at the tag (`file:line`);
- `held` or `filed #N`.

Add the operator's own reports verbatim. Case-text mistakes go in their own section, and get fixed in `cases/*.json` (then rebuild and republish).

## Phase 8: Survey the operator for the rest

When the automatable tiers are done, ask with AskUserQuestion: at most 4 questions per call, `questions` as a real array, each option saying what you'll do next, with a "(Recommended)" option first. Mix three kinds:

- confirmations ("Did both test emails arrive with attachments?");
- decisions (pass or fail on a judgment call; "file now or wait");
- permissions that `D/approvals.md` doesn't already cover (append each answer to it).

For "what do you need from me?" (or "what's open?"), answer from `R tally`'s `waiting` groups, never from memory: the `operator` group first, quickest first (5-minute tasks, one-word OKs), then `access` (someone else's sign-in or key), then `time` (things that just need waiting), then what the `agent` still has to do, each case with its `next`. Give each task as numbered steps with exact UI paths, and put each link on its own line. Record every answer as an `{Operator} (date): …` note.

## Phase 9: File the findings (only on the operator's go)

1. Fetch the ticket standard:

   ```bash
   gh api repos/corveil/crow/contents/docs/ticket-standard.md -H "Accept: application/vnd.github.raw" > D/file/ticket-standard.md
   ```

2. Group the findings into tickets, one PR's worth each. Leave out case-text fixes, by-design behaviour, and items still pending a check. Split the groups by area across 3–5 background agents with `S/ticket-brief.md`. They draft read-only, cite `origin/main`, search open and closed issues for duplicates, and flag anything already fixed.
3. Review the drafts, then show the operator the list (titles, labels, duplicates, already fixed) and wait for their go, unless the filing line of `D/approvals.md` already says to file without asking again. With approvals on the card on, the go is the card's (**Approvals on the release's card**, step 7).
4. File the epic first: title `{tag} test pass findings`, a task list `- [ ] T1 — #N title`, labels `epic` and `triaged`. Then each sub-ticket with `#EPIC` replaced:
   - `gh issue create -R {owner/repo} --title … --body-file … --label …` (needs `dangerouslyDisableSandbox: true`);
   - end each body with `[🐦‍⬛ Created with Crow via Claude Code](https://github.com/corveil/crow)`;
   - **never `crow:auto`**;
   - assign the epic and every sub-ticket to the operator: `gh issue edit {url} --add-assignee @me` (or the login of someone they named);
   - edit the epic's task list with the real numbers.
5. Mark each finding `filed #N` in `findings.md`, add the epic link to the relevant cases' notes, link the epic to the session (`crow add-link --session "$CROW_SESSION_ID" --secondary --label "{tag} findings" --url {epic url}`), and report the URLs.

## Ops re-checks

`/crow-release-test {slug} ops` is what the daily job runs, in a fresh Manager. It does only this, then stops:

1. Read `D/release.json` and `D/approvals.md`, and dump `results` (`ArtifactData list`, `out_dir` = `D/dbdump`). Write nothing outside what the ops line and the earlier approvals cover.
2. `R ops-run --dir D` (sandbox off). If it prints `access`, the cloud sign-in has expired: the cases are already recorded as waiting on `access`, so wait for it (**Standing rules**) with the step "run `R ops-run` again", and carry on. For anything but AWS, tell the operator the `next` step.
3. **Other due checks.** `due_other` lists checks whose `when` has come that aren't ops queries (a weekly page read over the API, say), until a source dated on or after that day covers them: each runs once. Run those within their tier's approvals (`public`, `api` and `cli` reads with no new OK), and write them to `D/auto/timed-{date}.json` with the prefix `Runs ({date}, timed):`. One that needs a person or a browser stays open with `waiting_on` set to `operator` or `agent` and its `next`.
4. `R merge --dir D`, write the batches, dump again, `R tally --dir D`, then the mirror (`R mirror` and the profile's update recipe).
5. Link anything new, such as a page made for a new fail, to this Manager and to the lead's session (`release.json` `ops.job.lead_session`): `crow add-link --session {id} --secondary --label … --url …`. A new fail also goes into `D/findings.md` as a held finding.
6. `R ops-finish --dir D` (sandbox off). Once no `when` is left to come and every due ops check has run, it deletes the job (`crow job delete`) and records `ops.job.deleted_at`; until then it prints what is left and `next_at`.
7. Report: the tally line and waiting line, each ops check run today with both counts, any fail, the `access` step if any, and whether the job is gone.

The lead's resume (`/crow-release-test {slug}`) reads the same files: a pass whose job is still registered says so in its report, with `next_at`.

## Resuming

`/crow-release-test {slug}` (or "pick the release tests back up"): read `D/release.json` and `D/findings.md`, dump `results`, run `R tally --dir D`, and pick up from the first unfinished phase. Report the tally and what's next before doing anything that writes. A carry-over run resumes the same way; its `release.json` says `mode: gaps`. If `D/local/stack.json` exists, run the profile's local stack `status` before using it. Saved sign-ins may have expired since: the first `newCtx({identity})` of tier 6 says so, and the operator runs `R sign-in` again. If `chrome_session` is in `release.json`, check it is still in `crow list-sessions` before waiting on it.

## Carry-over passes

`/crow-release-test {prev slug} gaps` re-runs what an earlier pass left open, blocked or failed, on the release now in production. The v0.5.25 gaps were run that way on v0.5.26, by hand: 30 cases, a local build for the test-org ones, and each old fail checked again.

1. `P` is the earlier run folder (`{devRoot}/.claude/release-test/{prev slug}`), and `D` is `{devRoot}/.claude/release-test/{prev slug}-gaps-{tag}`, with `{tag}` the newest release. Dump `P`'s results first: `ArtifactData` `list` on `results` with `P`'s `plan_url` and `out_dir` = `P/dbdump`.
2. Phase 0 steps 3–5 for the new tag: prod runs it, the tools (the local stack's included), the identities.
3. Carry the cases over, naming what you have now (`local` when the profile has a local stack and its prerequisites passed, `ops` when the ops probe passed, `member` when the standing test member is mapped):

   ```bash
   R gaps --dir D --from P --tag {tag} --have local,ops,member
   ```

   It writes `D/cases/carry-over.json`: every open, blocked and failed case of `P`, with ids `{prev tag}:{id}`, `test-org` and `staging` checks rerouted to `local`, a failed case retitled `Re-check {prev tag} fail: …`, and `P`'s last note in `notes`. It writes `D/release.json` in gaps mode (no PR list, no coverage check), and prints `still_blocked` (cases whose checks need something you don't have) and `fails`. Passed, skipped and superseded cases stay behind.
4. Then as usual: `R check-cases`, the one approval list (Phase 0 step 7), `R build`, publish a **new** page, and Phases 4–9.
5. **Each old fail is checked against the new release.** Record it `pass` when it is fixed and verified, `fail` when it is still open (link the old finding), and `superseded` when a later decision made it moot. After dumping `D`'s results, `R gaps --dir D --from P --tag {tag} --report` prints each fail as `fixed and verified`, `still open`, `superseded` or `not checked` without rewriting anything. Don't run `gaps` again without `--report` once you've edited `carry-over.json`: it writes the file again from `P`.

## Reporting

- After each tier: the tally line and the waiting line, the cases waiting on the operator with their `next`, any source `R merge` counted 0 for, and anything that changed state in prod.
- **Every tally line given to the operator says who each open item waits on.** Never "8 open" alone: "8 open: 3 waiting on you, 2 on access, 2 on the agent, 1 on time".
- At the end:
  - the plan URL and the mirror URL, each on its own line, and that both are in the session's links;
  - the final tally (pass, fail, blocked, skip, open);
  - the fails, one line each (in a carry-over pass, each old fail with its `--report` result);
  - each `fix:` case: fixed and verified, still broken (its new finding), or not checked;
  - which results came from the local stack (not prod);
  - the ops re-check job, if one is registered: its name, the dates left, and that it deletes itself after the last;
  - what's still open or blocked, grouped by `waiting_on`, each with its `next`;
  - the findings count, and the epic if filed;
  - the cleanup proof ("TEST objects left: none"), and that the saved sign-ins were deleted (`R sign-out`'s `removed`);
  - which cases the Chrome Manager ran, and why (`needs: chrome`, or Playwright failed twice);
  - what you need from the operator, quickest first.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `scope` → `cannot tell the release before` | Pass `--prev`. |
| `scope` warns the notes and the log disagree | Read `in_log_not_notes` and `log_without_pr`; ask the operator whether those ship in this release. |
| `build` → `missing` | Give each PR a case, then build again. A `fix:` case never covers a release PR. |
| `scope` → `has no Verify after release list` | Write that `fix:` case's checks from the issue's Observation before Phase 4. |
| `fixes` → `cases/fixes.json exists` | It may hold your edits. Pass `--refresh` only to start again from `regressions.json`; with no regressions it removes `fixes.json`. |
| `scope` → `could not list the sub-issues of …` | Only that epic's task list was read. Rerun `scope`, or check the epic's findings by hand before trusting `regressions`. |
| `check-cases` → duplicate id | Rename one before the first publish; after it, ids are db keys and must not change. |
| `tally` → `unknown_docs` | A case id changed or was dropped after results were saved. Restore it, or move the note by hand. |
| `tally` → `bad` | A viewer wrote a status (or a `waiting_on`) outside the vocabulary. Ask what they meant; don't fix it silently. |
| `merge` → `errors` | Nothing was written. Fix the named source file (its shape, the case id, `waiting_on` on an open case) and merge again; never move a source out of `D/auto/` to get past it. |
| `merge` → a source `merged: 0` | The file is there but contributed nothing: an empty `results`, or the run that should fill it never finished. Find out which before the next tier. |
| `merge` → `disagree` | Your evidence disagrees with a status the operator set. It stays as they set it; tell them in chat. |
| `tally` → `waiting.unknown` | Open cases whose doc doesn't say who they wait on. Add `waiting_on` and `next` in their source and merge again. |
| `ArtifactData` write → version conflict | Dump again, merge, write with the new version. Never drop `if_version`. |
| The Chrome Manager has no Chrome tools | Its workspace has a gateway. Start it in one without (`crow gateway get`). |
| `sign-in` → `signed in as …, not …` | The operator signed in with another account; the file was deleted. Say which account, and run `R sign-in` again. |
| `sign-in` → `nobody signed in within …` | The window waited `--wait` seconds (default 600). Run it again when the operator is ready, or with a longer `--wait`. |
| `newCtx({identity})` → `ok: false` | The saved sign-in expired or is missing. Record its cases `waiting_on: operator` with `s.waiting.next`; it is not a fail. |
| `newCtx` → `allowWrites: … no approved prod-write line` | The case has no `prod-write` check, or `D/approvals.md` doesn't approve prod writes. Ask before sending any write. |
| `loopback-probe` → `cannot listen` | The sandbox: run it with `dangerouslyDisableSandbox: true`. |
| `loopback-probe` → `reached: false` | `windows` names the windows that never opened their URL: they are not on this machine (or never tried). Approve loopback sign-ins in a window that reached it, in headed Playwright, or in the operator's browser here. |
| The Chrome Manager went quiet or vanished | Don't wait on `SendMessage`: read `D/auto/chrome.json`, check `crow list-sessions`, and start a new one with the cases not in the file (**Tier 6**, step 6). |
| A write was denied by the permission classifier | If `D/approvals.md` covers it, retry once with that line quoted in your message. If not, ask the operator for an explicit OK that names the action and the cleanup, append it to `D/approvals.md`, then retry once. |
| `gaps` → `no db dump` | Dump the earlier page's results to `P/dbdump` first (Carry-over passes, step 1). |
| `ops-baseline` → `zero_drops` | The query matched nothing before the deploy: check its text and log groups against the tag, fix the case, and run `ops-baseline` again. |
| `ops-baseline` or `ops-run` → `access` | The cloud sign-in expired. Wait for an AWS one through Crow (**Standing rules**); for another, give the operator the `next` step. Then run it again. The cases wait on `access` meanwhile. |
| `ops-run` → `needs_baseline` | No baseline for that query (new, or changed since): `R ops-baseline --dir D`, then `ops-run` again. |
| `ops-baseline` / `due` → `needs deploy_at` | Record when prod started serving the tag in `release.json` (Phase 0 step 3). |
| The re-check job never fired, or fired once and stopped | `crow job list`: its `runs` say why (a busy Manager, a failed launch). `ops-job` again re-registers a deleted job; `R due --dir D` says what is still to run. |
| `gaps` → `still_blocked` | Those cases need something `--have` didn't name. Get it (the local stack, ops, the member window) and run `gaps` again, or mark them `blocked` with the reason. |
| The local stack's build finishes with no UI output | The sandbox: a front-end build can exit 0 and write nothing inside it. Run `up` with `dangerouslyDisableSandbox: true`. |
| The local stack refuses to start (remote Docker, a live provider key, a port in use) | It runs only on local resources. Fix what it names; never point it anywhere else. |
| A local identity landed with the wrong role or org | Run the profile's local stack `down` (the database and its sessions go with it), then `up` and make the identities again, in order. |
| The Chrome Manager is in the wrong window or role | Compare `/auth/me` with `identities` in `release.json`. Re-run Phase 0 step 5 for that window instead of asking the operator which window to use. |
