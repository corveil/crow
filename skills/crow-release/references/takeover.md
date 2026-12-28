# A release the older skills started

Until crow#2020 there were two skills with a folder and a page each: `crow-release-review` (`.claude/release-review/{slug}`, before the tag) and `crow-release-test` (`.claude/release-test/{slug}`, after it). Nothing of theirs is deleted or changed. What happens to a release under way depends on how far it is:

| The old folder | What you do |
|---|---|
| `release-review/{slug}`, not tagged yet | **Take it over**: plan each repo's release, and bring its write-ups along. |
| `release-review/{slug}`, tagged, with checks left | **Take over the shipped part**, into that version's own folder, and finish the checks there. |
| `release-test/{slug}`, any state | **Finish it where it is**, on its own page. |
| Either one, with nothing left to do | Leave it. It is a record. |

Say in one line which you are doing. `V`, `D`, `R` and `T` are as in `SKILL.md`.

## An old name and its arguments

A job, a note or a habit can still say `crow-release-review …` or `crow-release-test …`. Do what it asked for, here:

| Asked | Do |
|---|---|
| `crow-release-review owner/repo …` | Step 1 of `SKILL.md`, for each repo. `--next owner/repo=VERSION` is the version, `--target` its commit, `--since` where its changes start. `--workspace NAME` means the repos cloned there: confirm the list first. |
| `crow-release-review {slug} check [owner/repo …]` | The daily check (`references/daily.md`) for each repo in `repos` of `.claude/release-review/{slug}/items.json`. A repo that has no plan yet, while its dossier isn't shipped: take it over first. In a shared job's run, look in `$CROW_JOB_STATE_DIR/release-review/{slug}/items.json` first. With neither, `{slug}` is the repo's own name. |
| `crow-release-review {slug}`, or `{slug} verify REPO_ID` | Take that release over, or finish its checks (below). |
| `crow-release-test owner/repo [--tag vX]` | A version that is out already, in **What you were asked**. Without `--tag`, the newest published release. |
| `crow-release-test {slug}` | Finish that pass where it is (below). |
| `crow-release-test {slug} gaps` | Step 1 for the newest release, then `T gaps --dir D --from .claude/release-test/{slug}`. |
| `crow-release-test {slug} ops` | `references/testing.md`, **A daily job from before** |

## Take over a dossier

A dossier could hold several repos. Here each release has a folder and a page of its own, so do this once per repo (`repos[].id` in its `items.json`).

In a shared job's run (`$CROW_JOB_STATE_DIR` is set), first pull `release/{repo name}` (`references/daily.md`): when it holds this release, another run took it over already, so go on with that. If it doesn't, the newest dossier is `$CROW_JOB_STATE_DIR/release-review/{slug}` when that exists. Use it as the `--from` below and for `artifact-url`, only read it, and dump the page into `D/raw` with `--data D/raw`.

1. **Read the old page's db** into the old folder: `ArtifactData` `list` on `decisions`, `checks`, `runbook` and `notes`, with `url` from its `artifact-url` and `out_dir` = `{old}/raw`.
2. **Plan the release**, step 1 of `SKILL.md`. The version is the dossier's `to` once the operator has confirmed it. Pass `--since` when the dossier has one (`since` or `since_sha`) and the repo has no version tags.
3. **Bring the write-ups along:**

   ```bash
   R adopt --from .claude/release-review/{slug} --dir D --repo-id {id}
   ```

   Each change keeps its id. Its test steps become one case, `t-{id}`, in `D/cases/review.json`, and what had already run is in `D/auto/review.json`. It only reads the old folder.
4. **Bring over what it printed:**
   - `decisions`: each **Hold** and **Question** goes on the record, in the operator's words: `crow release hold --release {V} --change {id} --reason "On the old page: {note}"`, or `crow release ask … --question`. Skip one whose `done` is true and whose `result` settled it. An **OK to ship** needs nothing: what isn't on hold ships with the tag. Never copy a decision into the new page's db. The operator ends these on the card.
   - `baselines`: one with `taken` is noted as `taken` with its number, the others as `missing`.
   - `steps_left`: a step of the old runbook that nobody ticked. A command that tags is Crow's now, so drop it. A check goes on the record as a check, a read as a read, and something a person must do as a question.
5. `R facts --dir D`: study `to_study`, what merged since the dossier's last look. Look at `gone` too.
6. Go on from step 3 of `SKILL.md`. Publish a **new** page. The old one stays as it is: put its link in the report, and say that it is no longer read.

**A daily job** on the old name keeps working. Once every repo of the dossier has been taken over, replace it with one job per repo (`references/daily.md`), and tell the operator which you removed.

## Finish the checks of a release that shipped

Changes the old page shows under **Shipped, still being verified**. `D` is that version's own folder:

```bash
R facts --dir D --release {V}      # or, with no record in Crow: --repo {owner/name} --version {version}
R adopt --from .claude/release-review/{slug} --dir D --repo-id {id} --shipped {version}
```

When Crow has no record of it, **A release Crow doesn't know** in `SKILL.md` applies: its checks need one approval list in chat. Then publish the page and run what is left.

## Finish a test pass where it is

The cases, the results and the note format are the same, so `T` works on the old folder as it is. With `D` = `.claude/release-test/{slug}`:

1. Dump `results` from the page in `D/artifact-url` (or `plan_url` in `release.json`) into `D/dbdump`, then `T tally --dir D`.
2. `D/approvals.md` still counts for what it names. When the release has a record in Crow and approvals are on, the card counts instead: `R facts --dir D --release {V}`, then `T card --dir D`.
3. Go on with step 8 of `SKILL.md`. `R build --dir D` writes `D/page.html` in the new layout. Publish it to the **same URL**: the results are keyed by case id, and stay. Its capabilities change: pass `{"db": {}, "user": {"scopes": ["profile"]}}` that one time. If the artifact's file was named `test-plan.html`, pass `url` all the same.
4. **Paths into the old skill.** `D/profile.md`, `D/chrome/brief.md` and the scripts you wrote there can name `.claude/skills/crow-release-test/…`. That folder is gone: the same file is in `.claude/skills/crow-release/…`, and `release-test.sh` is `tests.sh` now. Put the new path in a script before you run it. `ops-run` and `ops-baseline` find a runner saved with the old path by themselves.
5. **Its daily job** runs `crow-release-test {slug} ops`. The old name sends it here, and it finds its folder. Crow removes the job once it keeps the clock itself, or `T ops-left` finds nothing left to run. Never move or delete the folder while a check is left: Crow takes that as the end of the job.

A carry-over of an old pass: `T gaps --dir D --from .claude/release-test/{slug}` with `D` the new release's folder.
