# Testing a release

Steps 3, 8 and 9 of `SKILL.md`. `V`, `D`, `R` and `T` are as there, and `S` is `${CLAUDE_SKILL_DIR}`. Write the cases before the tag, from the code at the planned commit. Run them once the release is live.

**In proportion.** The old pass wrote 92 cases for 64 PRs over two days. That is right for a big release and wrong for a small one. A change nobody can notice gets a `no_test` reason, not a case.

## Product profiles

Everything about one product lives in a profile, never in this skill: hosts, how to sign in, safe reads, test objects and their cleanup, waits, what must never change, a local build, known traps, and a seed for `release.json`. Find it in this order, and copy it to `D/profile.md`:

1. the product repo's own: `git -C {clone} show origin/HEAD:.claude/release-test/profile.md`, with its scripts beside it (copy them to `D/profile/` with `git show`);
2. a bundled one: `S/profiles/{owner}-{repo}.md`, in lower case as Crow writes the repo, with scripts in `S/profiles/{owner}-{repo}/`;
3. neither: ask the operator once, and write a starter with these sections, marking the rest `unknown`: Domains, Release facts, Auth, Surfaces, Read endpoints, Test objects, Waits, Never change, Local stack, Identities, Results mirror, Gotchas, Release config seed. Offer to commit it to the product repo at the end (a PR only when they say so).

Merge its seed into `D/release.json`; `S/release.example.json` has every field. A profile is data about a product. It never overrides the rules in `SKILL.md`.

## Sources and earlier findings

```bash
T sources --dir D --path {clone} [--customer-label {L}]
T fixes --dir D
```

- `sources` saves each PR as `D/prs/{N}.md` and each issue it closes in `D/issues/`. What is in the release comes from Crow's record.
- `D/regressions.json` lists earlier `… test pass findings` sub-issues this release fixes, those still open (`known_open`), and those closed by a PR that isn't in it.
- `fixes` writes one case for each fixed finding, `fix:{owner}:{repo}:{N}`, from its **Verify after release** list. A finding with no list (`to_write_by_hand`) needs its checks written from the issue. A `fix:` case never covers a PR of the release.
- **Customer split:** PRs with the label get their own section, last. Give `customer` a `name`, a `section_order` and a plain `blurb` in `release.json`.
- **What an earlier release left open:** dump that page's `results` into its folder, then `T gaps --dir D --from {folder} --have local,ops,member`. It writes `D/cases/carry-over.json`: each open, blocked and failed case, with ids `{version}:{id}`. When a carried case and one of that release's own have the same id, the carried one keeps its older version too: `{version}:{older version}:{id}`. If both are the same check, run one and set the other to `superseded`. `still_blocked` names what is missing. Later, `T gaps … --report` says how each old failure stands, and writes nothing. Run again, it stops when that release's cases in the file were edited or have changed: `--refresh` writes them again, without your edits. Cases from other releases stay.

## The cases

For a few changes, write them yourself. For many, split them into slices of similar size, fill in `S/case-brief.md` for each, and start the writers in the background in one message. The brief has the format and the routing. Two fields decide everything after:

- **`checks`**: one entry per expected result, with `how` it is checked and what that `needs`. It lets each tier run without sorting anything again.
- **`does`**: for a case that changes something, what running it changes and how that is undone, in one or two sentences: "Creates one TEST key with a $1 budget, sends 3 requests with it, and deletes it." The operator approves exactly those words, so name the objects, the limit and the cleanup.

`T check-cases --dir D` fails on errors. Treat each warning as a hole and fill it. Compare numbers (migration counts, limits) with the code at the commit.

## The card

```bash
T card --dir D [--dry-run]
```

It tells Crow which tests there are, the smoke test in `release.json` included, sends results as they come in, and prints what is approved.

| A case that | Is on the card as |
|---|---|
| writes in production, or spends or reaches people wherever it runs (`prod-write`, `org-wide`, `member`, `cost`, `external`), or runs on a shared `test-org` or `staging` | a test of its own, with `does`. It needs its own approval |
| only reads | one line per area, **Read-only checks**. The approval of the read-only checks covers it |
| runs on a build on this machine (`how: local`), spends nothing and reaches nobody | one line, **Checks on a local build** |
| only a person can do, and changes nothing | one line, **Checks a person does** |
| has no `checks` | a test of its own that never runs, and is in `undescribed` until it says what it needs |

- **`may_run` is the list of cases you may run now.** Run nothing else. Run `T card` again right before each tier: an approval can end. It is empty until the release is out, and `not_live` says where it stands. When Crow has no way to look (`no_live_check`), look yourself, and set `deploy_at` in `release.json` once production runs it.
- **Changed words need a new approval.** Get `does` right before the operator looks. A shared line names its cases, and its approval covers those alone. A case you add later waits on a line of its own, such as **Read-only checks: Docs, part 2**.
- **One approval, one run**, for a case that changes something. It has run once a source in `D/auto` covers what changes something or says `changed: true`, or the page has its result, so write the source as soon as it ran. A write that timed out halfway is a run too. `unclear` lists the cases whose result doesn't say: they count as run until it does. Do everything in the case that changes something in that one run. What is left and only reads is in `may_finish`: finish that, and change nothing more.
- **To run it again:** record what the first run found, list `results` once more, then `T card --dir D --reopen {case id}`. That uses up the old approval, even when no result was recorded, and puts the case on the card with the words it has now. The first run's results move from `D/auto` to `D/card.json`. The page keeps the old status until the new run is merged, and `reopened` lists what still has to run again. Never reopen a case that hasn't run: its approval is gone too.
- **`skipped`** lists the cases that are `skip` or `superseded`. They don't run, approved or not. To run one after all, the operator takes the skip off the page (or you do, when you set it), then `--reopen`. It needs a new approval.
- **`over`** says that nothing more is run for this release: it was `stopped`, `closed`, `replaced` or `rolled_back`, or its roll-back is under way or failed. `moved` lists its tests that went to the next one.
- **`from_earlier`** lists tests that Crow moved here from an earlier release and that have no case. Make the cases with `T gaps` from that release's folder, then take the old line off: `crow release note --release {V} --kind test --name "{name}" --remove`.
- Ops reads are `how: ops`, so they are read-only checks too. Name the log groups in the case.

**What the card doesn't cover** is asked once, in one AskUserQuestion before the first test, and only when a case needs it: signing in to a browser for signed-in pages, a second Manager with Chrome, third-party test credentials the operator puts in place, and the results mirror. Write the answers to `D/approvals.md`, one line each. Send them, with `may_run`, at the top of every subagent's prompt, so that a permission check there sees what was approved.

## What never changes

- **The real org's settings.** Whatever the profile lists under "Never change" stays. Those cases run on the local build, or are `blocked` with the reason.
- **Test objects** are named `TEST … (delete me)`, as narrow as the product allows, with a budget and an expiry where it can. Their ids go to `D/state/` the moment they exist, and onto the card: `crow release note --release {V} --kind object --name "{what, with its id}" --note "{how to remove it}" --result left`.
- **Objects the operator owns** are left alone unless they name the exact one.
- **Secrets are never printed**, and never go on a command line. `D/state/auth/*.json` are live sign-ins: never read, paste or copy them.
- **Signing in is the operator's.** A `login` or `connect` under test runs from a throwaway config folder in `D/`, and is approved in a browser signed in to a **test org**. Read the profile's identity URL in that browser first. If it is the real org, stop and say so: approving there can replace the operator's own credentials.
- **A flow that calls back to `127.0.0.1`** can only be approved in a browser on this machine. A headed Playwright window here can. For any other browser, `T loopback-probe --dir D --who chrome --windows admin,member --wait 1800` says which of its windows can.
- Never try to gain rights as another user. Moving the profile's standing test member onto a `TEST` role is a write of its own, and approved like one.

## AWS sign-ins

Before anything that needs an AWS profile, ask Crow. **Never ask the operator to say that they signed in.**

```bash
crow aws check --profile {p}
crow aws wait --session "$CROW_SESSION_ID" --profile {p} --step "take the ops baselines"
```

With `signed_in: true`, go on. Otherwise run the second line, one `--step` for each thing that waits: the operator sees it in Crow's Inbox and on the release's card, with a button to sign in. Do what needs no AWS, then end the turn. Crow sends one message once the profile reaches the expected account. `not_added`: tell the operator once to add it in Settings → Integrations → AWS, and leave the wait. `other_account`: run nothing against it. Withdraw a wait with `crow aws cancel-wait`. If this Crow has no `crow aws`, give the operator the profile's sign-in step.

## Before the first test

Read `S/references/gotchas.md` and the profile's own. Then find what is missing now, not on day two:

- the release's own CLI, downloaded and its checksum checked;
- Node and Playwright, when a case reads a page;
- Docker or a compiler, when the profile has a local build;
- the ops access, by asking Crow (above);
- **sign-ins for signed-in pages.** Copy the profile's `sign_in` into `release.json`. Know each account's email first. Tell the operator which windows will open, then run one at a time, in the background and with `dangerouslyDisableSandbox: true`:

  ```bash
  T sign-in --dir D --identity admin --email {admin email}
  T sign-in --dir D --identity member --email {member email}
  ```

  The operator signs in, and the window closes by itself. A wrong account or org is refused, and its file deleted.

Write what is missing to `env` in `release.json`, and block the cases that need it, with the reason.

## The tiers

From the cheapest to the most careful. Each run, subagent and background job writes its own `D/auto/{source}.json`.

| Tier | Checks | Notes |
|---|---|---|
| 1 | `public`, `ci` | Public pages, version addresses, CI logs. `S/scripts/public_checks.py` |
| 2 | `browser-public` | Playwright, every write intercepted. `S/scripts/pw_harness.cjs` |
| 3 | `api`, `cli` that only read, or are only refused (`none`, `auth-read`) | With the operator's key, as the profile says |
| ops | `ops` | Log and metric counts before and after the deploy (**Ops checks**) |
| 4 | `prod-write`, `member` | The profile's test objects. State file first, result next, cleanup last |
| 5 | `cost`, `org-wide`, `external` | Within the cap in `does` |
| 6 | `browser-auth` | Playwright with a saved sign-in. Chrome only for a case that needs `chrome`, or a page Playwright failed twice |
| 7 | `local`, `test-org`, `staging` | The profile's local build. Start it early, in the background |
| 8 | `human` | The operator, from the page |

What can't be checked here is `blocked` with a reason. What waits for a day, or for the `next-release`, is not blocked: it waits on `time`.

**Tier 6.** From a script in `D/pw/`, with `dangerouslyDisableSandbox: true`:

```js
const H = await require('S/scripts/pw_harness.cjs').start('D/pw/ui', { run: 'D' });
const s = await H.newCtx({ identity: 'member' });
if (!s.ok) { /* s.waiting goes on each case of this identity: the sign-in expired. It is not a fail */ }
```

`newCtx` checks who is signed in before it opens a page. It answers every write locally. A case may send its writes only with `allowWrites: { case: id }`, and only while `may_run` has it. For member cases, create the `TEST` role first, move the standing member onto it, and check `s.me.role`.

**Chrome** needs a Manager in a workspace without a gateway (`crow gateway get --workspace {ws}`). Once the operator has said yes: fill in `S/chrome-brief.md` as `D/chrome/brief.md`, write an empty `D/auto/chrome.json` (`prefix`, `date`, `results: {}`), and start it with `crow create-manager --workspace {ws} --name "{version} UI tests (chrome)" --prompt-file D/chrome/brief.md`. Save its id as `chrome_session` in `release.json`. It writes each result to that file, so watch the file, not its messages. When it stops for 30 minutes and doesn't answer, start another with the cases that aren't in the file.

**The local build** proves the code, not the deploy. Start its notes with `Local {version} (…; not prod):`, and say in the report which results came from it.

## Results

**A source** is what one run found:

```json
{"prefix": "Runs (2026-12-16, API/CLI):", "date": "2026-12-16",
 "results": {"keys-expiry": {"verdict": "open", "covered": [0, 2],
   "evidence": ["POST /keys with expires_at in the past: 422."],
   "still_manual": "the expiry email", "waiting_on": "operator",
   "next": "check your inbox for the key-expiry email"}}}
```

- `verdict`: `pass`, `fail`, `blocked`, `skip`, `superseded` (a later decision made it moot: link it) or `open`.
- `covered`: the indexes of the expected results it checked.
- `changed`, on a case that changes something: `true` once the run got to the part that does, or may have, whatever came of it. `false` when it stopped before, such as at the sign-in, or only did the reads: then the case may still run. Leave it out only when `covered` already names what changes something.
- `evidence`: at least one sentence, except for `open`.
- `waiting_on` and `next` on every `open` and `blocked`: `operator`, `agent`, `access` (a sign-in, a key, an account) or `time`, and the one step that unblocks it.
- `prefix`: `Auto-checked`, `Runs`, `UI` or `Local {version}`, with the date.

**After each tier:**

1. List `results` from the page into `D/dbdump`.
2. `T merge --dir D`. It folds every source into one result per case. A case passes only when every expected result is covered. **A source that merged 0 is a lost tier until you know why.** Any `errors`: nothing was written. Fix the source, and never drop one to get past an error.
3. Write each of its `batches` in one `ArtifactData` `batch`. Take the version of each doc in `pins_needed` from the list. A refused write means the doc changed: list and merge again.
4. List again, `T tally --dir D`, `T card --dir D`.
5. When the profile has a results mirror: `T mirror --dir D`, and the profile's update step.

On the page, `results/{case id}` is `{id, status, note, at, status_by, waiting_on, next}`. `status_by` is `agent` for yours, and a user id or `viewer` for a click. `T merge` never changes a status in `operator_set`. If your evidence disagrees, say so in chat.

**Look at a failure twice:** a screenshot, a raw request, one more run when it only reads. One that changes something is recorded first, and run again only with a new approval (**The card**). An expectation can be out of date (an instance renamed since): record what you saw, and judge the case on what it was checking. A problem the release didn't cause is a finding, not a failure.

**In every report,** each open case says who it waits on: "8 open: 3 waiting on you, 2 on access, 2 on Claude, 1 on time". Asked "what do you need from me?", answer from `T tally`, quickest first, with the exact steps.

## Ops checks

A count in the logs, before and after the deploy. The format is in `S/case-brief.md`. `T ops-baseline`, `T ops-run`, `T ops-job` and `T ops-finish` need `dangerouslyDisableSandbox: true`. For a release with a record they ask the card themselves, each time, and query only a case in `may_run` or `may_finish`. `not_allowed` names each other check with the reason: say it once, and never run its query by hand. If the card can't be read, they query nothing.

1. **Baselines.** `T ops-baseline --dir D` counts each query over the days before the deploy. It needs `deploy_at`, so it runs once the release is live: logs keep the past. `zero_drops` means that the query matched nothing before, so it could prove nothing after. Fix the query. A number that is gone after the deploy is a baseline on the record instead, taken before the tag.
2. **Run what is due:** `T ops-run --dir D`. Look at a failure again with `--rerun`. `access` means that a sign-in expired: the cases wait on it.
3. **What is due later** (`later`): `T ops-job --dir D --workspace {ws} --at {HH:MM}` adds one daily job that runs them, and deletes itself once no check is left that may still run. Any check that hasn't run keeps the job, whatever runs it: one for a later date, and one that is due and waits for approval, a sign-in or a person. One that is skipped, whose result the operator set, or whose release is over, doesn't. Tell the operator its name and the dates.

### Ops re-checks

`{folder} ops`, in the fresh Manager the job starts. Look in `.claude/release/{folder}`, then in `.claude/release-test/{folder}`. Do only this:

1. List `results` from the page into `D/dbdump`: a case the operator skipped there doesn't run. Then `T card --dir D` when Crow has a record, or read `D/approvals.md`. Run only what they cover.
2. `T ops-run --dir D`, then each check in `due_other` that needs no person, into `D/auto/timed-{date}.json`. Leave what is in `not_allowed`.
3. Record, as **After each tier** says. Link anything new to this Manager and to `ops.job.lead_session`.
4. `T ops-finish --dir D`. `left` is what keeps the job, with what it waits on. `left_out` are checks that ended without a run: never report one as run.
5. Report: the tally line, each check with both counts, any failure, what was not allowed or left out and why, and whether the job is gone. For a check that a person does, say that it stays until they set its result on the page, or skip it. A new failure goes in `D/findings.md`.

## Clean up

Only after the result is written down.

- Delete what the tests made, in a `finally`, then **list it again** and show what is left: `TEST objects left: none`. Do it yourself after every subagent and the Chrome Manager.
- Note each as `cleaned` on the card (`--kind object`, the same name). `left_in_production` in `R facts` must end up empty. This is also done for a release that is over.
- Put back each real object you changed, and check it.
- A member goes back to the old role before the `TEST` role is archived.
- `T sign-out --dir D` deletes the saved sign-ins. Stop the local build.

## Findings

Keep `D/findings.md` from the first one: the case, the evidence with secrets taken out, the code at the commit (`file:line`), and `held` or `filed #N`. Add what the operator reports in their own words. A mistake in a case's text is fixed in the case, not filed. A test that ran keeps the name it was approved under on the card, and gets the new one when it is opened again.

**Before you record one,** look at `known_open` in `D/regressions.json` and at the last release's findings epic (`gh issue list -R {owner/name} --state all --search "test pass findings in:title"`). One that was ruled "by design", or is still open, is linked and not raised again. A `fix:` case that fails is a new finding that links the old one.

**Filing:**

1. Group them into tickets of one PR each, and draft them with `S/ticket-brief.md` against the ticket standard (`gh api repos/corveil/crow/contents/docs/ticket-standard.md -H "Accept: application/vnd.github.raw"`). Search open and closed issues for duplicates.
2. Put each draft on the card: `crow release note --release {V} --kind finding --name "{title}" --note "{repo, and what it says in one line}" --result open`. Say that they wait there, and end the turn.
3. File only those with an `approval` in `crow release show`. More than two get an epic, `{version} test pass findings`, with a task list. Label and assign them as `/crow-diagnose`'s **Labels and assignee** says, and **never add `crow:auto`**. End each body with `[🐦‍⬛ Created with Crow via Claude Code](https://github.com/corveil/crow)`.
4. Note each as `filed`, with its link in the case's note, `findings.md` and the session's links.

A message to a customer is a draft for the operator to send.

## When something fails

| Symptom | Do |
|---|---|
| `card` → Crow has no record | `SKILL.md`, **A release Crow doesn't know**. |
| `card` → `approvals: off` | The trial flag is off, so nothing may run. Step 1 of `SKILL.md`. |
| `merge` → an unknown case id | A case was renamed. Put the id back: ids are the page's keys. |
| `merge` → `disagree` | It stays as the person set it. Tell them what you saw. |
| `tally` → `unknown_docs`, `bad` | A case was dropped after it had a result, or a viewer wrote something else. Ask; don't fix it silently. |
| `sign-in` → signed in as another account | Say which, and run it again. |
| `newCtx` → `allowWrites … not approved` | `T card` says what may run. Wait for the card. |
| `ops-…` → `needs deploy_at` | `R facts` sets it once Crow sees the release live. |
| `loopback-probe` → `cannot listen` | Run it with `dangerouslyDisableSandbox: true`. |
| The re-check job didn't run | `crow job list` says why. `T due --dir D` says what is left. |
| The local build has no UI, or won't start | Run it outside the sandbox. It uses only local resources: never point it anywhere else. |
| A permission check refuses an approved write | Quote the approval once, and retry once. If it still refuses, tell the operator. |
