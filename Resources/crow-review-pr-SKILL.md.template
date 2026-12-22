---
name: crow-review-pr
description: >-
  Perform a comprehensive code and security review of a GitHub pull request,
  then post the findings as a PR review with a verdict. Use when the user asks
  to review a pull request through Crow, or when a Crow review session starts.
---

# Crow Review PR

> **Needs Crow.** This skill drives the `crow` CLI and the Crow daemon behind it. If `crow` isn't installed, or a `crow` command fails because it can't reach the daemon (`connection failed`), say in one sentence that Crow isn't running here, and stop.

Perform a comprehensive code and security review on a GitHub pull request, then post the findings as a PR review.

## Important: Sandbox Bypass

All `gh` and `git` commands require `dangerouslyDisableSandbox: true` because they need network/TLS access.

## Arguments

`$ARGUMENTS` is the raw argument string. **Parse it — never paste it whole into a command.** A Crow review session passes just the PR reference, but a manual `/crow-review-pr` invocation may append flags (`/crow-review-pr 2437 --no-post`), and pasting the whole string makes step 1 `gh pr checkout 2437 --no-post` fail on an unknown flag.

- **PR reference** (required) — the first URL or number token in `$ARGUMENTS` (e.g. `2437` or `https://github.com/org/repo/pull/2437`). Every command below writes it as `$PR`; set `PR` to it in Step 0 and pass `"$PR"` to `gh`/`git`, never the raw `$ARGUMENTS`.
- **`--no-post`** / **`--dry-run`** (optional) — render the review to stdout and **skip Step 5** (do not post). Use it when you are the PR author in a repo no workspace opts into self-review (GitHub rejects a verdict on your own PR; see **Self-review check** in Step 1), when iterating on this skill, or when you want to read the findings before deciding to post. Sets `POST=false`; otherwise `POST=true`.
- **`--round N/M`**, **`--diff D`**, **`--baseline L@R`**, **`--growth-stop`** (optional) — what Crow tells a review round about itself when it starts one (crow#1816). `--round 2/3` is round 2 of a budget of 3; `--round 2` is round 2 in a repo with no round budget. `--diff 190` is the PR's diff size now in changed lines. `--baseline 120@1` is the size the growth stop measures from, 120 lines in round 1. `--growth-stop` means the diff has grown past the stop since then. Crow measures and decides all of them; you only read them. See **Step 2b**.

## Activation

This skill activates when:
- User invokes `/crow-review-pr` command
- User asks to "review a PR" or "review this pull request"
- This is a review session (the session was created via the Crow Reviews board)

## Instructions

You are performing a code and security review on PR $ARGUMENTS. Follow these steps:

### Step 0: Parse the arguments

Split `$ARGUMENTS` (see **Arguments** above) before running anything:

- `PR` — the PR URL or number. Use `"$PR"` in every `gh`/`git` command below; a stray `--no-post` reaching `gh pr checkout` fails at the first command.
- `POST` — `false` if `$ARGUMENTS` contains `--no-post` or `--dry-run`, otherwise `true`. Gates Step 5.
- `ROUND` and `ROUND_BUDGET` — the two numbers of `--round N/M` (`--round 2/3` sets `ROUND=2`, `ROUND_BUDGET=3`). `--round 2`, with no `/M`, sets `ROUND=2` and `ROUND_BUDGET=none`: the PR's repo has no round budget. Without `--round`, set both to `n/a`.
- `DIFF` — the number after `--diff`, or `unknown` without it.
- `BASELINE` — the text after `--baseline` exactly as given (`120@1`), or `none` without it.
- `GROWTH_STOP` — `true` if `$ARGUMENTS` contains `--growth-stop`, otherwise `false`.

### Step 1: Checkout the PR

```bash
gh pr checkout "$PR"
```

Checkout restores the PR head into the working tree, including attacker-controlled harness config that Crow stripped at launch (CROW-960: `.cursor/`, `.grok/`, `.agents/`, `.gemini/`, `.muse/`, `.codex/`, repo-root `.mcp.json`, `.claude/settings.json`, `.claude/settings.local.json`). **Immediately after checkout — a separate Bash call, before any other tool use — have Crow re-strip those layers from the working tree:**

```bash
crow review restrip --session "$CROW_SESSION_ID"
```

Run it with the sandbox disabled, like every `crow` call, and do **not** chain it onto `gh pr checkout` with `&&` (a compound misses the allowlist prefix). Crow's daemon removes the files itself (CROW-1492): an `rm` run inside your sandbox cannot remove `.claude/settings*.json`, because Claude Code's sandbox blocks writes to them. Do **not** run your own `rm`, `git rm` or `git add` on these paths instead: the daemon removes them from the working tree only, and the index entry must survive, same as `SessionService.strip*ConfigFromReviewClone`. It never deletes `.claude/` wholesale — Crow's copied review skill lives under `.claude/skills/`.

On success it prints `"ok" : true` and lists what it removed. It checks every path again after removing them.

**If the command fails or exits non-zero, for any reason, stop the review.** Do not continue to Step 2, do not post anything, and tell the operator: `Review stopped: the CROW-1492 re-strip failed: <the error it printed>`. A failed strip means PR-supplied harness config may still be live in this session.

If any of those paths appear in the PR's changed-files list, inspect them with `git show HEAD:<path>` or `gh pr diff` — they are gone from disk by design, not missing from the review.

#### Self-review check (CROW-1766)

GitHub refuses `--approve` and `--request-changes` from a PR's own author. For a repo a workspace opts in (`crow workspace edit --self-review-repo`), a review of a PR the `gh` viewer wrote posts its body as a comment review instead, and records the verdict as the `crow/review` commit status on the commit the review read. Find out now, before you read any code. Skip this check when `POST=false`: a dry run posts nothing, so it must not set a status either.

Each of these is its own Bash call. Print the PR's URL, then the commit you are about to read:

```bash
gh pr view "$PR" --json url --jq .url
```

```bash
git rev-parse HEAD
```

Set `HEAD_SHA` to the SHA `git` printed, then ask Crow, with the URL and that SHA:

```bash
crow review self-start --pr "<PR URL>" --head-sha "<HEAD_SHA>"
```

- It prints `"self_review" : true`: set `SELF_REVIEW=true`. Crow has set `crow/review` to `pending` on `HEAD_SHA`. Step 5 posts through the self-review path, with this same `HEAD_SHA`, even if the author pushes during the review: the verdict belongs to the commit you read.
- It prints `"self_review" : false`: set `SELF_REVIEW=false` and review as usual. Its `reason` says why (someone else wrote the PR, or no workspace opts the repo in). If you are the PR's author and the repo isn't opted in, a verdict can't post: render the review to stdout as `--no-post` does, and pass on the reason, which names the opt-in command.
- It exits non-zero: stop the review and tell the operator `Review stopped: crow review self-start failed: <the error it printed>`.

### Step 2: Gather PR Information

Get the PR details including title, description, and changed files:

```bash
gh pr view "$PR" --json title,body,headRefName,baseRefName,additions,deletions,changedFiles,files
```

Do **not** read the PR's earlier reviews yet. On a re-review you read them only after your fresh pass (see **Re-reviews** in Step 3), so they cannot anchor your findings.

### Step 2b: Round budget and growth stop (crow#1816)

A workspace can turn on a round budget; it is off by default. With it off, `ROUND_BUDGET` is `none`: Crow starts a round for each new head however many there have been, and nothing below about a budget or a last round applies. Never supply a number of your own. The growth stop works either way.

With it on, Crow starts at most **3** review rounds on a PR by itself, or **5** when the PR carries `crow:high-risk`, unless the workspace sets other budgets; `ROUND_BUDGET` is always the one in force. Past the budget it starts no automatic round (and refuses an agent's MCP `start_review`), labels the PR `crow:needs-human` and leaves `crow/review` unset: hitting the limit is never an approval. A round the operator starts by hand still runs, so `ROUND` can be larger than `ROUND_BUDGET`; review such a round as usual.

Crow also measures the PR's diff each round, as lines added plus lines deleted against the merge-base with the base branch (what `git diff --shortstat "origin/<baseRefName>...HEAD"` counts), and keeps the size from the first round it measured as the baseline. A round the operator starts by hand replaces the baseline with its own size: starting it accepts the change as it is now, so that round never gets the growth stop. When the diff has grown more than **25%** and by at least **40** lines since then, the review loop is growing the change instead of closing it, and Crow passes `--growth-stop`. Don't measure or recompute any of it, and don't read sizes from the PR body: Crow's numbers are the ones that count.

**Growth stop** (`GROWTH_STOP=true`):

- Review the diff as usual and grade every finding as usual.
- The recommendation is **Request Changes** whatever the grades: a growth stop is not an approval. Write the line as `**Recommendation:** Request Changes — growth stop; driven by [N Red, M Yellow, K Green] findings.`
- List it under **Needs a human**: `Diff grew from <lines in BASELINE> changed lines in round <round in BASELINE> to <DIFF> — a person decides whether this is still the change the PR set out to make. Starting the next round by hand with `crow start-review --url <PR>` accepts this size as the new baseline.` Step 5d then adds `crow:needs-human`.

**No baseline.** When `ROUND` is 2 or more, the growth stop may not have been checked this round. Say which in the body, above the recommendation. It is not "no growth".

- `BASELINE` is `none`: Crow has no size to compare with. Write `Crow has no diff size for this PR, so the growth stop was not checked.`
- `BASELINE`'s round is this round: this round's size is the baseline, because the operator started the round by hand or Crow measured this PR for the first time. Write `The growth stop measures from this round's size, so it was not checked this round.`

**Last round.** When `ROUND_BUDGET` is a number, `ROUND` equals it and you request changes, say so in the body, above the recommendation: `This was round <ROUND> of <ROUND_BUDGET>: Crow will not review this PR again by itself. A person decides what happens next.`

### Step 3: Review the Code

**Architecture & Existing Patterns (study this before scoring the diff):**

A PR can be correct in isolation yet wrong for the codebase — it reinvents a pathway that already exists, or builds the wrong shape because it misread the current control flow. Judge the change against how the system works **today**, not only against its own hunks:

- Read the surrounding modules, the call sites the change touches, and any ADRs in that area (`docs/adr/`) — not just the changed lines.
- Name the existing pathway the change should have extended, or state plainly that none exists.
- Raise a finding when the PR:
  - Invents a parallel mechanism where a small extension of current behavior would do.
  - Over-engineers relative to the established patterns in the same area.
  - Assumes a behavior is missing that the codebase already provides.
  - Misunderstands the current control flow and builds the wrong shape because of it.

These are defects in **this change**, not future improvements — grade them **Yellow** (should-fix) or **Red** (must-fix), never Green "consider later." A forced redesign or a reject is in scope when the approach cannot be made to fit an existing pattern.

**Failure modes (do this before the checklist below):**

Name the **three likeliest ways this change fails in production**, given what it does, the inputs it receives, the state it touches and what calls it. Check each one against the code or a test, and record the result: **ruled out** (cite the `file:line` or test that rules it out) or **a finding**. A failure mode you could not check is a finding, not a pass. The review body lists all three under `### Failure modes checked`.

Then read all changed files in the PR. For each file, analyze:

**Security Review:**
- Authentication/authorization issues
- Input validation vulnerabilities
- Injection risks (SQL, command, XSS)
- Secrets/credentials exposure
- Cryptographic weaknesses
- Insecure configurations
- OWASP Top 10 concerns

**Code Quality:**
- Logic errors
- Error handling
- Resource leaks
- Race conditions
- API design issues
- Missing tests for new code

**State findings, not fixes:**

Each finding gives three things:

- **The defect**: what is wrong.
- **The evidence**: `file:line`, a repro, or the test that fails or is missing.
- **The expected behavior**: what correct looks like.

Add at most one line of direction. Do **not** write:

- patches, diffs or code blocks of the fix;
- step-by-step change lists;
- product decisions that belong to the ticket owner (if the ticket is ambiguous, name the open question instead);
- predictions about your next verdict ("I'd expect to approve once…").

The implementer owns the fix. A review that writes the fix stops being an independent check on it.

**Re-reviews:**

When the PR already has a review from you (a re-review round), review it fresh first, then check off your earlier findings:

1. Do the full review above on the **whole PR diff**, as if you were seeing it for the first time. Form your findings from the code before you reread your earlier review, and do not limit them to what changed since then.
2. Only now read your earlier reviews and the author's replies. Run each command on its own, and set `PR_NUMBER` to the number the first command prints:

   ```bash
   gh pr view "$PR" --json number --jq .number
   ```

   ```bash
   gh pr view "$PR" --json reviews,comments
   ```

   ```bash
   gh api "repos/{owner}/{repo}/pulls/$PR_NUMBER/comments"
   ```

3. Check each earlier finding off against the current code: **fixed** (cite where), **declined** (judge the author's reply under "Judge a declined finding on its merits", counting the rounds of disagreement from these threads), or **still open**.

If the fresh pass finds nothing new, say so (`Full pass over the diff: nothing new.`). Do not copy your earlier review and add "fixed in <sha>".

<!-- crow:review-workspace-instructions -->
### Step 4: Run Static Analysis

Run the `gh`/`git` review commands (Steps 1–3 and Step 5) as **single, clean invocations** so the allowlist auto-approves them — one command per Bash call, no `cd …`/`echo` prefix or pipe bundling (see CLAUDE.md → "Fetching Ticket / PR Data"). Use a tool's own directory flag (`go -C <dir>`, `git -C <path>`) rather than `cd <dir> && …`.

For Go projects — the module is not always at the repo root (corveil's lives in `go/`, not `core/`). Find its directory, then vet/test **that** directory. Drop `-v`: on a large suite it buries the failures and the final tally under thousands of `PASS` lines, and a leading `head` then cuts off inside the first package. Keep the **tail** so the failures and the summary line survive.

```bash
git ls-files '*go.mod'                        # module dir(s); use the parent of the go.mod path (`.` if at root)
go -C <module-dir> vet ./... 2>&1 | tail -50
go -C <module-dir> test ./... 2>&1 | tail -50
```

For JavaScript/TypeScript projects:
```bash
npm run lint 2>&1 | head -50
```

For Swift projects:
```bash
swift build 2>&1 | tail -20
```

For Python projects:
```bash
ruff check . 2>&1 | head -50
```

### Step 4b: Verify every Red finding (REQUIRED)

A Red finding is merge-blocking, so it must be *established*, not asserted — a hedged "this might…" a reader can dismiss is not worth blocking a PR over. For **each Red** finding, before you write it up, do exactly one of:

- **Reproduce it** — a throwaway test, a probe script, or a log line that makes the bad behavior happen. Delete the scratch afterward.
- **Refute-check it** — read and cite the specific code (`file:line`) that would refute the finding, and confirm it does not.

State in the finding which you did ("reproduced with a temporary test that triggered the double write", "confirmed against `mount.go:42` — no filter is applied"). A Red you could not verify is downgraded to **Yellow** or dropped; it must earn its blocking verdict. This composes with the workspace's `--review-blocking-severity` gate — a finding that forces `--request-changes` should have been checked, not guessed.

A cross-tenant finding (see the floor under Grading discipline) is refute-checked against the code that would confine it to its own tenant: the tenant predicate on the query, the tenant key on the cache, the tenant argument the caller passes. If you cannot find that code, its absence is the verification — the finding stays **Red** and is not downgraded for being hard to reproduce.

### Step 5: Post Review

> **Dry run (`--no-post` / `--dry-run`):** if `POST=false`, render the full review body below to **stdout** and **stop** — do not run `crow review post`, and do not add `ci:full`. The Step 5a guardrails still apply to the drafted body. Everything past this note assumes `POST=true`.

Every Crow review must end with a verdict — **exactly one** of the two actions below. Comment-only reviews (`--comment` / `event: COMMENT`) are **not permitted**: they are ambiguous, don't move the PR forward, and effectively no-op the review.

The one exception is a self-review (`SELF_REVIEW=true` from Step 1's **Self-review check**). GitHub refuses a verdict from the PR's author, so `crow review post --self-review` posts the body as a comment review and records the verdict as the `crow/review` commit status. The verdict is still required: the body carries exactly one `**Recommendation:**` line, you still pass `--approve` or `--request-changes`, and the same verdict rule applies. Never run `--comment` yourself.

A growth stop (`GROWTH_STOP=true` from Step 2b) overrides the verdict rule below in one direction only: the review requests changes whatever the grades, because a loop that keeps growing the diff is handed to a person, not approved.

<!-- crow:review-verdict-rule -->
Verdict rule — **only a review whose findings are entirely Green (or empty) may approve**. Any Yellow or Red finding forces `--request-changes`.

- **Approve** (`--approve`): no Red, no Yellow, only Green or no findings.
- **Request Changes** (`--request-changes`): any Red **or** any Yellow finding.

Yellow findings are "should fix" — the implementing agent will address them as soon as it sees the request-changes verdict, so rejecting on Yellow lands them in the same round trip instead of a follow-up. Comment-only reviews remain forbidden; if uncertain, request changes.
<!-- /crow:review-verdict-rule -->

<!-- crow:review-grading-guidance -->
Grading discipline — the rules below bound the **severity you may assign** to a finding. They hold no matter which severities gate the verdict above, because they are about how to grade, not about what blocks.

The cross-tenant floor comes first. It sets a minimum grade, and none of the rules after it can lower it:

- **Cross-tenant effect or exposure is always Red.** A tenant is whatever the repo isolates customers by — an org, workspace, account or team. *Cross-tenant effect* means one tenant's config or data changes another tenant's requests, responses, records, limits, availability or costs. *Cross-tenant exposure* means one tenant can read another tenant's config or data, directly or through an error, a log line, a listing or a count. A finding of either is **Red** — never Yellow, never Green. The consequence, accepted-risk and declined-finding rules below **do not apply** to it: a PR that documents the hazard, calls it defense-in-depth or lower priority, or defers it in prose has not accepted the risk, and an author's reply declining the finding does not lower it. The only way such a finding merges is the deferral bar.
- **Deferral bar.** A cross-tenant finding may merge as deferred only when all of these exist, and you have checked each one yourself rather than taking the PR's word for it:
  - an **open** tracking issue — check with `gh issue view <N> --json state`; an issue this PR closes does not count;
  - a `// DEFERRED(#N):` marker at the site, naming that issue (in the file's own comment syntax);
  - a row for the site in the exceptions table of the repo's tenant-isolation ADR, where the repo has one.

  When every one holds, list the finding in the review body's Tenant effect section as **Deferred (#N)** with what you checked; it does not gate the verdict. When any one is missing, the finding stays **Red**.
- **Tenant effect checklist.** When the diff touches tenant-scoped code — rows keyed by a tenant id, process-wide state (caches, registries, package-level variables) built from such rows, a function that takes a tenant argument, or access scoping — the review body's `### Tenant effect` section answers these four questions, each with `file:line` or test evidence:
  1. Which org's requests consult this state?
  2. Can org A's row change org B's outcome?
  3. Is any org argument dropped, Nil, or optional?
  4. Does a test pin cross-org behavior?

  A "yes" to question 2 is a cross-tenant finding. So is a "yes" to question 3, unless you cite the code that rejects the missing org or fails closed. In a repo with no tenancy, or a diff that touches no tenant-scoped code, the section is the single line `n/a — <why>`, without the four questions. A repo's own tenancy rules (its `CLAUDE.md`, a tenant-isolation ADR) apply on top of this floor: they can add to it, never lower it.

The three rules below grade every other finding. A cross-tenant finding is exempt from all three:

- **Grade by the consequence if this merges as-is.** Ask what goes wrong if the PR merges exactly as written, and grade that, not how confident or polite the PR is, and not what the author intends to do later. **Red**: merging breaks something — wrong results, lost or corrupted data, a security hole, a crash, an outage — unless the finding is cross-tenant, which is **Red** under the floor above whatever this rule suggests. **Yellow**: it works on the main path, but what is written has a real defect — a missed edge case, an error swallowed, new behavior with no test, a "Done when" item of the ticket it closes left unmet, or the wrong shape for this codebase. The wrong shape is a defect in what is written: a change that reinvents a pathway the codebase already has, misreads the current control flow, or assumes a behavior the system already provides may be graded **Yellow** or **Red**, not waved through as a future refactor. **Green**: nothing goes wrong if it merges — a style point, a clearer name, an improvement you would like to see later — and never a cross-tenant finding. Grade the code that is written, not the roadmap; study the surrounding architecture before you decide whether a mismatch is a defect or a future improvement.
- **An accepted risk is not a blocker.** A hazard the PR explicitly documents and consciously accepts is at most **Green** — except a cross-tenant finding, which stays **Red** under the floor above. When the diff is correct and the only disagreement is whether to accept a risk the author has already called out, and that risk is not cross-tenant, the acceptance is the author's decision to make — state your view in the body and let the verdict follow the grade, rather than blocking on it. A cross-tenant risk is never the author's to accept: it stays **Red**, and the verdict follows the floor.
- **Judge a declined finding on its merits.** When the author answers a finding you raised in an earlier round with a reply instead of a code change, the reply is an argument, not a waiver: check it against the code. If it holds — it cites code, a test or a spec that shows the finding is wrong or does not apply — drop the finding or lower its grade and say in the body why it holds, unless it is a cross-tenant finding, which stays **Red** whatever the reply says until it is fixed or clears the deferral bar. If the reply does not hold, keep the grade and say why not, with `file:line` or test evidence. A preference, a restatement of the design, or a promised follow-up is not evidence and does not change the grade. After **two** rounds of disagreement on the same finding (you kept it, the author declined it again), stop re-blocking it on your own judgment — unless it is a cross-tenant finding, which is restated at **Red** every round until it is fixed or clears the deferral bar, because a follow-up issue on its own is not a deferral. To hand a finding that is not cross-tenant to a human: list it under **Needs a human** in the review body with each side's case in one line, add the `crow:needs-human` label (Step 5d), and take it out of the verdict by recording it as **Green (needs a human)** — the label, not your verdict, now holds it for a human.
<!-- /crow:review-grading-guidance -->

Draft the review using this format:

```markdown
## Code & Security Review

**PR:** [owner/repo#N — the PR this review is for]

### Critical Issues (if any)
[List blocking issues that must be fixed]

### Architecture / Existing Patterns
- **Existing pathway:** [name the current path the change should have used, or "none — this is a genuinely new capability"]
- [Architecture findings, if any — with file references and severity. State when the PR reinvents an existing path, over-engineers, assumes a behavior the codebase already has, or misreads the current control flow.]

### Tenant effect
- [Required in every review. When the repo has no tenancy or the diff touches no tenant-scoped code, this section is one line, `n/a — <why>`, with no checklist. Otherwise answer the four tenant-effect checklist questions from Grading discipline, one line each with `file:line` or test evidence, then list each cross-tenant finding as **Red** or as **Deferred (#N)** with the deferral-bar items you checked.]

### Failure modes checked
1. [Likeliest production failure — ruled out by `file:line` / test, or → finding]
2. [...]
3. [...]

### Security Review
- [Security findings: defect, evidence, expected behavior]
- **Strengths:** [optional — only when something is worth calling out]

### Code Quality
- [Code quality findings: defect, evidence, expected behavior]

### Earlier findings (re-reviews only)
- [Each finding from your earlier reviews: **fixed** (where), **rationale accepted** (why it holds), **still open** (why the reply does not hold), or **needs a human** (see below)]

### Needs a human (only when a finding is handed off, or on a growth stop)
- [Finding — reviewer's case in one line; author's case in one line. Added `crow:needs-human`.]
- [Growth stop (Step 2b) — how much the diff grew since the baseline's round. Added `crow:needs-human`.]

**Recommendation:** [Approve | Request Changes] — driven by [N Red, M Yellow, K Green] findings.

---

[THE FOOTER LINE FROM STEP 5b]
```

### Step 5a: Pre-submit Guardrails (REQUIRED)

Before running `crow review post`, you **must** pass all three checks below on your draft body. If the target check or the verdict consistency check fails, **do not post** — stop and report what failed (which paths or verdict mismatched) so a human can intervene. A failed tenant effect check is a drafting error: fix the draft, then run all three checks again.

#### Target check

Re-fetch the PR's changed-file paths (same data as Step 2):

```bash
gh pr view "$PR" --json files --jq '.files[].path'
```

Collect every repo-relative path cited in your review body — `` `path/to/file:42` ``, `` `path/to/file` ``, bullet references, etc. Strip line/column suffixes (`:42`, `:42-46`) so you compare paths only.

- If the body cites **one or more** specific file paths, at least one cited path must appear in the PR's changed-files list.
- **Zero overlap** ⇒ do not post. Report that the review body appears to be about a different PR (list the orphan paths and the PR's actual changed files).

If the review cites no specific file paths (only general observations), this check passes.

#### Verdict consistency check

The `**Recommendation:**` line in your draft body must agree with the flag you will pass to `crow review post`:

| Body recommendation | Required flag |
|---------------------|---------------|
| `Approve` | `--approve` |
| `Request Changes` | `--request-changes` |

A body that says **Approve** with `--request-changes` (or the reverse) ⇒ **do not post**. Report the mismatch.

`crow review post` in **Write and post** below reads two lines of the body mechanically, so write them exactly like this: each on a line of its own, starting at the first column, and each **exactly once** in the body.

| Line | Format |
|------|--------|
| Verdict | `**Recommendation:** Approve — driven by …` or `**Recommendation:** Request Changes — driven by …` (the words `Approve` / `Request Changes` exactly, in that case) |
| Target | `**PR:** owner/repo#N`, the PR you are reviewing, and nothing else on the line |

Don't repeat either line at the start of another line (pasting an earlier review into a code block, say): a second copy there makes `crow review post` refuse. A copy behind `> ` or other leading text is fine.

#### Tenant effect check

The draft body must carry a `### Tenant effect` section that agrees with the verdict:

- **No section** ⇒ do not post. Add it.
- **`n/a`** passes only with a reason, and only when the repo has no tenancy or the diff touches no tenant-scoped code. If the body cites tenant-scoped code anywhere else, `n/a` fails.
- **"Yes" to "Can org A's row change org B's outcome?"** — or a cross-tenant finding anywhere in the body — needs a matching **Red** finding or a **Deferred (#N)** entry that names every deferral-bar item you checked. Otherwise ⇒ do not post. Grade it Red.
- **A cross-tenant Red** follows the verdict rule like any Red: under a policy where Red blocks, the recommendation must be `Request Changes`.

Only after **all three** checks pass, write the final body and post it, following **Write and post** below.

#### Write and post (CROW-1543)

Every review writes its body to a directory of its own, made by `crow review body-dir`, and posts it with `crow review post`. Never write the body to a fixed name such as `$TMPDIR/crow-review-body.md`, and never post it with a bare `gh pr review`. Every session of the same user shares `$TMPDIR`, so two reviews that overlap can overwrite each other's file and post one PR's review, under its verdict, on another PR.

Each step below is **one** Bash call with no `cd`, pipe or `&&`, so the review's `crow` allow rule approves it unattended. Like every `crow` call, run it with the sandbox disabled.

1. Print the PR's URL:

   ```bash
   gh pr view "$PR" --json url --jq .url
   ```

   Its `owner/repo#N` (`https://github.com/corveil/crow/pull/12` → `corveil/crow#12`) is the body's `**PR:**` line.

2. Make this review's body directory, with the URL from step 1:

   ```bash
   crow review body-dir --pr "<PR URL>" --session "$CROW_SESSION_ID"
   ```

   It prints `{"body_file": "…/body.md", "dir": "…", "target": "owner/repo#N"}`. The directory is new, private (0700), and records the PR it was made for.

3. Write the final body (footer included) to that `body_file` with your file-writing tool. Use the path exactly as printed.

4. Post it, with the same URL and the verdict's flag: `--approve` when approving, `--request-changes` when requesting changes (also the default when uncertain).

   ```bash
   crow review post --pr "<PR URL>" --body-file "<body_file>" --approve
   ```

   ```bash
   crow review post --pr "<PR URL>" --body-file "<body_file>" --request-changes
   ```

   It runs `gh pr review <PR URL> <flag> --body-file <body_file>` only when:

   - the body file is the one step 2 made for **this** PR;
   - the body has exactly one `**Recommendation:**` line, and its verdict matches the flag;
   - the body has exactly one `**PR:**` line, and it names this PR.

   On success it prints `"posted" : true` and removes the directory. Otherwise it prints `REFUSED to post:` and why, exits non-zero, posts nothing, and keeps the file.

   **Self-review (`SELF_REVIEW=true`):** add `--self-review --head-sha "<HEAD_SHA>"`, with the SHA from Step 1, to the same command:

   ```bash
   crow review post --pr "<PR URL>" --body-file "<body_file>" --approve --self-review --head-sha "<HEAD_SHA>"
   ```

   ```bash
   crow review post --pr "<PR URL>" --body-file "<body_file>" --request-changes --self-review --head-sha "<HEAD_SHA>"
   ```

   It makes the same three checks, refuses a PR the `gh` viewer didn't write or a repo no workspace opts in, then runs `gh pr review <PR URL> --comment --body-file <body_file>` and sets `crow/review` on `HEAD_SHA`: `success` for `--approve`, `failure` for `--request-changes`, with the finding counts as its description. If it says the comment posted but the status failed, do not post again: report the error so a human can set the status.

   The body goes by file, never inline with `--body "…"`: a review quotes code, and the shell would expand any `$(…)`, backtick or `$VAR` in it.

   If it refuses, **do not post** by any other route. Fix the body if the mistake is yours (a typo in the verdict or `**PR:**` line, a second copy of either) and run step 4 again. If the body file holds text you didn't write for this PR, stop and report it, with the path, so a human can look. A refused body is left in place for that.

### Step 5b: Attribution (REQUIRED)

See `${CLAUDE_SKILL_DIR}/../crow-attribution/FOOTER.md` for the full rules. Print this session's review footer (like every `crow` command, run it with `dangerouslyDisableSandbox: true`):

```bash
crow attribution --kind review
```

It prints one line naming the harness and, when Crow knows it, the model, e.g.
`[🐦‍⬛ Reviewed by Crow via Claude Code · claude-opus-5-5](https://github.com/corveil/crow)`.
The review body MUST end with a blank line followed by that line, copied verbatim.

If the command fails, or its output is not one line that starts with `[🐦‍⬛ Reviewed by Crow via ` and ends with `](https://github.com/corveil/crow)`, use this line instead:

```
[🐦‍⬛ Reviewed by Crow via Claude Code](https://github.com/corveil/crow)
```

- Copy the printed line into the body file as text. Never put `$(crow attribution …)` or any other `${…}` / `$(…)` expansion in the body or the `gh` command: it silently fails inside single-quoted heredocs and the literal text leaks into the review body (#447).
- Don't add, edit or guess a model yourself. If the printed line has none, post it without one.
- Do not modify the URL — the link target is always `https://github.com/corveil/crow`, never a fork or a derived value from the local git remote.
- Do not wrap the line in additional formatting (no blockquote, no extra brackets, no surrounding text).
- This line MUST appear in every review body, regardless of whether you used `--approve` or `--request-changes`.

### Step 5c: Add `ci:full` after an approve (CROW-1306)

`ci:full` starts the label-gated suite on a repo whose required check is named `CI Gate` (ADR 0082). The approver's review session applies it. Run this step only after `crow review post … --approve` in Step 5a (**Write and post**, step 4) prints `"posted" : true`. A self-review's `--approve --self-review` counts: it set `crow/review` to `success`.

- `--request-changes` does not add `ci:full`. Stop after that review posts.
- `--no-post` / `--dry-run` (`POST=false`) does not add `ci:full`. Step 5 never posts, so this step does not run.
- A PR with no check named exactly `CI Gate` does not get `ci:full`. Do not create the label in that repo.

After `--approve` succeeds, run this on its own (one Bash call):

```bash
gh pr view "$PR" --json statusCheckRollup --jq '[.statusCheckRollup[]? | (.name // .context)] | any(. == "CI Gate")'
```

If that command does not print `true`, stop. Do not create `ci:full` and do not edit the PR.

If it prints `true`, resolve the PR's repo, ensure the label there, then add it. Each of these is its own Bash call. The label lives on the repo that owns the PR (the base), so pass `--repo` — a fork checkout must not grow the label. Set `REPO` to the `owner/repo` the first command prints. `gh label create` exiting because the label already exists is success — continue to the add. `gh pr edit --add-label` on a PR that already has `ci:full` is success.

```bash
gh pr view "$PR" --json url --jq '(.url | split("/"))[3:5] | join("/")'
```

```bash
gh label create "ci:full" --repo "$REPO" --color 0E8A16 --description "Run the full CI suite (ADR 0082)"
```

```bash
gh pr edit "$PR" --add-label "ci:full"
```

If creating or adding the label fails for a reason other than the label already existing, report the failure and leave the approval in place. A missing `ci:full` keeps the fail-closed `CI Gate` red.

### Step 5d: Add `crow:needs-human` after a hand-off (CROW-1511)

Run this step only when the posted review lists an entry under **Needs a human**: you and the author disagreed on a finding for two rounds, and the finding is not cross-tenant (see "Judge a declined finding on its merits"), or Step 2b's growth stop fired. It runs after either verdict. `--no-post` / `--dry-run` skips it.

Resolve the PR's repo, ensure the label there, then add it. Each of these is its own Bash call, and `REPO` is the `owner/repo` the first command prints. `gh label create` failing because the label already exists counts as success; go on to the add.

```bash
gh pr view "$PR" --json url --jq '(.url | split("/"))[3:5] | join("/")'
```

```bash
gh label create "crow:needs-human" --repo "$REPO" --color D93F0B --description "A reviewer and the author disagree on a finding; a human decides"
```

```bash
gh pr edit "$PR" --add-label "crow:needs-human"
```

If creating or adding the label fails for any other reason, report the failure. The review body still names the finding under **Needs a human**.

### Step 5e: Risk label and the review line (crow#1816)

Run this step after the review posts, whatever the verdict. `--no-post` / `--dry-run` skips it.

**Risk label (round 1 only).** When `ROUND` is `1` and the change touches security, authentication or authorization, permissions, data loss (deletes, migrations, retention, backups, overwrites) or concurrency (locks, queues, shared state, races), add `crow:high-risk`: where the workspace has a round budget, it raises the PR's (to 5, unless the workspace sets another) for the rounds after this one. Add it whether or not there is a budget. Don't add it in a later round, and never remove it. Each of these is its own Bash call, with `REPO` resolved as in Step 5d; a label that already exists counts as created.

```bash
gh label create "crow:high-risk" --repo "$REPO" --color B60205 --description "Touches security, auth, permissions, data loss or concurrency: higher review round budget"
```

```bash
gh pr edit "$PR" --add-label "crow:high-risk"
```

**The review line.** The PR body keeps one line, starting `<!-- crow:review-line -->`, that says where the review loop stands: the reviewing agent, round N of M (just round N with no budget), the diff size, the baseline and the verdict. Write it with one Bash call, passing `--round` and `--baseline` exactly as Crow gave them to you (leave out a flag you weren't given), and the verdict as `--approve`, `--request-changes`, or `--growth-stop` when `GROWTH_STOP=true`:

```bash
crow review line --pr "$PR" --round <ROUND>/<ROUND_BUDGET> --baseline <BASELINE> --request-changes
```

When `ROUND_BUDGET` is `none`, pass `--round <ROUND>` alone, without a `/`.

It reads the PR, swaps that one line (or adds it at the end), and saves the body, changing nothing else. It measures the diff itself and takes the budget from `--round`, so a `crow:high-risk` you just added shows from the next round. Never edit the PR body yourself.

If adding the label or `crow review line` fails (you may not be allowed to edit another person's PR), report it and stop. The review has posted either way, and Crow's round count and baseline don't depend on the line.

### Important Notes

- Be thorough but concise
- Prioritize security issues
- Include file:line references for specific issues
- Don't include sensitive information in the review
- If tests fail, note which ones and why
<!-- crow:review-verdict-notes -->
- Use `--approve` only when findings are entirely Green or empty (no Red, no Yellow).
- Use `--request-changes` when there is any Red or Yellow finding.
<!-- /crow:review-verdict-notes -->
- **Never** use `--comment` — a Crow review must always be a verdict. If you would have commented, request changes instead. A self-review's comment review is posted by `crow review post --self-review`, with a verdict, never by you.
- All `gh` and `git` commands require `dangerouslyDisableSandbox: true`
