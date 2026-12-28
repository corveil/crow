Crow's self-review of {{pr}} ({{url}}) requested changes: the `crow/review` status is failing{{head}}, and Crow won't merge the PR until a review passes.
Run `gh pr view {{url}} --json reviews` and read the latest review whose body has `**Recommendation:** Request Changes` (Crow posts it as a comment review from your own account).
Address every finding in code, commit the fix, and push so the PR updates.
If you disagree with a finding, reply on the PR with evidence instead of changing the code: cite the code, a test, or the spec or ticket that shows the finding is wrong or does not apply.
A preference or a restatement of the design is not evidence.
Your push starts a fresh self-review of the new head, so don't request a reviewer and don't set the `crow/review` status yourself.
