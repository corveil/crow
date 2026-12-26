Crow detected merge conflicts on {{pr}} ({{url}}).
Run `glab mr view {{url}} --comments` first: if the MR has merged, or no longer conflicts, report that and stop.
Then `git fetch origin`, and bring in the latest target branch.
With no review on the MR, rebase (`git rebase origin/<target>`, or `glab mr rebase`).
Once anyone has reviewed it, merge instead (`git merge origin/<target>`): a rebase replaces the commits they read, so they can't see what changed since.
Resolve the conflicts in the affected files so that both sides' intent survives, and run the relevant tests.
Push normally after a merge; after a rebase, force-push with `--force-with-lease`.
