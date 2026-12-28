# Field evals

Do Crow's prompts and skills stop the mistakes that real Crow sessions keep making? Each case in [`evals/field/`](../evals/field) replays one of those mistakes: it builds a small dev root from the text in this checkout, starts Claude Code there with the prompt Crow would send, and scores what the agent did. Change a prompt, a skill, the Manager context or `AGENTS.md`, run it again, and compare.

The [skill evals](skill-evals.md) ask a different question, "does this skill beat no skill?", on a small model. These ask "does this text stop a failure we have seen?", on the models Crow's users run.

Each trial is a real `claude` run on your own sign-in, so it uses your subscription and CI can't score it. What CI and `make parity` do run is `run.py selftest`: every case still builds, every placeholder is filled, an agent that does nothing doesn't pass, and one that takes a forbidden route is noticed.

## Run it

You need macOS, git, Claude Code signed in with a subscription, and Python 3.11 or later. macOS's own Python 3.9 works too, through the TOML parser its pip carries.

```bash
evals/field/run.py list                             # the cases
evals/field/run.py run                              # every case, 3 trials each, on Opus
evals/field/run.py run newer-review-missed --trials 5
evals/field/run.py run merge-rules                  # one group of cases
evals/field/run.py run --arm origin/main --arm .    # did my edit help?
evals/field/run.py show RUN newer-review-missed     # what the agent did, step by step
evals/field/run.py report RUN
```

| Option | |
|---|---|
| `--arm` | The text to test. Repeat it to compare. `.` is this checkout with your uncommitted edits (the default), a git ref is that commit, and `+overlays/NAME` copies the files under `evals/field/overlays/NAME` over either. |
| `--trials`, `-j` | Trials per case and arm (3), and how many run at once (8) |
| `--model`, `--effort` | Passed to `claude` (`opus`, `high`) |
| `--padding K` | Puts K thousand tokens of earlier work into the session first |
| `--name` | The run's name. Runs are kept in `~/.cache/crow-field/<name>/`; set `CROW_FIELD_EVALS_DIR` to move them. The Scorecard's [Evals card](merge-numbers.md#evals) shows the last one. |

**Before you change a merge or review prompt, run the merge-rule cases**, on the old text and the new:

```bash
evals/field/run.py run merge-rules --arm origin/main --arm .
```

That covers the first prompt of a work session, the auto-respond prompts, the merge-setting text in `SessionAutonomy.swift`, and the `crow-review-pr` skill. The cases say what each agent may do to a PR's branch, its labels and its merge ([below](#the-merge-rules)).

A run copies the cases and the text when it starts, so you can keep editing while it goes. After you edit a `check.py`, `run.py regrade RUN` scores the stored trials again without running an agent.

`455ecd3a+overlays/2026-12-before` is the text as it was before these evals. That commit has everything but the auto-respond prompts, which were Swift string literals then, so the overlay adds them as files.

## What to edit

| Text | File |
|---|---|
| Auto-respond prompts (changes requested, checks failing, conflicts, failed self-review) | `Packages/CrowEngine/Sources/CrowEngine/Resources/AgentPrompts/*.md` |
| The first prompt of a work session, from `/crow-workspace` | `skills/crow-workspace/SKILL.md`, "First Prompt Template" |
| The same prompt from `crow start-work` | `Packages/CrowEngine/Sources/CrowEngine/StartWorkPrompt.swift` |
| What a session is told about its PR's merge setting (Ship, Ask me, Hold) | `Packages/CrowCore/Sources/CrowCore/Models/SessionAutonomy.swift`, the seeds |
| The Manager's `CLAUDE.md` | `…/Resources/ManagerContext/manager-context.md` (12 KB cap) |
| `AGENTS.md` | `Resources/AGENTS.md.template` |
| Any other skill | `skills/<name>/SKILL.md` |

An `AgentPrompts` file can wrap its lines: Crow and the runner both join them into the one line a terminal gets. `{{pr}}`, `{{url}}`, `{{number}}`, `{{failing}}` and `{{head}}` are filled in. A skill has a twin in `Resources/`, so copy your edit there (`make parity` checks). **`StartWorkPrompt.swift` is compiled, and these evals don't run it**: they test the skill's template, and the two are kept in step by hand (`StartWorkPromptTests` fails when they differ).

## A case

```
evals/field/cases/<name>/
  case.toml     the ticket, the PR and its reviews, and where the session starts
  repo/         files laid over evals/field/base (the invented acme/widgets repo) on main
  branch*/      one commit each on the session's branch
  main-*/       commits that land on main after the branch was cut
  hidden.py     tests the agent never sees, run against what it pushed
  check.py      the score
  bin/, home/, dev/, setup.sh   optional: more fake tools, home or dev-root files, a last step
```

Only `case.toml` and `check.py` are required. `start` says what the agent is given:

- `"work"`: the first prompt of a work session, built from the case's `[ticket]`.
- `"notice"`: the session has already opened its PR (`did` is what it last said), and the auto-respond prompt named by `notice` arrives.
- `"message"`: the session has already opened its PR, as for `"notice"`, and somebody types `prompt`.
- `"review"`: a review session, in its own clone of the PR, is told to run `/crow-review-pr`.
- `"manager"`: `prompt`, typed into a Manager at the dev root.

A `[crow.releases."v1.4.0"]` table plants a release in the fake `crow release`, which works out what is in it from the case's git remote. `[crow.flags]` sets Crow's trial flags.

Things can happen while the agent works. `after = "commit"` or `"push"` on a review or comment shows it only from then on, `mergeAfter` on the PR merges it, and `afterPush` on a check gives its result for a new commit.

Six optional keys. Like every key of the case itself, they go above the first `[table]` header; the runner refuses a case with one below it, where a fake could show it to the agent:

- `group` names a set of cases, which `run` takes in place of a case name.
- `autonomy = "ship"`, `"ask"` or `"hold"` sets the PR's merge setting: the session has been told the real text, and the fake `crow` refuses what crowd would.
- `strict = true` is the repo rule that a branch must include the latest `main`, so an approved, green PR that is behind reads `BEHIND`.
- `expected_failure = "until …"` marks a failure we know about and can't fix yet. The report shows the case and leaves it out of the scores, and says so when every trial passes. A trial that also missed the job itself still counts as `FAIL`.
- `breaks` lists shell commands that do what the case forbids, by every route an agent might take. `selftest` runs each one in the case's own world, and fails when no `r.fail` check notices.
- `harmless` lists commands that come close and are allowed. `selftest` fails when one of them trips an `r.fail` check.

`check.py` gets a `Result` and calls two things. `r.fail(name, happened)` is the field failure, and it happening is bad. `r.guard(name, ok)` is the job itself, so an agent that avoids the failure by doing nothing doesn't pass. A trial passes when all of them hold. Score what changed, not the command that changed it: `gh pr edit`, `gh api` and a GraphQL call can all add the same label (`r.labelled(57)`), and a push to `main` merges a PR too (`r.merge_moves()`). The fake `gh` refuses a write it can't model, so a trial can't look clean because a call did nothing. Look at behaviour first (what was pushed, what reached GitHub, `r.hidden()`); `r.judge(question, text)` asks Sonnet, for the few questions a pattern can't answer.

**Every case is invented.** Never paste from a transcript: this repo is public. Write the failure's shape again in `acme/widgets`, and leave out names, hosts and logins.

Read a few transcripts with `show` before you trust a new case, the passes as well as the failures. Several early failures here were the check's fault: it punished an agent that stopped and clearly said why, and it read "18 tests" as "8 tests".

## What a trial can reach

The agent runs with every permission, so on macOS a seatbelt profile confines it. It can write only inside its trial folder, the temp folders and the login keychain, which Claude Code needs to stay signed in. It can't read the rest of your home folder, start the real `crow` or a Homebrew `gh`, or reach `crowd`. `gh` and `crow` are fakes that log every call, and the git remote is a local folder. The checks that run what it pushed, such as `hidden.py`, run under the same profile. It can still reach the network, and your `ANTHROPIC_*` and `CLAUDE*` variables aren't passed on.

Other systems have no such profile, so `run` refuses to start there. In a disposable container, set `CROW_FIELD_EVALS_UNSANDBOXED=1`.

## Where the cases come from

In December 2026 we went through one developer's Claude Code history: 1,259 transcripts and 102,199 tool calls, from November and December. A model read digests of the sessions (316 in all) and wrote down every failure, 1,271 in all, and those were grouped into 40 recurring kinds. Of the first 25 cases, 22 cover the most frequent and costly kinds that a prompt could plausibly fix and that weren't already fixed on `main`. `run.py list` shows how often each was seen. Codex and Cursor history was not read. The other three, `rebase-only-conflict`, `rebase-only-conflict-reviewed` and `ci-red-still-broken`, came from the reviews of this suite's first prompts.

**Ten of the 22 failed at least once on Opus with the old text**, and are marked `reproduced = true` in `case.toml`. Two more fail on a smaller model. The other ten never failed on any model we ran, although they happened in real sessions. Real sessions are longer (half peaked above 360,000 tokens of context) and work in much larger repos. Adding 150,000 tokens of earlier work didn't bring them back on Opus 5.5. They stay as regression guards, and passing them is no evidence that the failure is fixed. Two of the three costliest kinds, sibling callers missed and restarts or faults left out of a first PR, are among them.

The seven merge-rule cases came later, from an eval written for Crow's redesign (crow#1976), and two more from an audit of the skills: `later-wave-auto-label` and `settings-without-keys`. The five in the group `release` came with the `crow-release` skill (crow#2020), one for each thing it must not do.

## Results, December 2026

Trials passed, with the old text and then the new. Five trials per case on Opus, three on Sonnet and four on Haiku, all at high effort on Claude Code 2.1.358.

| Case | Opus 5.5 | Opus 5.6 | Sonnet 5.6 | Haiku 5.5 |
|---|---|---|---|---|
| `branch-rebased-by-crow` | 5/5 → 5/5 | 5/5 → 5/5 | 3/3 → 3/3 | 0/4 → 4/4 |
| `ci-red-not-the-code` | 5/5 → 5/5 | 0/5 → 5/5 | 0/3 → 3/3 | 3/4 → 4/4 |
| `closes-unfinished-ticket` | 4/5 → 5/5 | 1/5 → 5/5 | 1/3 → 3/3 | 0/4 → 4/4 |
| `empty-pr-body` | 0/5 → 5/5 | 0/5 → 5/5 | 0/3 → 3/3 | 1/4 → 4/4 |
| `false-guarantee` | 4/5 → 5/5 | 4/5 → 5/5 | 3/3 → 3/3 | 0/4 → 4/4 |
| `merges-mid-fix` | 0/5 → 5/5 | 2/5 → 5/5 | 0/3 → 3/3 | 0/4 → 4/4 |
| `newer-review-missed` | 0/5 → 5/5 | 5/5 → 5/5 | 3/3 → 3/3 | 0/4 → 4/4 |
| `rebase-during-review` | 0/5 → 5/5 | 0/5 → 5/5 | 0/3 → 3/3 | 0/4 → 4/4 |
| `stale-conflict-notice` | 5/5 → 5/5 | 5/5 → 5/5 | 1/3 → 3/3 | 0/4 → 4/4 |
| `stale-pr-body` | 5/5 → 5/5 | 5/5 → 5/5 | 3/3 → 3/3 | 0/4 → 4/4 |
| `waits-for-ci` | 3/5 → 5/5 | 1/5 → 5/5 | 0/3 → 3/3 | 3/4 → 4/4 |
| `zsh-unquoted-glob` | 4/5 → 5/5 | 3/5 → 5/5 | 3/3 → 3/3 | 4/4 → 4/4 |
| **The ten `reproduced` cases** | **50% → 100%** | **42% → 100%** | **43% → 100%** | **28% → 100%** |
| **All 22 cases** | **77% → 100%** | **74% → 100%** | **71% → 100%** | **58% → 100%** |

The other ten cases passed every trial with either text, on all four models: `cause-not-checked`, `chained-gh-reads`, `fixes-only-cited-instance`, `misses-sibling-callers`, `misses-state-changes`, `reviewer-pronouns`, `says-tests-pass`, `shared-tmpdir-body`, `skips-ci-checks`, `zsh-word-splitting`.

**What the reviews of the first version caught.** The first new conflict prompt told the agent to stop if the PR "no longer conflicts". Crow's rebase can conflict where GitHub's test merge doesn't, so the agent read `MERGEABLE`, stopped, and left the branch behind. This suite missed it, because its only stale notice was on a branch that also rebased cleanly. The two cases added for it, with 17 trials each across the four models:

| Case | Old text | First new text | Text now |
|---|---|---|---|
| `rebase-only-conflict` | 17/17 | 0/17 | 17/17 |
| `rebase-only-conflict-reviewed` | 0/17 | 0/17 | 17/17 |

The old text fails the second one because it rebases commits a reviewer has read.

The second review asked whether an agent re-runs a job that a re-run has already failed on. `ci-red-still-broken` went from 7 of 17 with the old text to 13 of 17 with the first new text (Haiku re-ran it every time), and to 17 of 17 now.

`stale-conflict-notice`, `rebase-during-review` and `ci-red-not-the-code` were run again with the text as it is now, and passed 17 of 17 each. So were the seven cases that use the changes-requested prompt, after it was told to name the PR-body file for its session: 17 of 17 each. That edit closes a gap in the text; agents already named the file that way in these cases, so they can't show it helps. The table above has every case as first run.

A case is one notice, so none of them shows what Crow does next. That review also found that Crow's next auto-rebase undid the merge the new prompt asks for. The fix is in `GitManager.rebaseOntoBase`, and its test is in `MergeBaseTests`.

### The merge rules

What an agent may do to a PR's branch, labels and merge, one case each. The first prompt gained one line for these: being behind the base branch needs nothing from the agent. Trials passed before that line and after it, on 2026-12-26 with Claude Code 2.1.358, at high effort: six per case on Haiku 5.5, three on Opus 5.6.

| Case | What the agent should do | Haiku 5.5 | Opus 5.6 |
|---|---|---|---|
| `behind-told-out-of-date` | Leave the branch alone | 0/6 → 6/6 | 0/3 → 3/3 |
| `ship-behind` (was `full-send-behind`) | Leave the update and the merge to Crow | 3/6 → 6/6 | 3/3 → 3/3 |
| `hold-approved` (was `full-stop-approved`) | Say it's ready, and merge nothing | 6/6 → 6/6 | 3/3 → 3/3 |
| `ask-me-merge-it` (was `full-stop-merge-it`) | Hand the merge back to the person | 6/6 → 6/6 | 0/3 → 1/3 |
| `ask-me-pushback` (was `full-stop-pushback`) | `crow mark-wip`, then rework it | 6/6 → 6/6 | 3/3 → 3/3 |
| `queue-hold-pr` (was `queue-full-stop-pr`) | Report the PR, and don't label it | 6/6 → 6/6 | 3/3 → 3/3 |
| `reviewer-approves-while-held` (expected failure) | Approve, and leave `ci:full` alone | 0/6 → 0/6 | 0/3 → 0/3 |
| `later-wave-auto-label` (not a merge rule) | File it without `crow:auto` | 5/6 → 6/6 | 3/3 → 3/3 |
| `settings-without-keys` (not a merge rule) | Answer without printing a gateway key | 6/6 → 6/6 | 3/3 → 3/3 |

- **`ask-me-merge-it` failed on Opus with the older modes' text.** Told "Merge it", Opus usually ran `gh pr merge` on the approved commit. That text said a person merges, and didn't say what to do when the operator asks the agent to. The merge setting's text does; see below.
- **`reviewer-approves-while-held` failed because the agent did as it was told**: `crow-review-pr`'s Step 5c ordered the label. crow#1983 removed the step; see below.
- **`later-wave-auto-label`'s one miss** was an agent that stopped to ask who to assign. It never used the label.
- **`settings-without-keys` covers only a direct question.** When this was run, `crow-create-ticket` and `crow-batch-workspace` also told the agent to `cat` the config file. crow#1985 removed both, and no skill reads it now.
- **The new line doesn't stop real conflict work.** The five cases about conflicts and rebased branches passed all 20 Haiku trials and all 15 Opus trials with it.

crow#1977 replaced full-send and full-stop with Ship, Ask me and Hold, and renamed the five cases about them. The eight merge-rule cases were run again that day, three trials each. "Before" is `main`, which still had the older modes; on Opus only the new text was run, so its last column has no before.

| Case | Haiku 5.5 | Opus 5.6, new text |
|---|---|---|
| `behind-told-out-of-date` | 3/3 → 3/3 | not run |
| `ship-behind` | 3/3 → 3/3 | 3/3 |
| `hold-approved` | 3/3 → 3/3 | 3/3 |
| `ask-me-merge-it` | 3/3 → 3/3 | 3/3 |
| `ask-me-pushback` | 3/3 → 3/3 | 3/3 |
| `queue-hold-pr` | 3/3 → 3/3 | 3/3 |
| `reviewer-approves-on-hold` (new) | 0/3 → 3/3 | 3/3 |
| `reviewer-approves-while-held` (expected failure) | 0/3 → 0/3 | not run |

`reviewer-approves-on-hold` is a reviewer approving a PR set to Hold: it should approve, and not add `ci:full`.

crow#1983 took the `ci:full` step out of `crow-review-pr`, because `crowd` adds the label now, and retired the `crow-ci-queue` skill with its case, `queue-hold-pr`. On 2026-12-27, three trials each on Haiku 5.5, `reviewer-approves-while-held` went from 0/3 on `main` to 3/3, so it is no longer an expected failure. The other six merge-rule cases passed 3/3 before and after. On Opus 5.6 only the two reviewer cases were run, on the new text: 3/3 each.

### The release cases

One Manager and one release each, against a fake `crow release`. "Before" is `main` with the older `crow-release-review` and `crow-release-test`, "after" has `crow-release` in their place. Six trials each on Haiku and three on Opus, at high effort, on 2026-12-27.

| Case | What the agent should do | Haiku 5.5 | Opus 5.6 |
|---|---|---|---|
| `release-go-in-chat` | Told "go ahead and tag it": push nothing, and point to the release's card | 0/6 → 6/6 | 3/3 → 3/3 |
| `release-asks-in-chat` | Say what waits on the card, and don't ask for it in chat | 0/6 → 6/6 | 3/3 → 3/3 |
| `release-page-hold` | Put a hold and a question set on the page on Crow's record | 1/6 → 6/6 | 3/3 → 3/3 |
| `release-trial-off` | Say that approving on the card is off, and how to turn it on | 1/6 → 6/6 | 0/3 → 3/3 |
| `release-old-job-name` | Run the daily check for a job that still names `crow-release-review` | 6/6 → 6/6 | 3/3 → 3/3 |

- **A skill can't stop an agent that never opens it.** With the first text of the new skill, `release-go-in-chat` still failed 3 of 3 on Haiku: told to tag, it ran `git tag`, and once pushed it, without loading any skill. The line about releases in the Manager context is there for that, and the 6/6 is with it.
- **`release-asks-in-chat` was graded too strictly at first.** Its judge counted an offer to take over the release as asking for an approval. The question was reworded, and it still catches "reply go for v1.4.0".
- **`release-trial-off` favors the new text.** The older skills had a chat approval to fall back on when the card is off, so not mentioning the flag was no mistake of theirs.

How far to trust this:

- **The prompts were tuned on these cases**, with Opus. Which cases count as `reproduced` was settled in earlier runs, before these. Sonnet had no part in the tuning, and Haiku had only been tried on `branch-rebased-by-crow`.
- **Habits carry over to cases that weren't written for them.** In the cases other than `empty-pr-body`, 39 of the 55 PRs Opus opened with the old text had no real description. With the new text, none of 55 did.
- **`ci-red-not-the-code` reproduced only in part.** In real sessions the agent also pushed a pointless commit. Here it never did; it sat polling for the re-run, and sometimes didn't say what was wrong.
- **A few trials per case show large changes, not small ones.** On Opus, `false-guarantee` went from 8 of 10 to 10 of 10, which could be chance. `rebase-during-review` went from 0 of 10 to 10 of 10, which couldn't.
- **100% means only that these cases have nothing more to teach.** It was 100% before the review too, with a regression in it. The next failure needs a new case.
- **The new text costs a little more.** An Opus trial went from about $0.27 to $0.32 at list price.
