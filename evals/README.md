# Skill evals

`claude plugin eval` cases for the `corveil-stack` skills, each run with and without the plugin to measure what the skill adds. How to run them, what each case checks, the preregistered decision rule and the results: [`docs/skill-evals.md`](../docs/skill-evals.md).

- `<case>/`: `prompt.md`, `graders/`, and for cases with fixtures `case.yaml` and `scaffold.sh`
- `routing/<skill>/`: does a plain request reach the skill
- `canary/`: proves the no-plugin arm can't see Crow
- `_fakes/`: the fake `crow` and `gh`, the `acme/widgets` fixture and `fakes_test.sh` (not a case)
- `run-skills.sh`: runs these cases and keeps the result for the Scorecard ([`docs/merge-numbers.md`](../docs/merge-numbers.md)); `run-simulator.sh` does the same for the merge pipeline simulator, and `keep.sh` is what they share
- `snapshot.sh`: the snapshot of HEAD a run loads as the plugin
- `field/`: a separate suite with its own runner, which replays failures from real sessions: [`docs/field-evals.md`](../docs/field-evals.md)
- `results/`: written by each run, ignored by git

Never commit a transcript, a token or a private repo name here. Cases built from real sessions go in `evals-local/`, which git ignores.
