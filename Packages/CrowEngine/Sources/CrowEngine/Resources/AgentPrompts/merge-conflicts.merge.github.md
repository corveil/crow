Crow detected merge conflicts on {{pr}} ({{url}}).
If the PR has merged, or no longer conflicts, report that and stop.
Merge the latest base branch into your branch (`git fetch origin && git merge origin/<base>`), resolve the conflicts in the affected files so that both sides' intent survives, commit the merge, run the relevant tests, then push normally with `git push` to update the PR.
Do not rebase or force-push: this workspace doesn't allow rewriting a branch's history.
