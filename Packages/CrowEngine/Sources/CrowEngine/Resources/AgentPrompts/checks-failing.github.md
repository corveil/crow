Crow detected failing CI checks on {{pr}} ({{url}}).{{failing}}
Run `gh pr checks {{url}}` to list the failing checks, then `gh run view --log-failed <run-id>` to read the failure output (while other jobs in the run are still going, that prints nothing: use `gh api repos/{owner}/{repo}/actions/jobs/<job-id>/logs`).
First find out whether this PR caused it.
If nothing is failing on the current head any more, or the PR has merged, report that and stop.
If the cause is outside the PR (the runner, the network, a check that is already red on the base branch), change and push nothing. Re-run it with `gh run rerun <run-id> --failed`, but only if it has run once: when `gh run view <run-id> --json attempt` shows a later attempt, another won't help. Report the cause and who can fix it.
If the PR caused it, start from the branch as it is on the remote (`git pull --rebase`: Crow may have rebased it), identify the root cause, fix it locally, run the failing check and the relevant tests, then commit and push so CI re-runs.
Either way, end your turn then. Don't sleep or poll for the new result: Crow watches the PR's checks and shows the operator when one fails.
