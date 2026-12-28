Crow detected a 'changes requested' review on {{pr}} ({{url}}).
Run `gh pr view {{url}} --json reviews,comments` (and `gh api repos/{owner}/{repo}/pulls/{{number}}/comments` for inline comments) to read the full review feedback.
Address every reviewer comment in code, commit the fix, and push so the PR updates.
If you disagree with a comment, reply with evidence instead of changing the code: cite the code, a test, or the spec or ticket that shows the finding is wrong or does not apply.
A preference or a restatement of the design is not evidence, and the reviewer judges the reply on its merits.
If a comment is unclear, reply with a question rather than guessing.
After pushing, re-request review from each reviewer who requested changes by running `gh pr edit {{url}} --add-reviewer <login>` for each one (the reviewer logins are in the review data you already fetched).
