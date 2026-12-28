Crow detected failing CI checks on {{pr}} ({{url}}).{{failing}}
Run `glab ci view` / `glab ci trace` on the failing pipeline to read the logs.
First find out whether this MR caused it.
If nothing is failing on the current head any more, or the MR has merged, report that and stop.
If the cause is outside the MR (the runner, the network, a job that is already red on the target branch), change and push nothing. Re-run it with `glab ci retry <job-id>`, but only if it has run once: when the pipeline already shows a retry of that job, another won't help. Report the cause and who can fix it.
If the MR caused it, start from the branch as it is on the remote (`git pull --rebase`: Crow may have rebased it), identify the root cause, fix it locally, run the failing check and the relevant tests, then commit and push so CI re-runs.
Either way, end your turn then. Don't sleep or poll for the new result: Crow watches the MR's checks and shows the operator when one fails.
