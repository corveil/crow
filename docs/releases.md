# Releases

Crow keeps one **record** per release and one **recipe** per repo ([ADR 0046](adr/0046-one-record-per-release-and-a-recipe-per-repo.md), part of [#2013](https://github.com/corveil/crow/issues/2013)). Crow follows a planned release once it is tagged, and shows it as [one card](#the-release-card) in its session. It never deploys, and it tags only what you approve on that card, while the trial `release.approvals` is on ([Approving on the card](#approving-on-the-card)). With the trial off, which is the default, you tag by hand. The verbs are in the [CLI guide](cli-reference.md#release-commands).

## The record

A record is one repo, one version, one commit, named `owner/name@version`. The version is the tag as it will be pushed.

```bash
crow release plan --release acme/api@v0.6.0
```

`plan` fetches `origin` in your local clone, pins the tip of the default branch (or `--commit`), finds the last tag, and lists every pull request and direct commit since. The last tag is the nearest one `origin` has that is named the same way: `v0.6.0` looks for `v` and a digit, `web-v1.0` for `web-v` and a digit. With no such tag, pass `--since`. A tag on the commit itself counts, so `v0.6.0` on the commit of `v0.6.0-rc.1` lists nothing and says so: pass `--since` with the last final release to see everything in it.

Run it again to list the changes again. The commit stays pinned unless you pass another `--commit` with `--move`. A start you chose with `--since` stays too, until you pass another one. A start Crow found is looked up again, and a warning says when it moved, as it does once a release candidate is tagged.

`origin`'s branches and tags decide, as they are now. A branch deleted there is gone, although your clone may still have its ref.

A release is **blocked** while `blockers` isn't empty:

| `kind` | Set by | Ends when |
|---|---|---|
| `hold` | `crow release hold` | `crow release clear --id h1` |
| `question` | `crow release ask` | `crow release clear --id q1 --note "<answer>"` |
| `after` | `crow release order --after <release>` | that release is live |

A hold blocks the whole release, also when it names one change: a pinned commit can't leave a change out.

## Following a release

From the plan on, Crow looks for the tag on GitHub, whoever pushes it, then follows what it starts. Nothing has to be running but `crowd`, and a restart picks up where it was.

```bash
crow release show --release acme/api@v0.6.0 | jq .release.watch
crow release watch --release acme/api@v0.6.0     # look right now
```

`watch.state` says where the release is, and `watch.detail` says it in words:

| `state` | What it means |
|---|---|
| `planned` | The tag isn't on GitHub yet |
| `tagged_elsewhere` | The tag is at another commit than the planned one. It isn't this release, and Crow doesn't follow it |
| `tagged` | Tagged as planned. The run hasn't started |
| `running` | The run is under way, and the deploy job isn't done |
| `failed_before_deploy` | Something failed and the deploy job never ran: production is unchanged |
| `deploy_failed` | The deploy job failed |
| `live` | The deploy job passed, and the recipe's checks show this version. When the tag starts nothing on GitHub, the checks alone decide |
| `live_with_failed_check` | The same, and a job the recipe doesn't expect to be red failed |
| `published`, `published_with_failed_check`, `publish_failed` | The same for a repo with no deploy: the GitHub release exists and has its files, or the run failed without them |
| `nothing_to_deploy` | The tag starts nothing, and the recipe has no `live` check |
| `cant_tell` | Crow can't tell yet, and `watch.reason` says why |

**The deploy job decides, not the color of the run.** `watch.red_jobs` lists the other jobs that ended red. One in the recipe's `known_red` has its reason in `known`, and changes nothing.

**`cant_tell` never turns into a failure by itself.** The reasons:

| `reason` | |
|---|---|
| `github_unreachable` | Three looks in a row failed. `watch.problem` has the error |
| `run_not_started` | No run 10 minutes after the tag |
| `run_overdue` | The run takes over twice as long as the longest of its workflow's last five, and over half an hour (3 hours with no earlier run) |
| `no_recipe`, `no_live_check` | The repo has no recipe, or one that can't say what is live. The session's agent looks |
| `no_deploy_job`, `deploy_skipped` | The run has no job by the recipe's name, or skipped it with nothing red |
| `url_not_allowed` | You haven't allowed the version URL yet |
| `not_seen_live` | The deploy passed or the tag starts none, and the check doesn't show this version, or couldn't be read |
| `not_published` | The run passed, and the GitHub release is missing, a draft, or lacks a file |

`watch.history` has each change with its time. `run` is the run as last seen. `live` is set when this version was first seen live or published, and stays: the next release changes what the address answers, not that this one was live. It counts only while the recipe tells what is live in the same way. If you correct that part, Crow checks again, by itself within a day and after that with `crow release watch`. A release that a later one has replaced keeps its `live`, because an address only answers for what runs now. A release that waits for it (`crow release order`) is then free.

Crow judges by the repo's **newest** recipe, draft or not, so a wrong name in it can be fixed while a release is under way. `watch.recipe_version` says which one it used.

**How often it looks:** every 30 seconds while tagged or running, every minute for a new plan. After that it slows down, and stops when the outcome is settled: at once for `live`, a day after a failure in case someone runs it again, a week for one it can't tell, 30 days for a plan nobody tags. Time that `crowd` was off or the Mac asleep doesn't end a release: Crow looks again and carries on. `watching` is `false` then, and `crow release watch` starts it again. With no release under way Crow asks GitHub nothing.

It only reads: every call to GitHub is a `GET`.

### Version URLs need your yes

Crow reads a `version_url` only after you allow it for that repo, once, in the web UI: **Settings → Integrations → Releases**. There is no `crow` verb for it, because an agent writes the recipe the address is in. If the recipe changes to another address, that one needs its own yes. `crow release urls` lists them.

It is a plain `GET` over `https`, with no cookies or credentials, made after the deploy job ends, or from the tag on when the tag starts nothing on GitHub. Crow doesn't follow a redirect to another server.

### Checks added after the plan

`reads` lists the read-only checks a release needs: those in the recipe, and those named with `crow release plan --read "…"`. One added later, to the recipe or with `crow release add-read --check "…"`, has `added_after_plan: true`. Crow only lists them. With [approvals](#approving-on-the-card) on, `approval` names the approval that covers each, and one added after you approved the others needs its own yes. So this shows whether one approval of reads per release is enough.

## The release card

A session that works on a release has a card at its top, above the conversation or the terminal, and it stays there while those scroll ([#2017](https://github.com/corveil/crow/issues/2017)). A release belongs to the session that planned it, or to the one `crow release plan --session` names. A session with several has a menu to pick from.

The card has four steps: **Plan**, **Tag**, **Deploy** (or **Publish**, for a repo with no deploy) and **Test**. Each has a sign, a few words, and the time once it is done. Below them, before the tag: how many changes ship, the risky ones, what is held or unanswered, the last checks and the baselines. After it: what production serves, what happened, what failed and how the tests stand. It links to the release's page, its run and its tag. **Less** and **Details** fold it, and on a phone it starts folded.

**It only shows**, unless [approvals](#approving-on-the-card) are on. You still tag by hand. The one thing you can do on it is sign in to AWS while the session waits for that ([AWS sign-ins](automation.md#aws-sign-ins)): it lists what waits and which tests can run without it. It shows this whenever its session waits, also when no test is listed. An agent can't draw this card or change how it looks.

**In the Inbox**, a release that waits on you shows once, with **Open session**, and its session's row says **Release needs you**. If the session waits for an AWS sign-in too, that card is the one entry, and it names the release. A release waits on you when:

- the plan has an open question, or is ready to tag;
- with [approvals](#approving-on-the-card) on, something it needs isn't approved: the recipe, until it is tagged; its checks, until it is known how it went, and after that only those the session adds; a test that hasn't run; a finding to file;
- the tag is at another commit than the plan;
- the deploy or the publishing failed, or something before the deploy did. This ends when you go on with a later version: plan it after the failure, or tag it. One you had planned already doesn't end it;
- it is live or published with a failed check, and no test has a result yet;
- Crow can't tell how it went for a reason you can look into: the version URL needs your yes, the run hasn't started or takes too long, the GitHub release isn't complete, or production still doesn't show the version 15 minutes later.

The last two, and what waits for an approval, end when a later version is tagged. So does a release still in test: its card stays until then, or until each test has a result. When every test has run and one failed, the card says so, and nothing goes in the Inbox: the session's agent reports it.

**It says how old it is.** The card follows the record by itself. When GitHub or the record can't be read, or Crow has stopped following the release, it says so with the time of what it shows.

`crow release show` has the same words under `card`, so the card, the Inbox and the CLI can't disagree.

### What the session notes

Crow doesn't judge a change or run a check, so the session's agent notes what it found:

```bash
crow release note --release acme/api@v0.6.0 --kind risk --name 612 --note "The migration locks the table"
crow release note --release acme/api@v0.6.0 --kind check --name "CI on the commit" --result passed
crow release note --release acme/api@v0.6.0 --kind baseline --name "Error rate" --result taken
crow release note --release acme/api@v0.6.0 --kind test --name "The sign-in page loads" --result open
```

The same kind and name again replaces the note. A check counts only for the commit that was pinned when it was noted. A plan is **ready to tag** once it has a check that passed for its commit and none that failed, every check noted at another commit has been noted again (or taken off with `--remove`), no baseline is missing, and nothing blocks it. With nothing noted, the card says *no checks yet*. The [release skill](#the-release-skill) notes these.

What the tests turned up is noted with `--kind finding`, `open` until it is `filed`.

## Approving on the card

A trial, off by default ([trial flags](trial-flags.md), [#2018](https://github.com/corveil/crow/issues/2018)):

```bash
crow flag on release.approvals
```

> **Until [#2019](https://github.com/corveil/crow/issues/2019), use it only for repos whose tag doesn't deploy to a production that other repos share.** Crow doesn't yet hold a deploy back while another one runs in the same lane. The card says which repos share it. Running a deploy again, cancelling a run and rolling back are still by hand too.

With it on, the card has buttons. You can approve five things, each on its own:

| Approval | What it covers |
|---|---|
| **The recipe** | One version of how the repo releases. It counts for the repo's other releases too, until the recipe changes |
| **Checks that only read** | The listed checks, and the tests noted with `--effect none` |
| **Tag and deploy** | Pushing one tag at one commit, and what that starts |
| **Tests** | The listed tests that write, spend money or reach people. A test nobody described is listed as *nobody said what it changes* |
| **Filing** | The listed findings, filed as issues |

- **An approval names exactly what it covers**, and each opens a dialog that lists it. The record keeps who approved, when and what the card showed. The name is the clone's git name, or your Mac account's: it says whose Crow it was, and proves no one's identity.
- **It works once.** A second click, or a click on another device, shows what became of the first. A test that changes something is covered for one run: to run it again, the session opens it again and you approve it again. A check that only reads may run as often as it takes.
- **A card that is out of date can't approve.** When the commit, the changes, the risks, the checks or the recipe are no longer what the card showed, nothing is approved and the card lists what changed.
- **It ends with the commit.** A plan moved to another commit needs its approvals again. Only the recipe's stays.

### The tag

**Tag and deploy** is locked, with the reasons beside it, while

- the recipe isn't approved, or the repo has none;
- a change is on hold, a question is open, or the release waits for another one;
- a check failed, has to be done again at this commit, or none is noted yet;
- a baseline is missing;
- the release is stopped.

A change nobody decided about doesn't lock it: approving the tag ships everything that isn't on hold.

The button opens a dialog with the repo, the version, the full commit and what the tag starts. Once you confirm, `crowd` waits 10 seconds, and **Cancel** shows on every device that has the card open. Closing the page neither cancels nor hurries it. Then `crowd`

1. asks GitHub whether the tag exists and the commit is still on a branch, and checks that the clone pushes to that repo and no other;
2. compares everything with what you approved again;
3. writes in the record that it is about to push;
4. pushes that one tag at that one commit, with a push that fails if the tag exists.

A hold, a question, a failed check or a new plan ends the approval at once, also during the countdown. Whatever stops it, the card says that nothing was tagged, and why. Crow never moves, forces or deletes a tag. It pushes a lightweight tag, and it skips the clone's git hooks. So a repo that needs signed or annotated tags still has to be tagged by hand.

| What happened | What Crow does |
|---|---|
| Crow stopped during the countdown | Nothing was pushed. It asks you again |
| Crow stopped during the push, or the push gave no clear answer, as when the connection drops | It looks for the tag on GitHub until it can tell. At the approved commit: it carries on. Missing: it asks you again. At another commit: it stops and says so |
| Someone else pushed the tag first, at the planned commit | The card follows that tag and says *Tagged outside this card* |
| The tag is on GitHub at another commit | It stops and says so |
| The Mac slept through the countdown | The approval has ended, and it asks you again |
| The trial was turned off during the countdown | Nothing is pushed |

**Hold** puts one change, or the release, on hold. **Stop**, until the tag is pushed, ends the release's approvals; the recipe's stays. You can take a stop back, and approve again.

### The session waits for the card

Crow tells the release's session what you approved, held or stopped and how the tag ended, one message each, once it isn't busy. The [release skill](#the-release-skill) waits for that message. It runs only the checks and tests that an approval names, and files only the findings that one names. `crow release show` has the approval beside each check, test and finding, or `null`. A test that ran without one says *Ran without your approval* on the card.

### What this doesn't stop

There is no `crow` verb and no MCP tool that approves, and a button an agent shows you can't approve either. **That prevents mistakes. It doesn't stop an agent that means to get around it.** An agent runs as you: it can call Crow's local API as the web page does, change the files below, or push a tag with git.

For a hard limit, use GitHub:

- a **tag ruleset** that says who may create `v*` tags. It only helps when agents don't use an account that may;
- **required reviewers** on the deploy job's environment, so a person says yes on GitHub before the deploy runs.

A signed-in phone can approve: whoever holds your unlocked phone, signed in to Crow, can too.

## The release skill

`/crow-release owner/name` in a Manager does the part of a release that takes judgment, in one session with one page. It replaced `crow-release-review` and `crow-release-test` ([#2020](https://github.com/corveil/crow/issues/2020)).

1. It plans the release, or finds the plan, and reads what is in it from Crow's record.
2. It studies each change: what people see before and after, what can go wrong. It drafts the recipe when the repo has none, and puts risks, blockers and questions on the record.
3. It writes the tests, and lists them on the card with what each one changes.
4. It publishes one private page with all of that. You can say **OK to ship**, **Question** or **Hold** on a change there. A hold or a question reaches the record when the skill next reads the page. The page approves nothing.
5. It says what waits on the card, and ends its turn. **It asks for no approval in chat, and never pushes a tag.**
6. When Crow says what you approved, it takes the baselines, makes the checks, follows the deploy, runs the approved tests, cleans up, and shows you the findings before it files any. When something fails, it says what production serves now, why it failed, and the safest way on.

`/crow-release owner/name check` is the daily check: it adds what merged since the last look to the same page, and studies only that. It can run [on a schedule](cli-reference.md#job-commands).

**With the trial off**, the skill says so once. It still plans, studies, publishes and does the daily check, and it runs nothing against production. You tag by hand, and Crow follows the tag.

**A release Crow has no record of**, because it was tagged before anyone planned it, has no card. That is the only case where the skill asks for approvals in chat, once and as one list.

**A release the old skills started** can be taken over, or finished where it is. `/crow-release` with the folder's name does it. The old folders and pages are never deleted.

## The recipe

A recipe is a JSON file that says how a repo releases. Every field:

```json
{
  "tag_starts": [
    {"workflow": "deploy.yml", "does": "Builds the image and deploys it to production"}
  ],
  "deploy": {"kind": "github_job", "workflow": "deploy.yml", "job": "Deploy to production"},
  "live": [
    {"kind": "version_url", "url": "https://api.example.com/version", "field": "build.version", "reports": "version"}
  ],
  "known_red": [
    {"workflow": "deploy.yml", "job": "Smoke test", "why": "Needs a VPN the runner doesn't have"}
  ],
  "publish": null,
  "lane": "acme-prod"
}
```

| Field | What it says |
|---|---|
| `tag_starts` | Every workflow a tag starts, and what it does. `[]`: a tag starts nothing on GitHub. If the repo is deployed by hand or by another service, give it a `live` check, or Crow takes a tagged release as done. |
| `deploy` | The job that deploys, a `github_job`. A release is judged by this job, not by the color of the run. |
| `live` | How to tell which version is live: any of the three kinds. `[]` when only a command can tell; the session's agent then looks. |
| `known_red` | Jobs that are red on a good release, and why. Never the deploy job. |
| `publish` | For a repo with no deploy: the `release_files` a release has. |
| `lane` | The production system the repo deploys to, by the same name in every repo that shares it. One deploy at a time per lane. Needed with `deploy`. |

A recipe has a `deploy` or a `publish`, not both. It has neither only when a tag starts nothing.

There are three kinds of check:

| `kind` | Fields |
|---|---|
| `github_job` | `workflow` (a file in `.github/workflows`), `job` (the name GitHub shows) |
| `version_url` | `url` (`https`, no user name or password), `field` (the dotted path in a JSON answer; leave it out when the answer is plain text), `reports` (`version`, the default, or `commit`). For the tag `web-v1.0` a version is `web-v1.0`, `v1.0` or `1.0` |
| `release_files` | `files`: names on the GitHub release. `{version}` is the version without its leading `v`, `{tag}` the tag |

Anything else is refused with a reason, including a shell command and a field Crow doesn't know.

This repo has no deploy. Its recipe:

```json
{
  "tag_starts": [{"workflow": "release.yml", "does": "Tests, builds and signs Crow, and makes the GitHub release"}],
  "publish": {
    "kind": "release_files",
    "files": [
      "crow-{version}-macos-universal.tar.gz", "crow-{version}-macos-universal.tar.gz.sha256",
      "crow-{version}-macos-universal.zip", "crow-{version}-macos-universal.zip.sha256",
      "Crow-{version}-macos.app.zip", "Crow-{version}-macos.app.zip.sha256"
    ]
  }
}
```

Save one with `crow release recipe set --repo acme/api --file recipe.json`. It is a **draft** until the operator approves it on [a release's card](#approving-on-the-card). Each change is a new version and a draft again. A record keeps the version it was planned with, and shows the newest one beside it.

## The files

| Path | What |
|---|---|
| `~/Library/Application Support/crow/releases/records/<owner>/<name>/<version>.json` | One release, with its approvals and what Crow did |
| `~/Library/Application Support/crow/releases/recipes/<owner>/<name>.json` | One repo's recipe, every version |
| `~/Library/Application Support/crow/releases/urls/<owner>/<name>.json` | The version URLs you allowed for one repo |

A file that can't be read is moved to `….json.corrupt`. `crow release list` shows it under `unreadable`, and every command on that release or recipe says where it is. Repair the file and take off `.corrupt`, or delete it to start over. Crow won't start over by itself, because the record may say that a tag was already pushed.
