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
7. **A finding may already be ruled.** The v0.5.26 gap run raised "no Access filter on API keys" again, though the v0.5.25 findings epic had ruled it by design. Grep the previous release's findings and epic before recording one, and link the ruling instead (SKILL.md, Phase 7).
8. **Deduplicated side effects need a fresh object each.** A notice sent "once per object" (an email per server, an alert per key) won't fire a second time for the same object, even when a later setting should trigger it. Use a new test object for each expectation that rides on such a notice.
9. **Never download through the browser.** Clicking a file name or a Download control saved a run's output file into the operator's Downloads. Fetch exports through the API into `D`, and ask before any download.

## Shell and sandbox

10. **zsh doesn't word-split** `$CMD $args`, and an unmatched glob fails the whole command (`rm D/tmp/*.json` with no match removes nothing and errors). Put anything longer than one command in a small wrapper script under `D/` and run it with `bash`, or use `bash <<'EOF'` and arrays. For git identity use `GIT_AUTHOR_*` env vars, not `-c` inside a variable.
11. **Python's `http.cookiejar` drops curl's `#HttpOnly_` jar lines** and won't match a bare `localhost` host, so a session cookie silently goes missing. Read the jar yourself and send the `Cookie` header by hand, through a curl config on stdin (the profile helpers do).
12. **What needs `dangerouslyDisableSandbox: true`:** `crow`, `gh`, `git worktree`, `git fetch`, most product CLIs (TLS through the sandbox fails), Playwright/Chromium (mach ports), local databases (shared memory, sockets). curl to the product's hosts needs `allowed_domains`, or runs unsandboxed. Python's `urllib` got `IncompleteRead` through the proxy; use curl. Local builds too: a front-end build can exit 0 inside the sandbox and write nothing.
13. **`$TMPDIR` differs between sandboxed and unsandboxed calls.** A file written in one wasn't there in the next. Use absolute paths under `D`. `mktemp -d` under `/var/folders` is denied: put `S/scripts/bin` first on `PATH` with `RT_TMP=D/tmp`. The shell cwd resets after each call.
14. **Node:** the default `node` may be old; Playwright and many repo scripts need a recent one. If `npm ci` ran under the wrong Node, delete `node_modules` and reinstall under `~/.nvm/versions/node/v<recent>/bin`.

## Tool calls

15. **Pass real arrays and objects, not JSON strings:** `ArtifactData` `writes` and AskUserQuestion `questions` both failed as strings. Every batch entry needs a `doc_id`. AskUserQuestion takes at most 4 questions.
16. **The artifact runtime and tools change.** The reference pass started on one set of artifact tools and finished on `Artifact` + `ArtifactData`. Load the `artifact-capabilities` skill before publishing, and check that `S/page.html`'s runtime calls still match it.
17. **Auto-mode classifier denials.** In the reference pass each was unlocked by an explicit OK in chat that named the action: valid backfills, creating temporary prod objects, other orgs' CLI profiles. Those OKs now come from the one approval list, `D/approvals.md` (SKILL.md, Phase 0 step 7); don't ask per class. On a denial the list covers, quote its line in your message and retry once. Paste the file at the top of every subagent prompt, because a classifier in another session doesn't see the OK you got here (a tier-4 subagent was denied 64 s after the operator's OK in v0.5.26). Only a class missing from the list gets one new question, and its answer is appended to the file. Wrapping `window.confirm` and member-session escalation probes are never on the list: the operator does those.

## Chrome

18. **Sessions behind an AI gateway get no Claude in Chrome tools.** Check with `crow gateway get --workspace {ws}`, and start the Chrome Manager in a workspace **without** a gateway.
19. **Chrome may not be signed in.** The agent never types credentials, so the operator signs in. A password-manager overlay breaks actions until it's dismissed. Confirm dialogs freeze the extension. `Runtime.evaluate` can time out on a frozen tab.
20. **The Chrome session's record is its results file, not its messages.** In v0.5.25 it never reported back on its own and the operator relayed it; in v0.5.27 two Chrome sessions vanished and their `SendMessage` sockets went stale. The brief makes it append each result to `D/auto/chrome.json` as each case finishes: watch that file and `R merge` it (SKILL.md, tier 6). Its `SendMessage` report is a courtesy; never wait on it.

## People and words

21. **Connectors may be the wrong account or workspace.** A mail connector was the operator's personal mailbox, not the inbox the test emails went to, and a chat connector couldn't reach shared channels. In v0.5.27 the session's Slack connector was signed in to a different Slack workspace than the product's, so nothing it read or searched was the product's. Before you rely on a connector, read who and where it is (its profile or workspace name) and compare it with what the case needs; if it doesn't match, ask the operator to check by hand.
22. **Words that can mean two things.** "Tracker" meant a customer dashboard once and the test plan another time. When two things share a name, ask which one is meant.
23. **Links:** the operator reads on a phone. Put each URL on its own line in a short reply.

## Sign-ins and other machines

24. **`!` commands run in the sandboxed shell.** A command the operator types as `! …` in the session runs where the agent's commands run: it can't open a browser, and a sign-in it writes may be lost. In v0.5.27 the operator's `! corveil login` failed twice that way. Give the operator the exact command for **their own terminal** instead, on its own line.
25. **A CLI sign-in may wait only a short time.** A loopback sign-in can give up 90 s after it starts. Start it in the background (`run_in_background`), and tell the operator what to approve, in which browser, **before** it starts, so the wait isn't spent reading. The product profile lists each sign-in's wait.
26. **Approve sign-ins only in a test org.** A `connect` retry for a fresh-org case was approved in a browser signed in to the operator's real org, which deactivated the operator's own CLI key. Read the approving browser's identity URL first; its org must be the test org (SKILL.md standing rules).
27. **A second agent's browser may not be on this machine.** In v0.5.27 the Chrome Manager's browser was on another computer, so nothing on this one (a local stack, a loopback sign-in) was reachable from it. Check where it runs (`R loopback-probe`, SKILL.md standing rules) before handing it a local case or a loopback sign-in, and read logged-in screens headless instead: signed-in Playwright runs here.
