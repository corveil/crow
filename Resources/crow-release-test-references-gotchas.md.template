# Gotchas from past runs

Read this once before Phase 4. Each one cost real time in the reference pass (Corveil v0.5.25). Product-specific traps live in the product profile's "Gotchas" section; these apply to any product.

## Timing and false results

1. **Propagation lag.** A config change (a rule, a flag, an enabled feature) may take a refresh interval to reach every server. A rule tested 3 s after it was created looked like a bypass; after the wait it held every time. Wait out the profile's "Waits" after every create, change or delete before asserting, and expect a deleted object to keep acting for that long too.
2. **Slow operations.** Polls that sit pending for 15 minutes and requests that take two make a CLI time out. Run them as `run_in_background` watchers or background agents, with a generous timeout, and keep working meanwhile.
3. **Re-check every FAIL before you record it.** The first Playwright pass had 3 selector false fails: a verdict read from the wrong node, a debounced analytics event that needed a 12 s wait, and a nav item that was a button, not a link. Re-check with a screenshot or a raw fetch, and rerun any surprising result once.
4. **When a write's result is unclear, read before you retry.** An update succeeded but its reply didn't parse, so the retry got 409 on a stale version. Re-read first.

## Evidence and cleanup

5. **Verify, then clean up.** A cleanup loop polled with a guessed CLI flag, swallowed the "unknown flag" errors, and deleted the object; its runs were deleted with it, so the check was lost. Assert on the verification output first, stop if it errored, and run `<verb> --help` before using any flag.
6. **Re-list prod yourself after every subagent or Chrome session.** Don't trust a report that cleanup happened.

## Shell and sandbox

7. **zsh doesn't word-split** `$CMD $args`. Run loops like that under `bash <<'EOF'`, or use arrays. For git identity use `GIT_AUTHOR_*` env vars, not `-c` inside a variable.
8. **What needs `dangerouslyDisableSandbox: true`:** `crow`, `gh`, `git worktree`, `git fetch`, most product CLIs (TLS through the sandbox fails), Playwright/Chromium (mach ports), local databases (shared memory, sockets). curl to the product's hosts needs `allowed_domains`, or runs unsandboxed. Python's `urllib` got `IncompleteRead` through the proxy; use curl.
9. **`$TMPDIR` differs between sandboxed and unsandboxed calls.** A file written in one wasn't there in the next. Use absolute paths under `D`. `mktemp -d` under `/var/folders` is denied: put `S/scripts/bin` first on `PATH` with `RT_TMP=D/tmp`. The shell cwd resets after each call.
10. **Node:** the default `node` may be old; Playwright and many repo scripts need a recent one. If `npm ci` ran under the wrong Node, delete `node_modules` and reinstall under `~/.nvm/versions/node/v<recent>/bin`.

## Tool calls

11. **Pass real arrays and objects, not JSON strings:** `ArtifactData` `writes` and AskUserQuestion `questions` both failed as strings. Every batch entry needs a `doc_id`. AskUserQuestion takes at most 4 questions.
12. **The artifact runtime and tools change.** The reference pass started on one set of artifact tools and finished on `Artifact` + `ArtifactData`. Load the `artifact-capabilities` skill before publishing, and check that `S/page.html`'s runtime calls still match it.
13. **Auto-mode classifier denials.** In the reference pass each was unlocked by an explicit OK in chat that named the action: valid backfills, creating temporary prod objects, other orgs' CLI profiles. Those OKs now come from the one approval list, `D/approvals.md` (SKILL.md, Phase 0 step 7); don't ask per class. On a denial the list covers, quote its line in your message and retry once. Paste the file at the top of every subagent prompt, because a classifier in another session doesn't see the OK you got here (a tier-4 subagent was denied 64 s after the operator's OK in v0.5.26). Only a class missing from the list gets one new question, and its answer is appended to the file. Wrapping `window.confirm` and member-session escalation probes are never on the list: the operator does those.

## Chrome

14. **Sessions behind an AI gateway get no Claude in Chrome tools.** Check with `crow gateway get --workspace {ws}`, and start the Chrome Manager in a workspace **without** a gateway.
15. **Chrome may not be signed in.** The agent never types credentials, so the operator signs in. A password-manager overlay breaks actions until it's dismissed. Confirm dialogs freeze the extension. `Runtime.evaluate` can time out on a frozen tab.
16. **The Chrome session must send its report back on its own;** that's in the brief. Otherwise the operator ends up relaying it.

## People and words

17. **Connectors may be the wrong account.** A mail connector was the operator's personal mailbox, not the inbox the test emails went to, and a chat connector couldn't reach shared channels. Ask the operator to check those by hand.
18. **Words that can mean two things.** "Tracker" meant a customer dashboard once and the test plan another time. When two things share a name, ask which one is meant.
19. **Links:** the operator reads on a phone. Put each URL on its own line in a short reply.
