Crow detected merge conflicts on {{pr}} ({{url}}).
Run `gh pr view {{url}} --json state,mergeable,reviews` and `git fetch origin` first: if the PR has merged, or `origin/<base>` is already in your branch, report that and stop.
Then see whether the conflict is still there.
Crow may have hit it in a rebase, which can conflict where a merge doesn't, so `MERGEABLE` on GitHub alone doesn't settle it.
Try the rebase on a detached HEAD, which leaves your branch alone: `git checkout --detach && git rebase origin/<base>`, then `git rebase --abort` if it stopped, and `git checkout <branch>`.
Only if that rebase ran clean and GitHub doesn't say `CONFLICTING`, report that the conflict is gone, push nothing, and stop.
Otherwise bring in the base branch.
With no reviews on the PR, rebase (`git rebase origin/<base>`).
Once anyone has reviewed it, merge instead (`git merge origin/<base>`), and push the merge even if it ran clean: a rebase replaces the commits they read, so they can't see what changed since.
Resolve the conflicts in the affected files so that both sides' intent survives, and run the relevant tests.
Push normally after a merge; after a rebase, force-push with `--force-with-lease`.
