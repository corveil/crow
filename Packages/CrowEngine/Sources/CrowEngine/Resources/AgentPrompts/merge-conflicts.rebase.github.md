Crow detected merge conflicts on {{pr}} ({{url}}).
Run `gh pr view {{url}} --json state,mergeable,reviews` first: if the PR has merged, or no longer conflicts, report that and stop.
Then `git fetch origin`, and bring in the latest base branch.
With no reviews on the PR, rebase (`git rebase origin/<base>`).
Once anyone has reviewed it, merge instead (`git merge origin/<base>`): a rebase replaces the commits they read, so they can't see what changed since.
Resolve the conflicts in the affected files so that both sides' intent survives, and run the relevant tests.
Push normally after a merge; after a rebase, force-push with `--force-with-lease`.
