Crow detected merge conflicts on {{pr}} ({{url}}).
If the MR has merged, or no longer conflicts, report that and stop.
Merge the latest target branch into your branch (`git fetch origin && git merge origin/<target>`), resolve the conflicts in the affected files so that both sides' intent survives, commit the merge, run the relevant tests, then push normally with `git push` to update the MR.
Do not rebase or force-push: this workspace doesn't allow rewriting a branch's history.
