# Studying a release

Step 2 of `SKILL.md`. `V`, `D`, `R` and `T` are as there. The page is written for the operator: what each change means for the people who use the product, in plain words, and what can go wrong when it ships.

## The clone

Look for `{devRoot}/*/{name}` whose `git -C {path} remote get-url origin` is the repo. Only read it (`git show`, `git grep`, `git diff`): never check out, edit or make a branch. With no clone: `gh repo clone owner/name D/clone -- --filter=blob:none`.

## How the repo releases

Read it from the workflows at the planned commit, **never from memory**: in the run this skill came from, the first summary of the saved-plan rules was wrong, and only the apply workflow had the real ones. Find, and cite:

- **what a tag starts**: workflows with `on: push: tags` or `release`, or dispatched by one of those, with their jobs, environments and runners;
- **which job deploys**, by the name GitHub shows, and which jobs are red on a good release;
- **gates**: saved plans, destroy guards, required reviewers, environment secrets, and an environment that doesn't exist yet (GitHub makes it on first use, unprotected);
- **what tells which version is live**, best a public version address;
- **which production the repo shares** with other repos (the recipe's `lane`);
- **what has to drain first**, such as jobs a restart would cut off;
- **how to go back**, and whether the last version's artifact is still there.

The first five are **the recipe**. [Its format](https://github.com/corveil/crow/blob/main/docs/releases.md#the-recipe) is small, and `crow release recipe set` refuses anything else, with a reason. Leave out what you couldn't confirm, and say so. The rest goes on the page as `how`, `order` and `rollback`.

**Preflight, while you're there:** CI on the commit, the saved plan, schema and version prerequisites, quotas, and open PRs that bear on the release: one it needs, or one that must not merge before the tag. For "is this PR ready", read `reviewDecision`, not only `mergeable`: a rebase can dismiss an approval. Note each check you made on the record. Don't list one you didn't make.

## Fanning out

Up to about 10 changes: study them yourself. More: groups of about 10, one `Agent` each, all in one message. Give each:

- the repo, the clone, `since` and the commit, and its changes from `to_study` (number, title, URL);
- what you found about how the repo releases;
- the format below, and the rules: read the diff, the description and the review comments; read only; no writes to GitHub, no tags, nothing against production;
- where to write: `D/study/{group}.json`, one array, then `R check --study` on it until it is clean.

Then `R add` puts them in `items.json` and gives each its id. A change that is there already keeps its id and its decision, and gets the new text.

## One write-up

`R check` enforces it.

| Field | Required | What |
|---|---|---|
| `pr`, or `sha` | yes | The PR's number, or the commit of a change with no PR |
| `url` | with a PR | Its URL. It also tells another repo's PR from this one's |
| `title` | yes | What it does, in words a user would recognize |
| `audience` | yes | Who notices: "Staff only; customers see nothing" |
| `category` | yes | A short tag: `security`, `billing`, `infra`, `docs` |
| `before`, `after`, `fixes` | yes | What people see today, what they see after, and what that fixes |
| `pros`, `cons` | yes | At least one each. "None found" is an answer |
| `risk_level`, `risk` | yes | `high`, `medium` or `low`: how risky it is to **deploy**, and why: migrations, locks, flags, whether going back is safe |
| `blocker` | | Why it must not ship as it is. It also goes on the record as a hold |
| `deploy_prereqs`, `questions` | | What a person must do around the deploy, and what only the operator can answer. Both go on the record as questions |
| `no_test` | | Why nobody has to test it, instead of a case: "A comment in a workflow" |
| `not_merged` | | `true` for an open PR this release depends on |

`id` and `added` are filled in by `R add`. An id is the key of the operator's decision: never change one.

**Risk is about this deploy.** A problem that was there before goes under `findings` on the page, not in a change's risk.

## The synthesis

In `items.json`, beside `items`:

| Field | What |
|---|---|
| `verdict` | `{level, headline, paragraphs}`. One line on what to ship and what to hold, then the reasoning |
| `blockers` | `[{title, why, action, url, soft}]`. `soft: true` is a "do first" |
| `top_risks`, `user_visible` | A few lines each. Ten risks are no risks |
| `cleared` | What you checked and is fine, with the result |
| `how`, `order`, `live` | What the tag does, the order things ship in, and the command that shows what is live |
| `rollback` | `[{text, cmd}]`, as the workflows really do it |
| `findings` | `[{tag, title, why, action, url}]`: found on the way, not caused by this release |
| `method` | How the study was made, one line per step |
| `check_note` | One line on what changed since the last look |
| `title` | Only when `{name} {version} release` won't do |

Put the riskiest changes first in `items`. When a later study changes what a decided change means, tell the operator: they decided on the old text.
