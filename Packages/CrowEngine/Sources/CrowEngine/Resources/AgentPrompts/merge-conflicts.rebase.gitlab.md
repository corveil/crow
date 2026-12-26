Crow detected merge conflicts on {{pr}} ({{url}}).
Run `glab mr view {{url}} --comments` and `git fetch origin` first: if the MR has merged, or `origin/<target>` is already in your branch, report that and stop.
Then see whether the conflict is still there.
Crow may have hit it in a rebase, which can conflict where a merge doesn't, so GitLab reporting no conflict alone doesn't settle it.
Try the rebase on a detached HEAD, which leaves your branch alone: `git checkout --detach && git rebase origin/<target>`, then `git rebase --abort` if it stopped, and `git checkout <branch>`.
Only if that rebase ran clean and GitLab reports no conflict, report that the conflict is gone, push nothing, and stop.
Otherwise bring in the target branch.
With no review on the MR, rebase (`git rebase origin/<target>`).
Once anyone has reviewed it, merge instead (`git merge origin/<target>`), and push the merge even if it ran clean: a rebase replaces the commits they read, so they can't see what changed since.
Resolve the conflicts in the affected files so that both sides' intent survives, and run the relevant tests.
Push normally after a merge; after a rebase, force-push with `--force-with-lease`.
