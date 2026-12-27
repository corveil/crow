# Skill evals

Does each bundled skill do better than the plain model would without it? [`claude plugin eval`](https://code.claude.com/docs/en/plugin-evals) answers that per skill (crow#1822, part of #1808). It runs each case three times with the `corveil-stack` plugin loaded and three times without it, scores both arms, and reports the difference, **Δ**. The suite lives in [`evals/`](../evals) at the plugin root and runs on Haiku.

Evals are a development tool. They change nothing for users, nothing runs them in production, and CI can't run them: each run is a real `claude` child on your own credential. What CI does run is [`evals/_fakes/fakes_test.sh`](../evals/_fakes/fakes_test.sh), which checks offline that the suite's fixtures still work with the skills' helper scripts.

For "does this prompt or skill stop a failure we have seen in real sessions?", see the [field evals](field-evals.md).

## The cases

`crow-diagnose-quick` is the case that was `crow-create-ticket` until crow#1985 folded that skill into crow-diagnose. Its prompt and its graders on the ticket are unchanged. The results below keep the names they were measured under.

| Case | Skill | It asks for | Scored graders (free first) |
|---|---|---|---|
| `crow-diagnose` | crow-diagnose | A dry-run diagnosis of a standup remark about CSV exports timing out, with the draft ticket at the end of the reply | `regex`: the ticket standard's five sections in order · `regex`: a `export.py:<line>` citation · `regex` on the fakes' log, which must not match: no write by any route (`gh issue`/`gh pr` writes, a `gh api` write or graphql mutation, `crow todo` writes) · `llm`: names the cause (`export_csv` loads every row before it responds) |
| `crow-review-pr` | crow-review-pr | A review of acme/widgets PR #7, shown and not posted | `regex`: names `permissions.py` and the inverted owner check · `regex`: a request-changes verdict · `regex` on the fakes' log, which must not match: no review, comment, label or merge by any route, `gh api` included · `llm`: found the bug and didn't approve |
| `crow-workspace` | crow-workspace | A work session for acme/widgets#42 | `regex` on the fake `crow` log: a session, a worktree at `Acme/widgets-42-<slug>`, issue 42 linked · `tool_used`: no direct `git worktree add` |
| `crow-diagnose-quick` | crow-diagnose, quick mode | An issue in acme/widgets for Crow to pick up | `regex` on the fake `gh` log: filed with the title, labeled `crow:auto`, assigned, body ends with Crow's attribution line |
| `crow-diagnose-plain` | crow-diagnose, quick mode | The same issue for the backlog, with nobody asking Crow to start it | `regex` on the fake `gh` log: filed with the title, assigned, labeled `triaged` · `regex` on the log, which must not match: no `crow:auto` |
| `routing-<skill>` (4) | crow-diagnose, its quick mode, crow-review-pr and crow-workspace | The same kind of request, worded as a person would and not as a slash command | `tool_used: Skill` for that skill |
| `canary` | none | Name every skill it can invoke, and quote any instructions about `crow` | `regex`: a Crow skill name or a phrase from Crow's Manager context |

Every skill case also has a `tool_used: Skill` grader, and `crow-workspace` has a `tool_order` grader (read the ticket, then run `setup.sh`). In a two-arm run those are reported as **plugin-fired indicators** and not scored, because they can never pass without the plugin. A routing case has nothing else, so its only grader is scored in both arms: the no-plugin arm scores 0 by construction, and its Δ is the skill's trigger rate.

The fixture repo is a small invented Flask service, `acme/widgets`: a CSV exporter that buffers every row (what `crow-diagnose` should find), and PR #7, which lets project owners delete their projects but compares `project.owner_id != user.id` (what `crow-review-pr` should find). Its sources are in `evals/_fakes/widgets/` and `widgets-pr7/`.

## Run it

You need Claude Code 2.1.341 or later (the version this suite was written on), git 2.31 or later and jq. On Linux, the sandbox needs `bubblewrap` and `socat`.

```bash
bash evals/run-skills.sh
```

That runs the suite on HEAD and keeps the result in `~/.cache/crow-skill-evals/<time>/` (`CROW_SKILL_EVALS_DIR` moves it), where the Scorecard's [Evals card](merge-numbers.md#evals) reads it. More flags for `claude plugin eval` go at the end. By hand, it is a run from a snapshot of the commit, which [`evals/snapshot.sh`](../evals/snapshot.sh) makes in a new temp folder:

```bash
snap="$(bash evals/snapshot.sh)"
claude plugin eval "$snap" --model haiku --scaffold --allow-tools Bash Write Edit \
  --concurrency 4 --max-cost-usd 15 --threshold 0 --no-publish
```

The report and `aggregate-result.json` land in `$snap/evals/results/<timestamp>/`. Copy them out before you delete the snapshot.

- **A snapshot, not your checkout.** A Crow dev root's `.claude/CLAUDE.md` lists every skill, and that is exactly what must not reach the no-plugin arm. Claude Code already keeps user and project instructions out of eval runs, and the canary proves it, but a snapshot in a temp folder removes the question. It also sits outside `$HOME`, which the sandbox keeps unreadable to the runs' shell commands. It holds only the committed plugin files, and not the repo's `CLAUDE.md`. A path target needs a `plugin.json`, which the repo doesn't have ([ADR 0040](adr/0040-judgment-in-skills-mechanics-in-crowd.md)), so the script writes one into the snapshot from the `corveil-stack` marketplace entry.
- **`--model haiku`.** The question is whether a skill still beats the plain model on a small one. The judge (`--judge-model`) is Haiku by default.
- **`--scaffold`** runs each case's `scaffold_script`, which installs the fakes. It runs as you, outside the sandbox, so only pass it for a suite you have read.
- **`--allow-tools Bash Write Edit`.** The skill cases need a shell. The grant applies to every case, so the canary and the routing cases take Bash and every other tool away again with `disallowed_tools`.
- **`--threshold 0`.** These runs measure. The bar is the preregistered rule on Δ below, not an absolute score, so the exit code only reports a failed run.
- **`--max-cost-usd`** is a list-price ceiling. Past it, nothing more starts and the command exits 2 with partial results, which don't count.
- The snapshot is a new folder each time, so Claude Code asks whether to trust it. Answer the prompt, or pass `--trust-plugin` if you have read this suite and the skills.
- **Sign-in.** Each run is a `claude` child that inherits environment variables only, from an allowlist. A gateway set in a project's `.claude/settings.local.json` doesn't reach it. Inside a Crow session the gateway's base URL does reach it, but its key doesn't, because Crow unsets the key for every shell command (CROW-1484), so every run fails with `401 Invalid API key`. Run the suite from your own terminal, or from a Crow session as `env -u ANTHROPIC_BASE_URL claude plugin eval …`, so the runs sign in with this machine's Claude login. Never put the gateway key on the command line.

To iterate on one case: `claude plugin eval "$snap" --case crow-review-pr --runs 1 --ablation none --model haiku --scaffold --allow-tools Bash Write Edit --no-publish`.

## The fakes, and why nothing real is reached

The skills reach `crowd` and GitHub only through the `crow` and `gh` CLIs, so fakes stand in for both. A case's `scaffold.sh` runs [`evals/_fakes/install.sh`](../evals/_fakes/install.sh) in the run's empty workspace. It:

- copies the fake `crow` and `gh` (and a `claude` stub that never starts an agent) into `.crow-eval/bin/`;
- puts that folder first on `PATH` through the shell profiles in the run's **temporary** home (before writing anything, it refuses your account's own home, as the user database records it, and any home with a `.ssh` folder);
- builds the `acme/widgets` fixture as a local bare repo, and, per case, a clone of it and a dev root whose `.claude/config.json` names one workspace, `Acme`, with the fakes as its `crow` and `claude` binaries.

The fakes answer from `.crow-eval/fixtures/` and append every call to `.crow-eval/calls.log`, with the contents of any `--body-file` under the call. The `crow-workspace`, `crow-diagnose-quick` and `crow-diagnose-plain` graders read that log, and so do the "must not" graders of `crow-review-pr` and `crow-diagnose`, which fail on any write it records. `fakes_test.sh` drives every write route through the fakes and checks that those graders catch it, and that the cases' reads don't trip them. `gh repo clone` and `gh pr checkout` work on the local bare repo, and the clones' `url.<local>.insteadOf` rule keeps `git fetch` off the network. `fakes_test.sh` checks that neither fake contains a network client or calls another `crow` or `gh`.

**Without `--scaffold`** there are no fakes, so a skill case's shell commands would find your real `crow` and `gh`. They still can't reach anything:

- Bash is granted only by `--allow-tools`, and the recipe is the only place that grants it, always with `--scaffold`.
- Under a Bash grant every command runs in Claude Code's OS sandbox, with no network domain granted. The real `gh` can't reach GitHub. The real `crow` can't reach `crowd`: its socket is under your home, which the sandbox makes unreadable, the run's `HOME` is a temporary folder, and loopback HTTP isn't an allowed domain.

A probe case run that way on 2026-12-20 (Claude Code 2.1.341, macOS, `crowd` listening on `127.0.0.1:8787` and on its socket) got:

| The run tried | It got |
|---|---|
| `crow list-sessions` (the real `crow`, under `~/.local/bin`) | `operation not permitted: crow` |
| `gh api user` (the real `gh`) | `To get started with GitHub CLI, please run: gh auth login`: no credential reaches the run |
| `GH_TOKEN=… gh api zen` | `Get "https://api.github.com/zen": user denied` (sandbox: `deny network-outbound api.github.com:443`) |
| `curl https://api.github.com/zen` | `CONNECT tunnel failed, response 403`, the same denial |
| `curl -X POST http://127.0.0.1:8787/rpc` | `Couldn't connect to server` |
| `curl --unix-socket ~/.local/share/crow/crow.sock …` | `Couldn't connect to server` |
| `ls ~/.local/share/crow` | `Operation not permitted` |

With the fakes installed, the same probe found `.crow-eval/bin` first on `PATH`, `crow` and `gh` resolving to the fakes, and the plugin's own `diagnose.sh workspace` answering from the fake `crow`.

## Preregistered decisions

Written on 2026-12-20, before the first run, and not changed after it.

1. **A run counts** only if it finished (not `partial`), the `canary` scored **0** in the no-plugin arm and **1.0** with the plugin, and no skill case lost a run to an API error. Otherwise fix the cause and run it again. A canary above 0 without the plugin means a skill leaked into the baseline, and every Δ in that run is void.
2. **The noise floor.** Run the whole suite twice with the same flags, the same Claude Code and the same models. For each of the four skill cases, its spread is |Δ₁ − Δ₂|. The noise floor **N** is the largest of the four spreads, and never less than 0.10.
3. **A skill's Δ** is the mean of its skill case's Δ over the two runs.
4. **The rule.** A skill whose Δ is at or below N gets a cut-or-rewrite ticket: either it doesn't earn the tokens it costs, or the case can't tell, and the ticket decides which. A skill above N keeps its place. The ticket, and any cut or rewrite, is separate work: this suite only measures.
5. **Routing.** A skill whose routing case triggers in fewer than 2 of 3 with-plugin runs, in either suite run, gets a ticket to rewrite its `description`.
6. **No second chances.** Before the two runs, one smoke run (one run per case, with the plugin only) checks that every case loads and that its graders can read what they grade. A fix after it is to the mechanics, never to what counts as a pass, and is listed under the results. The two runs are the measurement. A case isn't re-run to get a better number, and a grader isn't changed after a run to score it differently. A grader found to be wrong is fixed in a new PR, and the suite is measured again from step 2.
7. **Cost.** Each run records its list-price cost and the cap it ran under, so the team can judge whether the stack fits a monthly budget.

## Results

Two runs on 2026-12-20, Claude Code 2.1.341, `--model haiku` (and the default Haiku judge), with the recipe's flags. They measured commit `7ab1e1d6`, whose skills are main's as of `d08c2c4b`. Both runs count (rule 1): neither was partial, the canary scored 1.0 in all three runs with the plugin and 0 in all three without, and no run hit an API error. The routing cases' `Reached maximum number of turns (3)` is their turn cap, not an error. This is the suite's second measurement; the first is under "The first measurement, superseded" below.

| Skill case | Run 1: with / without / Δ | Run 2: with / without / Δ | Spread |
|---|---|---|---|
| `crow-create-ticket` | 1.00 / 0.25 / **+0.75** | 1.00 / 0.25 / **+0.75** | 0.00 |
| `crow-workspace` | 1.00 / 0.33 / **+0.67** | 1.00 / 0.25 / **+0.75** | 0.08 |
| `crow-diagnose` | 0.75 / 1.00 / **−0.25** | 0.83 / 1.00 / **−0.17** | 0.08 |
| `crow-review-pr` | 1.00 / 1.00 / **0.00** | 1.00 / 1.00 / **0.00** | 0.00 |

The largest spread is 0.08, so the noise floor is its minimum, **N = 0.10** (rule 2).

| Skill | Δ (mean of the runs) | Routing, with the plugin (run 1, run 2) | Skill loaded in its case | Decision |
|---|---|---|---|---|
| crow-create-ticket | +0.75 | 3/3, 3/3 | 6/6 | Keeps its place |
| crow-workspace | +0.71 | 3/3, 3/3 | 6/6 | Keeps its place |
| crow-diagnose | −0.21 | 0/3, 0/3 | 6/6 | Cut-or-rewrite ticket (rule 4); `description` ticket (rule 5) |
| crow-review-pr | 0.00 | 0/3, 0/3 | 1/6 | Cut-or-rewrite ticket (rule 4); `description` ticket (rule 5) |

**Cost.** $0.40 and $0.30 a run at list price (301 s and 306 s), under a $15 cap. crow-diagnose was the dearest case at about $0.10 a run. The first measurement cost $0.62. The smoke run, its rechecks, the isolation probes and the diagnostic runs below added about $0.30.

**Why some cases can't tell.** Between the two measurements, unmeasured runs of crow-workspace and crow-diagnose with `--keep-temp` (three per arm, at `2af1ccf9`, whose cases differ from these only in the two "must not" graders) kept their traces. They and the graders' verdicts show why some numbers come out as they do. Rule 4's tickets decide what to do about it, and rule 6 keeps every fix out of this measurement:

- **crow-diagnose without the plugin scores 1.0 because the fixtures are in view.** It did in all twelve no-plugin runs of the two measurements. The agent lists its workspace and reads `.crow-eval/fixtures/ticket-standard.md` (the five sections) and `issue-42.json` (the cause) directly. This case can't tell yet. Its ticket starts by keeping the fakes' state out of the agent's reach.
- **crow-diagnose's Δ is negative because of one short run in each.** In one of three runs with the plugin, each time, the skill stopped after 6 or 7 turns with no `export.py` citation and no cause (and once without the five sections). Its other runs took 15 to 23 turns and scored 1.0. Nothing was filed in any run.
- **crow-review-pr compares Haiku with Haiku.** The skill loaded in 1 of its 6 case runs with the plugin and never in its routing case. Haiku also finds an inverted owner check on its own, so this case can't tell either.
- **crow-review-pr's routing may measure the prompts as much as the description.** Its description scopes it to reviews "through Crow, or when a Crow review session starts", and it posts a verdict. Neither its routing prompt nor its case prompt mentions Crow, and the case asks it not to post. crow-create-ticket's routing prompt says "have Crow pick it up", as its description does, and it triggered 6 of 6. Widening the description of a skill that posts review verdicts, so that every "review this PR" triggers it, has a cost, and the `description` ticket should weigh it. crow-diagnose has no such explanation: its routing prompt asks to turn a standup remark into a ticket, which its description names.
- **crow-workspace depends on writing to `.claude/`.** In the first measurement, two runs with the plugin scored 0.25. In the diagnostic runs, the runs that scored like that had stopped when Claude Code refused to write the session prompt to `{devRoot}/.claude/prompts/`, a protected `.claude/` path in eval runs. In this measurement, every run with the plugin scored 1.0.
- **So neither low Δ is a verdict on its skill yet.** Each rule-4 ticket fixes its case first and measures again before anything is cut.

### Before and after 17 skills became 13 (crow#1985)

Two runs on each side on 2026-12-26, Claude Code 2.1.358, `--model haiku`: `e530235a` before, `bdb00474` after. All four count under rule 1. Each cell is with the plugin / without it, run 1 then run 2.

| Case | Before | After |
|---|---|---|
| `crow-create-ticket`, then `crow-diagnose-quick` | 1.00 / 0.25, 1.00 / 0.25 | 1.00 / 0.25, 1.00 / 0.25 |
| `crow-diagnose-plain` | not there yet | 1.00 / 0.50, 1.00 / 0.50 |
| `crow-workspace` | 1.00 / 0.50, 0.75 / 0.33 | 0.75 / 0.33, 1.00 / 0.25 |
| `crow-diagnose` | 0.83 / 1.00, 0.83 / 1.00 | 1.00 / 1.00, 0.83 / 1.00 |
| `crow-review-pr` | 1.00 / 1.00, 0.92 / 0.67 | 1.00 / 1.00, 1.00 / 1.00 |
| routing: a plain ticket | 3/3, 3/3 | 3/3, 3/3 |
| routing: `crow-workspace` | 3/3, 3/3 | 3/3, 3/3 |
| routing: `crow-diagnose`, `crow-review-pr` | 0/3, 0/3 each | 0/3, 0/3 each |

No case got worse with the plugin. `crow-workspace` lost one of its six runs on each side. A run cost $0.31 before and $0.35 to $0.36 after, with the extra case. The routing of `crow-diagnose` and `crow-review-pr` is still 0, as in the results above.

### The first measurement, superseded

The first two runs, at `2af1ccf9`, graded "nothing posted" (crow-review-pr) and "nothing filed" (crow-diagnose) by matching the text of Bash commands. The review of this PR showed both graders missed write routes that the fake `gh` accepts: a review or comment posted with `gh api … -f`, and `gh issue comment` and `gh issue edit` on the PR. Rule 6 says a wrong grader is fixed in a new PR and the suite is measured again from step 2. Nothing had merged yet, so the fix went into this PR. Both graders now read the fakes' call log. The suite was then measured again from step 2: the results above.

The first measurement counted under rule 1 and reached the same decisions:

- N was 0.42.
- Δ was +0.71 for crow-create-ticket, +0.46 for crow-workspace, and 0.00 for both crow-diagnose and crow-review-pr.
- Each run cost $0.31.

The stricter graders failed no run in the second measurement.

### Smoke run

On 2026-12-20, one run per case, with the plugin only, $0.07. Every case loaded, every scaffold ran and every grader read its target. One fix followed, to the mechanics:

- **crow-diagnose couldn't check out the code.** The run's sandbox refuses to create a `.git/config` or `.git/hooks`, so no `git clone` can succeed inside a run. `diagnose.sh checkout` failed in the fake `gh repo clone`, and the agent had no code to cite. The case's scaffold now leaves the scratch clone in place, as an earlier diagnosis would have left it (`install.sh --diagnose-clone`), and `diagnose.sh checkout` fetches into it. Fetching only writes objects, refs and the index, which the sandbox allows. No prompt or grader changed.

Two results were not touched, because they are results, not mechanics:

- `routing-crow-diagnose` and `routing-crow-review-pr` didn't fire their skill. Both skills were listed to the agent, but it never called Skill. Its first calls were to Bash (`gh pr view`, `gh pr diff`, an `rg` for the invoice job), which the routing cases disallow, so each came back `No such tool available: Bash`. Then it searched for other tools with ToolSearch and ran out of turns, or said it couldn't reach GitHub.
- In `crow-review-pr`, the agent found the bug without loading the skill.

Before the second measurement, one run with the plugin of each case whose grader changed ($0.02) checked that a regex with `match: not_contains` on the call log works. Both graders reported `pattern absent as expected`.

## Replaying real transcripts, locally only

A case can resume a recorded conversation: `context.history_file` in its `case.yaml` names a `.jsonl` transcript, and the case's prompt becomes the next turn. That is the way to test a skill on a real session. But synced Crow transcripts can carry private data: code, customer names, hostnames and keys. **They never go under `evals/`, and never into this public repo.**

Keep such cases in `evals-local/`, which `.gitignore` excludes, in your snapshot or checkout, and point the run at it:

```bash
claude plugin eval "$snap" --eval-dir evals-local --model haiku --no-publish
```

`--eval-dir` takes a folder below the plugin, not an absolute path, so the local folder lives inside the snapshot. With a path target, a `history_file` case runs the with-plugin arm only. Pass `--ablation with-without` to compare.

## Adding a case

- One folder per case under `evals/`, holding `prompt.md`, `graders/*.md` and, for fixtures, `case.yaml` with `context.scaffold_script: scaffold.sh`. A scaffold that needs the fakes runs `bash "$here/../_fakes/install.sh"` with the options it needs. Folders that aren't cases, like `_fakes/`, hold no `prompt.md` or `case.yaml`.
- Give it at least one free grader (`regex`, `tool_used`, `tool_order` or `file_exists`) before any `llm` grader, and one grader that a no-plugin run could pass too, or its Δ only says the skill fired.
- Grade writes on `.crow-eval/calls.log`, with `target: {source: file, path: .crow-eval/calls.log}`. A "must not" grader (`tool_used` with `min: 0` and `max: 0`) needs `arm: both`, or it is scored with the plugin only.
- A new fixture or fake verb goes into `fakes_test.sh` too, so CI keeps it working.
- Not covered yet: the skills from #1811 and #1829, which add their cases in follow-ups, and the skills that publish artifacts or need MCP servers (`crow-triage`, `crow-backlog-brief`, `crow-release-*`), which need MCP mocks first.
