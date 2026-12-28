# The daily check

`check` with a repo: what merged since the last look, on the same page, every day until the release ships. It is safe to repeat. It never tags and approves nothing, and a day with nothing new costs almost nothing. `V`, `D`, `R` and `T` are as in `SKILL.md`.

## One check

1. **In a shared job** (`echo "${CROW_JOB_STATE_DIR:-}"` prints a path), pull the saved copy first, and settle what it lists as `conflicts` (**Shared job state**).
2. `R current --repo {owner/name}`.
   - **Nothing planned:** this is a new release's first day. Steps 1 to 5 of `SKILL.md` with the guessed version, and stop. After a release ships, the next check lands here by itself: a new version, a new folder and a new page. The old page stays as that release's record.
   - **One planned:** go on with its folder.
   - **One under way:** report where it stands, and carry on with the check for a planned one if there is one.
3. **Read the page back** (step 6 of `SKILL.md`, 1 and 2). A question left yesterday is answered today, also when nothing merged.
4. `R news --dir D`.
   - **`count: 0`:** set `check_note` in `items.json` to "nothing new since {day}".
   - **New changes, and `can_move`:** `crow release plan --release {V} --move`, then `R facts --dir D`. Study only `to_study`. Go over the synthesis for what changed. Note each check again, because the commit moved. `T sources --dir D --path {clone}` for their text, write their cases, and `T card --dir D`. `R add` dates what it adds, so the page marks it **new**.
   - **New changes, and not `can_move`:** don't move it. Say in one line that N changes merged since the operator approved, and that moving the plan ends those approvals. Set the same as `check_note`.
   - **`left` isn't empty:** changes that are no longer on the branch (a force-push). Tell the operator.
5. `R build --dir D`, and publish to the same URL. In a shared job, push the state.
6. **Report in a few lines**: what is new and its risk, what waits on the card, what is on hold. On a quiet day, one line.

## On a schedule

Once a day, before the operator decides whether to release.

**On one machine**, into this Manager:

```bash
crow job add --name "Release check ({name})" --manager "$CROW_SESSION_ID" --daily-at 08:30 --weekdays mon,tue,wed,thu,fri \
  --prompt "/crow-release {owner/name} check"
```

It waits up to 30 minutes for a busy Manager, then skips the day.

**On either of two operators' machines**, in a fresh Manager, with a shared jobs repo set (`crow job shared-repo set`):

```bash
crow job add --name "Release check ({name})" --shared --new-manager --workspace {workspace} --daily-at 08:30 --weekdays mon,tue,wed,thu,fri \
  --prompt "/crow-release {owner/name} check"
```

No one is there to answer a question, so a run decides what it can and leaves the rest for its report. The page belongs to the account that published it first: its owner shares it with the other operator, with edit rights. If that account can publish only to its own artifacts, keep the job on one machine.

A job that still runs an old name (`crow-release-review {slug} check`) works: the old name sends it here.

## Shared job state

A shared job's run has `$CROW_JOB_STATE_DIR`. Crow restores it before the first prompt, and saves it once, when the run's turn ends.

```bash
R state pull --root .claude/release --state-dir "$CROW_JOB_STATE_DIR/release/{repo name}"
R state push --dir D --state-dir "$CROW_JOB_STATE_DIR/release/{repo name}"
```

- **It keeps** the write-ups, the cases, the run's config and the page's URL. What belongs to one machine is left out, and a pull leaves it alone there: the sign-ins, `chrome_session`, `clone`, `env` and the older skill's daily job (`ops.job`). `pull` prints the run folder as `dir`.
- **`pull` merges; it never writes over newer work.** The release's own session works in the same folder, and only a job's run can push, so the copy is often the older one. `kept` names what is newer here, and `updated` what came from the copy. Give the operator the cases in `updated` again on the card (`T card --dir D`).
- **`conflicts`** names what changed both here and in the copy. This machine's text stays, and `D/state/job/conflicts.json` has both (`here`, `saved`). Before you push, read each one, write the right text into the run's file, and take its entry out of that file. `push` lists the ones left as `unsettled`. If you can't tell which is right, leave the entry and say so in the report.
- **Crow's record and its approvals stay on the machine they were made on.** On the other machine, `R current` finds no plan. Plan the same version there at the same commit (`crow release plan --release {V} --commit {sha} --page {url}`), and say in the report that the approvals are given on the card of the machine that ships it. The page and its decisions are the same on both.
- **Push before every turn ends**, also on a quiet day.
- **`push` says the copy was never pulled here:** pull, settle, and push again.
- **`pull` says the run folder can't be compared:** a file there is broken, and nothing was changed. Fix that file, and pull again.
- **`pull` or `push` exits 1 for another reason:** the saved copy is damaged, or this run has ended. Stop, and say so. Never start a new page instead.
- **This account can't open or publish to the page in `artifact-url`:** stop, and never publish a second page. Push, then give the operator the URL and say that its owner must share it with this account, with edit rights.
- Nothing is tagged from a job, and nothing runs against production without an approval on that machine's card.
