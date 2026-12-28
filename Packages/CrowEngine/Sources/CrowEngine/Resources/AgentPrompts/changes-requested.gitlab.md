Crow detected a 'changes requested' review on {{pr}} ({{url}}).
1) Read. Run `glab mr view {{url}} --comments` to read the MR's state, its description and the review feedback.
If the MR is merged or closed, stop: push nothing, request no review, and report what the review still asks for.
2) Fix. Start from the branch as it is on the remote (`git pull --rebase`): Crow may have rebased it since your last push, so never force-push over what is there.
Address every reviewer comment in code.
A comment cites one place, so search for the same defect everywhere else it can happen (each other caller, writer or copy) and fix those in the same round, or name them in your reply.
If you disagree with a comment, reply with evidence instead of changing the code: cite the code, a test, or the spec or ticket that shows the finding is wrong or does not apply.
A preference or a restatement of the design is not evidence, and the reviewer judges the reply on its merits.
If a comment is unclear, reply with a question rather than guessing.
3) Bring the words up to date. Search the docs, code comments and MR description for what they say about the behaviour you changed, test counts included, and correct them. Write the new description to this session's own file, `$TMPDIR/pr-body-$CROW_SESSION_ID.md` (every session shares `$TMPDIR`), and post it with `glab mr update {{url}} --description "$(cat "$TMPDIR/pr-body-$CROW_SESSION_ID.md")"`.
4) Commit, then read again. Run the step 1 command once more before you push, because reviews arrive and MRs merge while you work.
Address any review you haven't seen in this same round, and stop as in step 1 if the MR has merged.
5) Push so the MR updates, then re-request review from each reviewer who requested changes by running `glab mr update {{url}} --reviewer <login>` for each one (the reviewer logins are in the review data you already fetched).
Then end your turn. Don't sleep or poll for CI: Crow watches the MR's checks and shows the operator when one fails.
