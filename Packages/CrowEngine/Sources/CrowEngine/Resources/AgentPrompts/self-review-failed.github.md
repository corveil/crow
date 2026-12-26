Crow's self-review of {{pr}} ({{url}}) requested changes: the `crow/review` status is failing{{head}}, and Crow won't merge the PR until a review passes.
1) Read. Run `gh pr view {{url}} --json state,body,reviews` and read the latest review whose body has `**Recommendation:** Request Changes` (Crow posts it as a comment review from your own account).
If the PR is merged or closed, stop: push nothing, and report what the review still asks for.
2) Fix. Start from the branch as it is on the remote (`git pull --rebase`): Crow may have rebased it since your last push, so never force-push over what is there.
Address every finding in code.
A finding cites one place, so search for the same defect everywhere else it can happen (each other caller, writer or copy) and fix those in the same round.
If you disagree with a finding, reply on the PR with evidence instead of changing the code: cite the code, a test, or the spec or ticket that shows the finding is wrong or does not apply.
A preference or a restatement of the design is not evidence.
3) Bring the words up to date. Search the docs, code comments and PR body for what they say about the behaviour you changed, test counts included, and correct them. Write the new body to this session's own file, `$TMPDIR/pr-body-$CROW_SESSION_ID.md` (every session shares `$TMPDIR`), and post it with `gh pr edit {{url}} --body-file "$TMPDIR/pr-body-$CROW_SESSION_ID.md"`.
4) Commit, run the step 1 command once more for a newer review, then push so the PR updates.
Your push starts a fresh self-review of the new head, so don't request a reviewer and don't set the `crow/review` status yourself.
