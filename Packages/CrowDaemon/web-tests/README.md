# Web UI tests

Headless [jsdom](https://github.com/jsdom/jsdom) regression tests for the web
UI. They load the **real** classic client scripts from `Resources/web/` (concatenated
in `index.html` order by `load-client.js`) and drive their functions
against mocks — no running daemon required — then assert the result. One file,
`layout.test.js`, uses a real Chrome instead, for what jsdom can't measure.

## `layout.test.js` — the session view, laid out in Chrome (#1979)

jsdom has no layout, so it can't tell that one row covers the next or that a
text box is 22 px wide. This file opens the real `index.html` in headless Chrome
(`browser.js`: DevTools protocol over a pipe, no npm dependency, a loopback
server for the assets and a fake `/rpc` socket) with invented Claude and Codex
sessions, at desktop and phone size. Coverage: an opened diff or command pushes
the rows after it down, alone and inside a group; the message box is at least
200 px wide and every composer control is on screen during a question and an
approval, at 320, 390 and 820 px; Fix Checks shows on screen that it was
sent, is on hold, was refused or failed; and each CI chip is on screen in the
header, on one line and clear of the parts beside it. The Scorecard's
Pipeline and Evals cards (crow#1982), every table open and with the widest
numbers, fit with no sideways scroll. The release card (crow#2017), in each
state, theme and size, open and closed: it fits, every text on it has a
contrast of at least 4.5, it leaves the session room, it stays while the log
scrolls, the keyboard reaches everything on it, and a terminal session has it.

The Machines page, with nothing else on and with everything on, as a map and as
a list: no card, label or chip covers another or is cut off, text has a contrast
of at least 4.5, pointing at a machine lights one hop, and a phone gets the list.

It uses `$CROW_WEB_TEST_CHROME`, else a Playwright headless shell, else an
installed Chrome or Chromium. With none it is skipped, except in CI, where that
fails. `CROW_WEB_TEST_SHOTS=<dir> node layout.test.js` also saves a screenshot
of each state.

## `action-feedback.test.js` — what an action came to (#1979)

A quick action's toast (sent) or dialog (on hold, refused, failed, timed out)
with its reason, and a failed rename's dialog, neither written to the terminal.

## `ci-full-chip.test.js` — the CI chip (crow#2007)

The live row's `ci_full` as a chip in the session header and an icon in the
sidebar row's PR pill: nothing changed without it (the trial flag off), each
state's label, tooltip, icon and aria label, when the checks part stays beside
it, none on a merged or closed PR, and a queue change redrawing both.
`layout.test.js` checks each state on screen, in the dark and light themes.

With a place on the merge train (crow#1978), it says the place and state, beside
the label when the PR has it, and opens the Merge train page.

## `merge-train.test.js` — the Merge train page (crow#1978)

`merge-train.js` against made-up `get-merge-train` and `get-merge-train-comparison`
answers: each PR's place, state, reasons and next step, the plan beside what
happened, the page while the trial is off or the verb is missing, no button on
it but Refresh, and the sidebar pill. `ci-queue.test.js` covers the CI queue's
view on the same page, and `layout.test.js` how it fits.

## `machines-map.test.js` — the Machines page

`machines-graph.js` and `machines-map.js` against the made-up machines in
`fixtures/machines.js`: the page and pill while the trial is off, one machine
with nothing else on, each machine once whoever knows it, every wire's state,
when sessions are "not known" and why, what to do next, what a poll keeps, how
often Corveil is asked, and a geometry where nothing overlaps and no two wires
of one node cross. `layout.test.js` covers how it looks.

## `board.test.js` — Ticket Board (CROW-751)

Drives `renderTicketBoard` / `ticketCard` against mock board payloads and
asserts the resulting DOM. Coverage: repo filter, every sort mode,
status-pipeline + text-search composition, the label-name search fix, richer
card detail (author / created / comments / description excerpt + expand
toggle), View Issue / View PR buttons (hrefs + `target=_blank`), inline PR
state + CI badges (incl. failing-check tooltip), and graceful degradation of an
older payload with the new fields absent.

## `epics.test.js` — Ticket Board epics (CROW-1609)

Drives `renderTicketBoard` against mock board payloads carrying the epic fields
(`parent_key` / `parent_summary` / `parent_url` / `parent_state` / `parent_progress`,
`sub_issues`, `is_epic`). Coverage: no Epics section, select or card chip when
no ticket has an epic; one epic's card (title, `Epic #N` link, the tracker's
`done/total` and bar, only its open PRs, View Epic, Show tickets, Cascade); the
epic chip on its tickets; the epic filter from the card, the chip and the
select, which clears the status segment and resets when the epic leaves the
board; the board-counted fallback for a tracker with no progress (Jira); an
`is_epic` ticket as its own epic card with an Epic badge; finished epics sorting
last with Cascade disabled; folding the section; an unsafe epic URL getting no
href and no Cascade; Cascade opening New with `/crow-cascade-epic <url>`,
creating nothing until Start, then calling `work-on-issue` with `cascade: true`
(never `create-manager`), and showing Go to Cascade once the epic's cascade
session exists. CROW-1721: the section and the
Epic select follow the status tab by each epic's own state (`state` for an
epic ticket, `parent_state` for a parent): closed epics on Done, open ones on
the working tabs (an all-done open epic included), both on All with the closed
ones last and marked Closed, and none when the tab leaves it empty. An epic
filter survives a tab that hides its epic (a closed epic's Backlog tickets, an
open epic's Done ones), and that epic stays listed in the section and the
select while it is filtered. View Epic, View Issue and View PR
let their click reach a `window` click listener, the desktop app's opener
path, and in select mode a link click opens without toggling the card.

## `scorecard.test.js` — Manager metering on the scorecard (CROW-983)

Drives the real `renderScorecard` against a synthetic `ScorecardDTO` and
asserts the Manager card's DOM. Coverage: the widened chip set (active time,
cache hit ratio, tokens/prompt, API error rate, compactions/active hour, tool
calls, commits) and its formatting, the efficiency grade badge + deduction
line, the ungraded/below-floor degradation, per-Manager grouping (and the
absence of a heading for a single Manager), the `groupManagerWeeks` helper
including the fallback name for a deleted Manager, and graceful degradation
when a pre-#767 daemon sends no `managerWeeks` field at all.

Also pins the framing that keeps a Manager legible as *outside* the graded
aggregate: the "efficiency only" pill, the explainer naming the excluded
outcome surfaces, and the absence of any shipped count on a Manager row.

The Pipeline and Evals cards (crow#1982): each number beside its target and
normal, "–" and never 0 for one crowd can't give, the day table and why it can
differ from `gh run list`, an opened table surviving a redraw, a repo not read
yet or whose read failed, a suite that never ran with its command, damaged
results, and nothing on the page that could start an eval.

## `analytics-strip.test.js` — session-header analytics strip (CROW-1439)

Drives the real `renderHeader` with a mock `list-sessions-live` analytics
payload and asserts the strip's DOM. Coverage: a Manager renders the strip with
the work-session chips plus a leading `This week` label (from
`weekStartMillis`), its week's compactions when counted, and no lifetime
Duration chip; an empty Manager week renders nothing; and a work session's
strip is unchanged (no window label, same chip order).

## `artifacts-strip.test.js` — session Artifacts strip (#1592, #1715)

Drives the real `refreshArtifacts` / `renderArtifactsStrip` and the lightbox
against mock `list-artifacts` payloads. Coverage: the strip reads `files`
(images and videos with a `kind`) and falls back to `images` from an older
daemon; the label is "Artifacts" and the count covers both kinds; a video is a
play-glyph button tile that fetches nothing until opened; clicking it shows the
lightbox `<video controls playsinline preload="metadata">`; a click on the
player doesn't close it; Esc and a backdrop click close it, pause the video and
drop its `src`; and an image click after a video stops the video. #1715: the
session's decision pages (`pages`) lead the strip and count toward it; each is
an `<a target="_blank" rel="noopener noreferrer">` to its claude.ai URL with
its title (or surface), an orange badge with `waiting` when it's above zero and
a tooltip saying what waits; it fetches nothing, never points at `/artifacts`,
opens no lightbox, and its click reaches a `window` listener (the desktop
app's opener path). A non-http(s) URL is an inert tile; a strip with only
pages shows; pages lead the older `images` fallback too.

## `touch-scroll.test.js` — mobile terminal scroll (#777)

Drives `enableTouchScroll` against a fake xterm + PTY socket. Coverage: the
non-passive `touchmove` + `preventDefault` that stops iOS Safari's overscroll
from rubber-banding the same frame, local scrollback scrolling with sub-cell
accumulation, the alternate-screen branch (SGR wheel reports when the TUI has
mouse tracking on, cursor keys otherwise, capped per event), multi-touch
pass-through, and degenerate cell metrics.

## `wheel-scroll.test.js` — per-surface hybrid scroll (#824, ADR-0013)

Drives `enableWheelScroll` and `swallowMouseMode` against a fake xterm + PTY
socket. Coverage: the #776 invariant that the handler always consumes the wheel
(capture-phase, non-passive, `preventDefault`) on every surface; routing by
surface — a plain shell scrolls the local 50k scrollback and writes nothing to
the PTY, while an agent surface forwards SGR wheel reports (or cursor keys when
the app isn't mouse-tracking) and never scrolls locally; the legacy alt-buffer
and mouse-tracking signals still routing to the app; the conditional mouse-mode
swallow (swallowed on a shell, passed through on an agent surface, never
swallowing a non-mouse mode like `?25`), including xterm's params-object and
sub-parameter shapes; and graceful degradation when `activeTerminal` is null or
an older daemon omits `agent_surface`. CROW-1010: `applySurfaceScrollback` caps
xterm scrollback to 0 only for alt-buffer agents (`uses_alternate_screen`); an
inline agent (Cursor) keeps `UNIFIED_SCROLLBACK`.

## `long-press.test.js` — mobile terminal context menu (CROW-1006)

Drives the boot-time registration on `#terminal-wrap` against a fake xterm,
synthesised touch events, and a controllable clock. The grid is a canvas under
`user-select: none`, so a phone has no native selection or copy callout there —
Crow's own menu *is* the mobile context menu, and long-press is its only touch
entry point.

Coverage: a still 500ms press opens the menu at the touch point; the trailing
emulated click is swallowed so the tap never reaches xterm (and never closes the
menu it just opened); a drag past the 10px threshold cancels instead and leaves
`touchend` uncancelled, so an ordinary scroll drag keeps its native tap
semantics; a sub-threshold wobble still counts; multi-touch (pinch) arms
nothing; `Copy` appears only with a selection; the full touch-only `Select all`
→ `Copy` route that is the whole point of the ticket; the agent-surface
force-select hint; the pre-attach `term === null` guard; and the desktop
`contextmenu` path producing the same menu at the cursor. Also the sidebar's
"+", which shares the bridge: a hold opens New with No repo picked and the next
tap still works, whether or not the browser sends a click after the hold.

## `terminal-attach.test.js` — terminal file picker (CROW-1587)

A phone can't drag a file into a browser tab, so the terminal needs a picker.
Drives the terminal menu, `renderHeader` and the shared upload path against a
fake xterm, a stubbed `fetch` and a switchable `(pointer: coarse)` query.
Coverage: `Attach file…` follows `Paste` in the right-click / long-press menu
(only with a session selected) and opens one hidden multi-file input on the
page; a pick uploads each file and pastes the escaped paths through
`term.paste` with no Enter; the input is reset so the same file fires again; a
mouse pointer focuses the terminal, a touch pointer doesn't (picks and drops
alike, so the keyboard stays down); a failed upload (413, network) is named in
one alert while the other files still paste, and the terminal isn't focused
under that alert; a session switch mid-upload pastes nothing into the session
now on screen; no terminal, no picker; the header
`Attach` button exists on touch only, beside `Reload`, disabled without a
terminal, and hidden in Chat view by CSS. The Chat composer's attach button and
the HEIC → JPEG branch are covered in `chat.test.js`.

## `key-handler.test.js` — terminal copy/paste keys (#875)

Drives `handleTerminalKey` and `pasteIntoTerminal` against a fake xterm +
clipboard. Coverage: the #875 regression — Cmd+V is left entirely to the
browser, so the native paste (which xterm already bracketed-paste-wraps) is the
only one that fires, instead of that plus an explicit `term.paste` for a double
paste; the right-click menu still pasting exactly once, and degrading without
throwing where `navigator.clipboard` is absent (plain http); Cmd/Ctrl+C copying
the selection and cancelling the browser default, while Ctrl+C with no
selection still falls through as SIGINT; Cmd+F cancelling the browser find bar
and opening ours; and non-keydown / unmodified keys passing through untouched.

## `session-switch-attach.test.js` — agent tab/session switch (CROW-1035)

Drives `attachWindow` against a fake xterm + a live `/terminal` socket. Coverage: switching to a Claude (alt-buffer) or Cursor (inline agent) surface is in-place — no new WebSocket, `clearTermBuffer` + `select-window` with `replay: false` on the existing socket, neither agent class arms the CROW-1027 heal on that path (no PTY resize; a second replay stacks Cursor chrome, CROW-1048); a plain shell still takes the #673 full reload; re-clicking the attached window is a no-op; a missing socket only records `attachedWindow`. Connect/reload still heals a one-screen attach (`terminal-reload.test.js`). CROW-1162: tab refocus sends `if_needed` rather than zeroing the fit dedup, so a same-size reclaim does not SIGWINCH; a real geometry change still ioctl's; an ordinary same-size `applyTermFit` stays silent.

## `terminal-ack.test.js` — telling crowd how much output has arrived

Runs the real `connectTerminalWs` against a fake `/terminal` socket. Coverage: an `ack` goes out after every 4 KB, with the socket's running total; on arrival, so a hidden tab that draws late doesn't hold output back; also for an agent, and for output dropped while the session has no terminal; a new socket counts from zero; typing sends none; and 4 KB stays well within `TerminalOutbox.minWindow`, or crowd would wait for an ack the page isn't going to send. What crowd does with it is in `TerminalOutboxTests` and `TerminalInterruptTests`.

## `terminal-reload.test.js` — header ↻ Reload button (CROW-979)

Drives `renderHeader` and `reloadTerminalAction` against a fake xterm + a fake
`/terminal` socket whose `onopen` fires on demand. Coverage: the button renders
for work / review / job **and manager** sessions (managers previously got no
action cluster at all, since the work-session buttons sit inside the
`kind !== 'manager'` guard, and they have no tabs to hang a control off either).
A plain Manager cluster is Delete, then Reload (CROW-1293). The button is
disabled with nothing attached and enabled once `activeTerminal` binds; a click
resetting the xterm buffer, detaching the old socket's handlers *before* closing
it, and opening a fresh one; the `↻`-swapped-for-`.action-spinner` in-flight
treatment, both nodes boxed to the same 12×12 so the swap can't shift the button
(the CROW-797 tickets-refresh fix); the spinner settling when the socket opens,
and — because `onclose` retries with backoff forever — also settling via the
`TERMINAL_RELOAD_SETTLE_MS` timer when the socket never opens at all; the timer
being disarmed when `onopen` wins the race; double-tap coalescing; clicking with
no terminal (or no xterm) being a no-op rather than a throw; `showEmptyDetail`
dropping a pending reload with the session; and the pre-existing right-click
"Reload terminal" menu item still being present.

## `row.test.js` — sidebar session rows (CROW-773)

Drives `sessionRow`. Coverage: the PR pill's status glyphs for every
checks/review state, merged collapsing to a single purple check, the conflict
`⚠`, the `crow:merge` label `🏷` as a signal independent of the `⛙`
auto-merge-enabled glyph, the composed `aria-label`, graceful degradation when
the live `pr` entry is missing or `has_pr: false`, and the ticket-label pills
(2-pill cap + `+N` overflow, hidden under `hideSessionDetails`).

The SDK status pill (#1627), on active rows whose `agent_runtime` is `sdk`:
each state alone (an approval, a question, Working with its elapsed
time, the usage-limit label, Failed, Unread) as one text pill whose color and
pulse the trailing dot shares, and no `.activity-badge`; every pair of states
set at once, the higher one winning; Agent exited outranking a request the
exited agent left open; an idle row with no pill and a plain green dot; an
interrupted run after a failure, and a completion already seen, showing no
pill; the row's accent and tint following the pill; `formatElapsed`; one 1 s
ticker shared by every Working row, rewriting the `[data-since]` text in place
so the row's signature (`sessionRowSignature`) doesn't change and the row
node survives the next render, stopping while the page is hidden and once no row is working; the bot
badge and its "N subagents running" label; no browser-side hold (the next
payload after crowd's held Working shows at once, and drawing schedules no
timeout); and the `app.css` rules (the existing pulse, none under `prefers-reduced-motion`, a
badge line that wraps rather than truncates).

The row signature holds only what the row draws (crow#1799, crow#1858): in
and out of debug mode, payloads differing only in `context.idle_seconds`,
`doing_now`, `context.tokens` with `last_request_at`, or `usage.used_tokens`
give the same `sessionRowSignature`, while the cache going cold or the rounded
token count moving changes it in debug mode only; `refreshSessions` doesn't count an idle-only poll as a
change, so it doesn't rewrite the sidebar cache; and the debug-mode context
badge works its idle and cache-warm text out from `last_request_at`, again
whenever the tooltip is read.

## `sidebar-cache.test.js` — the sidebar's first-paint cache (crow#2104)

Loads the client once per page load, with a fake clock and every write of
`crow.sidebar.cache` counted. Coverage: at most one write a minute while
`list-sessions` changes on every poll, plus one when the page is hidden or
closed; no write for `loading`, `idle_seconds` or a change that was undone; a
reload painting the rows and badge counts before the first fetch, with the
Tickets and Reviews pages saying "Loading…"; a cache from an older build, a
broken one and a failed write; and the cache staying gone after both Log out
buttons, an expired session and a sign-out in another tab, even when a poll
lands after it.

## `sidebar-reconcile.test.js` — the sidebar reconciles rows in place (crow#1858)

Drives the real `renderSidebar` and asserts on DOM node identity. Coverage:
with three SDK agents working, a change to one session's `doing_now`,
`context.tokens`, `usage.used_tokens` or `agent_runner.live_tasks` keeps every
row node, the brand mark and the top stack, counts no `sidebar_renders`, and
sets the kept pill's tooltip to the new `doing_now`; thirty such polls render
nothing; a `recording.transcripts.detail`-only change rebuilds nothing outside
debug mode, and in debug mode a drawn recording field updates its one row; a
real change (a rename) draws only that row; a reorder moves nodes
without rebuilding them; a removed row leaves while the rest stay; a section
change lands the row in its new section; the Working shelf (crow#1819) keeps
its rows on a tick and rebuilds only its header when a row leaves; a
forced rebuild rebuilds every row, keeps the one brand mark and counts one
render; and the skeleton cold start gives way to rows on load, keeping the
brand mark and the one footer as the last child.

A changed row is updated in the node it has (crow#1898, `dom-morph.js`):
`pr.merge` going from `mergeable` to `unknown` renders nothing; a PR badge, a
new ticket badge, a context line or the pill moving from Working to Pending
approval keeps the row and its pulsing dots, which never leave the DOM; badges
that go are removed, none turns into another, and the parts end in the order a
fresh row has; and a Manager row keeps its drag grip.

## `sidebar-groups.test.js` and `session-finish.test.js` — the four sections (crow#1987)

The first: which of Needs you, Working, Later and Done each session is under,
families moving as one, the counts, folding and the state it carries over from
older browsers. The second: Finish and Snooze… (or Reopen and Unsnooze) in the
menu and the header for each kind and state, and Finish asking about an open
issue. `needs-fixture.js` gives a test's rows the `needs_you` crowd would send.

## `rpc-timeout.test.js` — JSON-RPC deadlines + late responses (#931)

Drives `rpc`, `rpcTimeoutFor`, `sessionAction` and `dismissModalDialog` against
a fake `/rpc` socket and a controllable timer queue. Coverage: the per-method
timeout table mirroring the CLI's (incl. the wire-name check — `crow job run`
sends `job-run` while Settings' "Run now" sends `run-job`, so both must be
listed) and the 30s default; a timeout rejecting with a tagged `err.rpcTimeout`
while *retaining* the pending entry rather than deleting it; a late response
routing to the `onLate` hook instead of vanishing into `onmessage`'s `!waiter`
guard; `sessionAction` showing a "Still running" advisory rather than a "failed"
modal, then dismissing it on late success, surfacing an additive `warning` (#888)
if one comes back, and replacing it with the real error on late failure;
`dismissModalDialog` refusing to yank a dialog that superseded its own;
`ws.onclose` rejecting unsettled calls and dropping settled ones without firing
`onLate`; and the settled-entry GC.

Unlike the other files, this one's fake `WebSocket` actually fires `onopen` (so
`rpcState.ready` resolves) and its `setTimeout`/`clearTimeout` are a controllable
queue rather than no-ops — deadlines have to fire on demand, and firing them *by
delay* is what proves each method was armed from the table.

## `rpc-close-code.test.js` — JSON-RPC close codes (CROW-956)

`crowd` caps an inbound WebSocket message and can only refuse an over-limit one
by *closing* with code 1009: no request id was ever decoded, so there is nothing
to correlate a JSON-RPC error reply to. That close used to be indistinguishable
from a crashed daemon — both rejected in-flight calls with "rpc: connection
closed" and reconnected a second later — which is what made an unsavable
Settings tab so hard to diagnose.

Coverage: a 1009 close rejecting in-flight calls with a message naming the
method, "too large", and the code, tagged `err.rpcTooLarge` / `err.rpcMethod`
like the timeout rejection; **every other close still reading exactly as it did**
(no code and 1006 both keep the verbatim `rpc: connection closed`, untagged);
settled entries still dropped without firing `onLate`; and the reconnect still
being armed afterwards — 1009 is per-*message*, not per-connection, so refusing
to reconnect would take the whole UI offline over one oversized payload.

Same harness as `rpc-timeout.test.js`, with one deviation: this file's fake
`close(code)` delivers a CloseEvent-shaped `{code, reason, wasClean}` argument,
which is the subject under test. The other suites' fakes call `onclose` with no
argument at all, which is exactly why `app.js` guards on `!!event` before reading
`event.code`.

## `rpc-digest.test.js` — board reads answered "unchanged"

`rpc.js` sends the board reads that every `changed` nudge repeats, and the open
release's, with the digest of the reply it holds, and crowd answers `unchanged`
when nothing moved (`RPCReplyDigest.swift`).

Coverage: `unchanged` giving back the content whose digest *that request* sent, as
crowd sent it and in a new object, even after the caller changed its copy or
another reply landed in between; a late `unchanged` reaching `onLate`; no digest
for methods off the list; a read with params held apart from the same read with
others, and an error over what is held; the limit on how many are held; a crowd
that sends no digests; a new socket starting with nothing held; and nothing held
once the login expires, also by a call under way.

## `disconnect-cover.test.js` — disconnected cover and session-expiry clearing (CROW-1460)

Loads the client into a jsdom built from the real `index.html` body, with a
fake `/rpc` socket the test opens and closes by hand, a controllable timer
queue for the 3s grace, and a stubbed `/auth/check`.

Coverage: the opaque `.app-cover` rule shared by `#conn-cover` and
`#session-scrim` (app background, not `--overlay`; above modals and Settings,
below the setup wizard; `body.app-covered` lifting `#statusbar`); boot treating
"not yet connected" as disconnected; a drop shorter than the grace never
showing the cover; a sustained drop covering the app (`#app` inert) and the
reconnect clearing it and re-fetching sessions and boards; a plain disconnect
leaving localStorage alone; and session expiry showing the scrim, not the
cover, and emptying `sessions`, `boardData`, the session xterm and the
content DOM. The shipped markup carries the particle crow host
(`#conn-cover-brand`, CROW-1471) with its `/brand.svg` fallback above the
"Disconnected" title, and none on the session-expired scrim.

## `dead-link.test.js` — a link that dies without closing anything

Loads the client on a clock the test moves, with a fake crowd at the other end
of a link it can slow down, stall or cut. A cut link says nothing: no answer, no
`onclose`.

Coverage: a good link carrying no pings; a dead one noticed within 16 s, with
the cover, the reconnect, the boards read again, the live events resumed from
their cursor, and a write that was in flight never sent again, and called failed
only after a minute; a slow link keeping its socket, or losing it once and not
over and over; a big message on a slow uplink; a link or a crowd that stalls,
where the page goes on with the socket it had and the write gets its answer; one
big reply on a good link, where a second socket takes over, the first stays only
to answer the write, and asking again for the big one works; a busy crowd, with and without `ping`; an hour's
sleep; a hidden tab with one timer a minute, and coming back to it; `online` and
`offline`; a connect that hangs; and the terminal's socket starting over once
`/rpc` is back, or staying when it still brings something.

## `remote-access-off.test.js` — a remote tab when no web password is set

Same harness as `disconnect-cover.test.js`, with `/auth/check` answering 403.

Coverage: a 204, a 502 or a proxy's own 403 from the probe keeps reconnecting;
crowd's 403 (`remote_access_off` in the body) is final even when
`uiConfig.webPasswordSet` is already false (no new socket, `rpc()` failing fast,
page data cleared); and the scrim and status bar say "Remote access is
off", name `crow web-password set`, and offer Reload instead of Log in.

## `statusbar-mobile.test.js` — phone-width status bar in the sidebar (CROW-1584)

Loads the client into a jsdom built from the real `index.html` body on a remote
host (so the logout button shows), with a fake `/rpc` socket.

Coverage: the `app.css` cascade, checked by rule order because jsdom applies no
media queries (the base `#statusbar` stays `position: fixed`; every `<=720px`
rule that hides it comes after that base rule, so it actually wins; the
`.sidebar-status` footer is sticky at `<=720px` and hidden above it; no mobile
rule re-shows the fixed bar over an open session); the footer being
`#sidebar`'s last child after the cold-start skeleton and after session-list
repaints, exactly once; its label and logout button, and the logout button
running the same handler as the fixed bar's; a connect updating the footer in
place without a sidebar repaint; and no logout on loopback.

## `router.test.js` — hash URL routing (CROW-936)

Drives `parseRoute` / `routeToHash` / `navigate` / `applyRoute` / `onHashChange`
against mocks, plus the selection functions the router goes through. Coverage:
every published route shape (home, session, session+terminal, all four boards,
settings tabs) and the malformed ones that must degrade rather than throw;
`routeToHash` round-trips including percent-encoded ids; `navigate` pushing a
history entry, no-oping on an identical route, `replace` not pushing, and
invalidating a still-deferred deep link so a click during cold load wins; a cold
deep link deferring until `sessionsLoaded` can tell "deleted" from "not loaded
yet"; the not-found state for a reaped session (both on cold load and live,
mid-session); `showHome` restoring the default empty state; the terminal segment
written by `switchTerminal` (and not written without a selection); the URL being
re-pointed whenever it names a terminal the session no longer has — a dead id
from the link *or* a tab closed from another client; re-selecting the open
session keeping its `/t/<id>`; Back applying a route without pushing a duplicate
entry; **Back escaping a session after a tab switch** — the one sequence every
session visit produces, driven through a small history model since jsdom doesn't
model Back against a vm context; dead-end destinations (an unknown settings tab,
the session you just deleted) replacing rather than pushing; and routing away
from a dirty Settings modal prompting exactly like ✕ does, restoring the URL
when the user cancels; and an SDK session's `/chat` and `/t/<id>` URLs being
rewritten in place to the bare one, with Back and Forward still working and
the Chat preference untouched (crow#1626); and an SDK session's subagent thread
URL (`#/sessions/<id>/thread/<item id>`, crow#1629): parsed and encoded, kept
when it opens the session, switched to and from the main thread in place
without selecting the session again, dropped by a click on the session, an
unknown thread replaced by the session URL, and a thread URL on a terminal
session rewritten to the bare one.

Loads the real `app.js` at a deep-link `url:` to exercise the cold-load path —
jsdom's `url` option is what makes `location.hash` real at boot. The Settings
assertions additionally load the real settings scripts (`settings-*.js` + `settings.js`) into the
same context, the way `index.html` does, so `openSettings` / `setSettingsTab` are the shipped
implementations rather than stubs — the tab-routing bug they guard (a re-entry
that silently reset `dirty`) is invisible to a stub.

## `agent-view.test.js` — the SDK session view (crow#1626)

Drives the real `agent-view.js` / `agent-timeline.js` with a fake
`subscribeAgentEvents` (the `agent-stream.js` helper) whose subscriptions the
test feeds by hand, a stubbed rpc and a hand-run `requestAnimationFrame`, with
`agent-view.css` in the page so visibility is the real cascade. Coverage: an SDK
session opens `#agent-view` with `#app.agent-active`, the terminal, tabs and
Chat hidden, no "No terminal" pane, and no Chat toggle, Auto-read, Follow,
Reload or Attach in the header; with Chat on, opening it fetches no transcript
and leaves `crow.chat.view` alone, and a terminal session comes back in Chat; a
route to it never writes the Chat preference; a runtime switch in list-sessions
dispatches again; `loadUIConfig` leaves it to this view. A replay or snapshot
renders once, live events coalesce into one render per frame, and a reset or
reconnect duplicates and loses no row. Streaming markdown keeps a finished
block's node and redraws only the last block; a reference definition renders
whole; raw HTML and `javascript:` links stay inert. Copy (crow#1739, the
shared `message-copy.js`): each message's Copy copies its source markdown and
reads Copied, each code block's Copy copies just its body, the chips add no
text to the message, and right-click offers Copy as markdown (plus Copy with a
selection inside) on desktop only; while a reply streams, one Copy per code
block at every delta (a finished block keeps its button), the message Copy
hidden and right-click left to the browser, and once whole no Copy doubled by
a redraw; an empty reply shows none. Thinking and Thought rows,
the live Thinking row (still while an approval is pending, and in its place
but unseen while something is in progress, crow#1898), "Working for" at
the end of the log moved without a render by the same one-second tick as the
sidebar's Working pills, and skipped while the page is hidden; the status line shows `doing_now`, keeping its
dot's node as that changes, and empties without it. Tool groups: a single call in place, the live group's header from
`doing_now`, a finished group naming its top two actions, a failed call marking
its group, expanding listing each call's input and output, the open state
surviving a redraw, new groups per turn, subagent launches never grouped.
Folds: "Worked for", "You stopped after", "Continued for" after a steer, the
final reply outside, a click expanding, the active run never folding. Unknown
item types (and a renderer that throws) draw a generic row. The composer sends
through `send`, keeps the text on failure, keeps a draft per session, and
follows Chat's Enter rules on desktop and touch. Closing the view or opening
another session unsubscribes. Plus the pure helpers (block splitting,
durations, tool labels, group summaries) and the removal of the spike's UI.
History (crow#1732, `agent-history.js`), against a stubbed `get-agent-snapshot`
and a fake scroll box: the snapshot's page draws under "Loading earlier
messages…"; scrolled to within a screen of the top, the main thread asks for
the page before its oldest item, one request at a time, and the rows go in
above without moving what was on screen; a failed page shows a Retry row that
scrolling doesn't retry and the button does; the last page puts "Start of
conversation" above the first prompt, drawn as your message. A resubscribe's
snapshot that holds a loaded item keeps the pages, adds what is new and
renders once. The empty page crowd sends after a `too_large` reset keeps the
pages too, and the view fetches the item that didn't fit, then the page under
it, which meets what it holds, without moving what is on screen. One from
more than 1,000 events behind that doesn't meet them starts over and pages
back from its own oldest item. A page read before a live update doesn't put
the older copy back. A subagent whose items aren't in the page keeps its row,
status and its task's progress; opening it asks for its thread's newest page,
shows "Loading earlier messages…" under its prompt, pages back to its start,
and keeps its items out of the main thread; after a resubscribe it asks for
its newest page again and keeps the pages it had, or starts over from it when
the view was far behind. A subagent's open approval, after a reload, shows
its command and "from {subagent}" in the bar and Waiting on its row, from the
calls the snapshot carries beside the page, whether or not the launch is in
the page.

## `agent-first-page.test.js` — an SDK session opens on a small page

Drives the real `agent-stream.js`, `agent-view.js` and `agent-history.js`
together against a fake crowd that pages a session by bytes, and a fake scroll
box. Coverage: the first subscribe asks for `max_bytes`; a view that holds items
never does, after a reopened socket or a `too_large` reset (which sends no
cursor either), with the reason: a call that finished while the view was away
and sits below a small page would stay drawn as running. A tall window fills
itself without a scroll; scrolling to the top reaches the start with no gap, no
duplicate and no jump. Older pages double on a quick link up to 1 MiB, halve on
a slow one, and start small after a failure. A running call above the page shows
and ends in its place, stays when a later snapshot only names it, and goes when
one doesn't. Older pages that load by themselves leave the running turn the
latest, so the composer keeps Stop. An
approval older than the page is shown and answered. An item larger than the page,
a crowd that ignores `max_bytes`, a drop during the first page, and one while the
window still fills, after which it fills without a tap on Retry.

## `agent-tools.test.js` — typed tool rows and the Tasks panel (crow#1628)

Drives the real `agent-tools.js` inside the SDK session view, with the same
fake `subscribeAgentEvents` as `agent-view.test.js`, by replaying #1613's
golden scenarios from `Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/`
(read in place). Coverage, by scenario: `file-changes` — an Edit with a
structured patch reads "Edited `path` +2 −1" with the path relative to the
worktree, and expands to its hunk header, old and new line numbers, and the
added, removed and context lines; a Write that created a file is a patch from
/dev/null with every line added; a MultiEdit with no structured result is
diffed from its input, one hunk per edit; a NotebookEdit diffs the cell; their
group reads "Edited 4 files +8 −5". `command-output` — the command's first
line in monospace and its description, the whole command expanded, stdout then
stderr with ANSI escapes stripped, and a failed `false`; plus "Running" with a
ticking timer, "Stopped" for an interrupted command, and a 1,000-line output
behind "Show all" that stays shown across a redraw, in a 20rem box.
`task-progress` — the Tasks panel above the composer at "Tasks 2/5 · Writing
the tests", its list with done, in-progress and pending marks, "All done", the
latest list winning (by update, including from a snapshot after a reload), a
subagent's list ignored, the TodoWrite call as a one-line "Updated tasks 2/5"
row, and no task list in the timeline. `web-tools` — only http(s) results
become links (`target=_blank`, `rel` with `noopener`), a `javascript:` URL is
text, links read from the result text without a structured result, and
WebFetch's URL and prompt. `file-reads` — one-line Read (with its line range),
Grep, Glob and LS rows that expand to the result. `mcp-tool` — "server ·
tool", collapsed arguments as indented JSON, and `[image]`. `tool-result-flags` — a command whose stdout is an image reads `[image]` with no image data on the page; an edit held for review reads "Edit `path`" with a Held for review chip, no counts, and its proposal; an edit whose diff timed out is diffed from its input; a write over a file too large to diff says there is no diff rather than "No changes"; a write that changed nothing still reads "No changes"; and the group's counts and label leave out the held edit. Paths redraw relative to the working directory once it is known. Also: a diff over
400 lines behind "Show all N lines", a declined Edit's proposed diff, a cut
input left undiffed, tool data that never becomes markup, tools that keep the
generic row, and the pure helpers. Rows update in place (crow#1898): a command
that finishes keeps its `<details>`, open state, label and command; a redraw
never reopens a row the reader closed; a group that gains a call keeps its node
and its calls'; and "Show all" shows the latest output.

## `agent-requests.test.js` — approvals and questions in the SDK view (crow#1630)

Drives the real `agent-requests.js` inside the SDK view with the same fake
`subscribeAgentEvents`, a stubbed rpc, and hand-run animation frames and
timeouts. It replays the runtime contract's own fixtures (crow#1613,
`approval-always-allow.json` and `question-after-restart.json` from
`CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/`). Coverage:

- **The approval row.** It is titled by kind and shows the full request (the
  command and its description, a file's path and proposed text, the reason),
  with "Waiting for approval". A bar directly above the composer repeats the
  oldest approval and reads "1 of N".
- **The buttons.** Decline and Approve, with Approve filled. The "…" menu holds
  "Always allow this session" and Cancel, or only Cancel when the request
  doesn't offer Always allow. It opens on a tap and closes on a tap outside or
  Escape.
- **Answering.** Each decision goes through `approve` with a fresh UUID
  `command_id`. The buttons are disabled while it is in flight, a second click
  is ignored, and a refusal is shown and re-enables them.
- **Decline feedback.** Text sent from the composer declines with feedback. An
  attachment is refused with "Send approval feedback without attachments." and
  the draft is kept.
- **Questions.** A two-question flow: a bare digit, Alt+digit, and Ctrl+digit on
  macOS (where Option+digit still types), the 200 ms auto-advance, a multi-select toggle, a typed answer,
  Previous, Next, then Submit answers. Answers go as data and the message draft
  comes back. An unanswered Next is refused, and Enter submits.
- **Outcomes.** A resolved event closes the row with its outcome. An
  interrupted turn closes an open question as Cancelled.
- **Requests that aren't live.** Such an approval is disabled and says the
  agent process is gone. The fixture's `message` question is sent as
  "<header>: <answer>" through `send`, or dismissed.
- **The plan.** ExitPlanMode's plan is rendered as markdown, with Keep planning
  and Approve.
- **Independence and phones.** The file calls nothing from `chat.js`. On a
  phone, controls are 44 px tall.

## `agent-subagents.test.js` — subagents in the SDK session view (crow#1629)

Drives the real `agent-subagents.js` with `agent-view.js` / `agent-timeline.js`
the same way as `agent-view.test.js`, fed #1613's golden `subagent.json`
scenario (read in place from CrowCore's fixtures), plus a small history model
for Back. Coverage: a launch drawn as one 44px button named "Open {title}" with
its status label, title (the description, else the type), detail line (the
latest progress while it runs, the first line of its result once settled) and
elapsed time, which the shared one-second tick moves without a render and which
stops once it settles, without a reload; a subagent's own items never drawn in
the main thread; two or more adjacent launches as one collapsed group with a
dot each up to three, "+N", "{n} subagents" and a status summary, staying open
across redraws, and never sharing a group with tool calls; a row opening
`#/sessions/<id>/thread/<item id>` as a new history entry, with the subagent's
prompt, its own calls and reply through the timeline's renderers, a breadcrumb
bar and no composer, streaming live and settling in place, and Back stepping
back through history to the main thread with its nodes and scroll position;
nested subagents (a thread shows its own launches; the breadcrumb names the
chain; Back and the session crumb); a cold thread URL waiting for the stream,
and an unknown id falling back to the session URL in place without throwing,
once the thread's newest page (`get-agent-snapshot {thread_id}`, crow#1732)
comes back empty, while a loaded non-subagent id falls back at once; a
subagent whose launch is older than the loaded items keeping a stand-in row and a thread that a link
reaches; the status line ("Running · {title}", "Running N subagents",
"Waiting on N subagents" with N from `running_subagents` alone, so an item left
running that crowd doesn't count makes no line, and crowd's line kept for a
pending request); and requests raised in a subagent through #1630's real cards
(the row waiting; its approval card drawn in its thread, not the main one; the
bar and the question panel saying "from {title}"; "Open approval" from a parent
thread to a nested subagent's card; the question panel hidden in a thread, its
digit keys off, and "Open question" focusing its first answer in the main
thread; a launch needing approval drawn as its card only while it waits).

## `agent-background.test.js` — background work in the SDK session view (crow#1698)

Drives the real `agent-background.js` with `agent-view.js`, `agent-timeline.js`,
`agent-tools.js`, `agent-subagents.js` and `session-row.js` the same way as
`agent-view.test.js`, fed #1695's golden `background-tasks.json` scenario (a
background `make parity`, a Monitor and a background subagent that outlive
their turn, then two wakes; read in place from CrowCore's fixtures), with
crowd's `background_tasks` set on the session row as list-sessions would.
Coverage: the status line after the turn with one task ("Running · {title} ·
time") and with several ("Running 1 subagent, 1 command and 1 Monitor"), the
newest subagent progress as its detail, its time from the earliest
`started_at` moved by the shared tick without a render, Details and Stop / Stop
all; a turn, a pending request or an exited agent taking the line back; a task
the stream saw end dropped before crowd's list catches up; the line leaving
with the last task, and showing a Monitor whatever `activity` says. Details
right above the line: each live task's kind icon, title, progress, time, a link
to its card (a command's opens its fold and scrolls to it; a subagent's opens
its thread) and Stop, calling `stop-agent-task` with `task_id` and reading
"Stopping…" until the task leaves; refusals (timeout, unsupported, a failed
call) said in the row with Stop back; Stop all calling `all: true`, never
interrupting the session, with per-task outcomes. The background Bash card:
"Running in background" with its time, then "Completed · 1m 31s" (or Failed,
Stopped) and the task's summary, never the launch placeholder; a foreground
command unchanged; with no task (a transcript's turn), "Started in background" with
no outcome or time, its own output when it has one, and an interrupted call's
own row. Subagent rows showing their task's progress; a group's
"2 working · 1 failed · 1 done". The wake label ("Woke when `make` finished",
a subagent's title, a Monitor's event, an unknown task) before its turn's fold,
or its live Thinking row. A snapshot's `tasks` standing in for the events before
it. A task whose launch is older than the snapshot's page: no Details link for a
command or Monitor, nor for a subagent with nothing of it loaded; a subagent
whose own items are loaded still opening its thread through its stand-in;
"Earlier subagent" (not its progress) as the title once it has reported
progress, its description before; its wake reading "an earlier subagent". The
sidebar row's "N running" badge with no turn open (none during a turn,
for a pending request, an exited agent or a terminal session; a subagent's own
command not counted apart). No Monitor command line in the line, Details, the
badge or a wake label. Leaving the session clearing the line and Details.

## `agent-composer.test.js` — the SDK view's composer controls (crow#1631)

Drives the real `agent-composer.js` with `agent-view.js`, a fake
`subscribeAgentEvents`, a stubbed rpc and a stubbed `fetch` for uploads.
Coverage: while a turn runs, Stop stands where Send was; a click interrupts with
a command id and shows "Stopping…" with a seconds timer; a repeat click within
500 ms of the stop landing does nothing; at 10 s it still reads Stopping…, and
at 20 s "Agent not responding to Stop" and "It may be short on memory. Force
stop kills its processes." appear with Force stop, which sends `interrupt
--force` once and reads "Force stopping..."; the banner and Stop go only when
the runtime reports the turn ended; crowd's `agent_runner.stop` alone shows the
banner. Send: idle it starts a turn (no mode); running it steers ("Steer
message", "Click to steer, ⌘-click to queue"), ⌘-click, Ctrl-click and ⌘+Enter
queue, and a pending request makes a plain click queue; every send has its own
command id; a queued send shows in the queue at once. The queue from
`agent_queue`: "Queued message N of M, not sent", Send now (by id), Edit in the
composer (text and files back), Remove from queue, "Queue paused" with Send
next (no id), and nothing shown for an empty paused queue. Pickers from `get-agent-options`: models by display name, the
effort list following the model and hiding when it has none, Auto hiding for a
model without it and coming back, changes through `set-agent-options` with a
command id, "Applies when this turn ends.", a change saved unchecked saying
so, Default model and Default effort sending `default` (Claude Code's own
`default` row being the only Default when its list has one), crowd's note on
an effort a new model lacks, a reload once Claude Code reports its model, the
options button opening the sheet, and a reported mode outside the list shown
as chosen. Images: a pasted
image uploads over `/artifacts/<session>` (never `/rpc`), shows as a thumbnail
with a remove button, rides Send by name even with no text, and the user bubble
shows it from `/artifacts`. The context meter: hidden until usage arrives,
"790k / 1M", no tone at 79 %, amber at 80 %, red at 90 %, the numbers on hover
and tap, the window kept when a report omits it, and `agent_runner.context`
after a reload. With `agent-requests.js` (crow#1630): a live approval owns
Send (its label, no steer tooltip, shown with an empty box, Stop beside it), an
attachment refuses decline feedback through `agentComposerAttachments`,
⌘-click declines too, and Send steers again once it is answered. In a
subagent's thread (crow#1629) a dropped file is ignored, and the queue, the
stop banner, the tray and the pickers are hidden there (computed styles, shown
again in the main thread). The `/` menu (`agent-slash.js`, crow#1684): it
opens on a leading `/` only (not later in the message or after a space), reads
`list-chat-commands` once per opening with the session's id, lists every skill
and command but only the built-ins the SDK runs (`/cost` left out), narrows by
name prefix, then name, then description, says when nothing matches (Enter then
sends), moves with ↑/↓ (wrapping) and names the active row as the box's
`aria-activedescendant`, picks with Enter, Tab, a click or a phone tap
(inserting `/name `, keeping what follows, the caret after it, and sending
nothing), closes on Esc without the key reaching the page, leaves ⌘+Enter to
the queue, closes after a send, stays closed (and isn't asked again at once)
when the list fails or is unsupported, stays out of an approval's feedback, and
reads the new session's list after a switch. Typing (`warm-agent`) is said on
the second typed key, once a minute for each session, and not for a stray key,
a draft, a paste, dictation, autofill, the page's own edits, a `/` command
being picked, an answer or a running turn; a failure shows nothing. The phone
rules (44 px Stop and Force stop, the pickers' bottom sheet, the ring-only
meter, 16 px text, 44 px `/` menu rows) are checked in the stylesheet, and
`agent-composer.js` and `agent-slash.js` call none of `chat.js`'s functions.

## `agent-suggestion.test.js` — the suggested next message (crow#1734)

Drives the real `agent-suggestion.js` with `agent-view.js`,
`agent-composer.js` and `agent-requests.js`, a fake `subscribeAgentEvents`
and a stubbed rpc. Coverage: after a turn, `suggestion.updated` shows grayed
out in the empty box in place of the placeholder, with a hover hint, and Enter
in the empty box sends nothing. Tab, → and Option+click put it in the box as
real text (Shift+Tab and a plain click don't), and Enter then sends it as typed
text and clears it. Typing anything else hides it, and emptying the box again
doesn't bring it back. A new turn and a `session.started` clear it; a running
turn or a request waiting on the operator hides it. A snapshot's status row
(`prompt_suggestion`) brings it back after a reload. Turning
`uiConfig.sdkPromptSuggestions` off hides it at once. On a touch screen a "Use
suggestion" chip above the composer puts it in the box and nothing is sent.

## `agent-components.test.js` — components in the SDK session view (crow#1638)

Drives the real `agent-components.js` with `agent-timeline.js`,
`agent-view.js` and `agent-composer.js`, a fake `subscribeAgentEvents` and a
stubbed rpc. Coverage: a component draws its title, rows, status chips (with
their words, and an unknown status as itself) and buttons, its own buttons
below the rows, with `<img onerror>` in every text field shown as literal
text, no element made from it and nothing run. The `show_component` call that
showed one draws no row, running or done; a refused call keeps its row and its
reason. One card per key: a newer component right after the older one replaces
it in place; with a row between, the older one leaves an "Updated below" line
with no buttons, whose jump brings the newer one into view. A finished turn's
component stays out of its "Worked for" fold, between the fold and the reply. A
click sends the button's message as the next message once, even on a double
tap and a tap on its redrawn node, raw and with a command id: idle with no
mode; while a turn runs it queues (the default, said in the button's hint),
⌘-click steers, and with a request open ⌘-click still queues. The button reads
Sending…, then Sent and stays disabled while the others stay live; a queued
click reads Queued from crowd's queue, which shows it at once, and is live
again once the queue drops it; a failed send gives the button back with the
error under the composer. The bubble of a message a button sent reads
"from {title}", and a reload reads Sent and the tag from the log. CrowCore's
golden `component.json` replayed into the view gives one card, an "Updated
below" line, the refused call in turn one's fold and the tagged second
message. The phone rules (44 px buttons, a row's buttons wrapping under its
text) are checked in the stylesheet, a plain tap sends, and
`agent-components.js` writes no markup and calls none of `chat.js`'s
functions.

## `agent-codex.test.js` — a Codex session in the SDK view (crow#1873)

Drives the real SDK view (`agent-view.js`, `agent-tools.js`,
`agent-requests.js`, `agent-composer.js`, `session-header.js`,
`runtime-switch.js`) with a fake `subscribeAgentEvents` and a stubbed rpc, by
replaying the Codex runner's goldens from
`Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/codex-*.json`
(read in place). Coverage, by scenario: `codex-command` — `shell` draws the
typed command row by its kind, with the command, its working directory, its
exit code and its output, a nonzero exit reads Failed with exit code 1, and a
running command streams its output instead of reading as backgrounded.
`codex-multi-file-edit` — one `apply_patch` row per file: Deleted with what it
removed, Edited relative to the worktree with its hunk, Created, a move that
names both paths, and the group's "Edited 3 files +3 −4". `codex-web-search`
and `codex-mcp-call` — the search with its query, an opened page and a search
in one, "server · tool" for an MCP call with its arguments and result, a
dynamic tool's namespace and name, a bare tool's name, and `view_image` as
Viewed. `codex-mcp-task` and `codex-mcp-task-interrupt` — a running MCP task's
progress on its row and its group's header, gone when the call or its turn
ends, and never drawn as output. `codex-subagent` and `codex-plan-update` — `spawn_agent` is a subagent
row, `wait` keeps the generic row, and the plan fills the Tasks panel.
Approval cards are built from contract-shaped Codex requests on the goldens'
items: a Command approval with the command, its directory and Codex's reason,
no Always allow when it isn't offered, and no decline-with-feedback when the
request takes none (Send queues); a File change approval with its file and
diff; an MCP server request with its server and message; a permission's input
as JSON; no plan card for Codex, while Claude's ExitPlanMode keeps its own.
Capabilities: without active steering Send queues, with neither steering nor
queueing nothing is sent mid-turn and Stop stays, and without images as
content there is no attach button and a pasted image isn't taken. The header
shows Tokens and Context, never Est. cost, for turns without `cost_usd`, while
a Claude golden with it keeps Est. cost. The runtime pill follows crowd's
`runtime_switchable`, falling back to Claude Code only for an older crowd.

## `composer-focus.test.js` — the session composer keeps focus (crow#1733)

Drives the real `composer-focus.js` with the SDK view and the Chat view, a fake
`subscribeAgentEvents`, a stubbed rpc and zero-delay timers the test flushes.
Coverage: a mouse click on a reply, the log's empty space, the status line,
the session header (a button in it too), the Artifacts strip's header, Send,
or the image viewer as it closes gives focus back to the composer, with its
caret and text as they were; a click on the log still closes the composer's
open `/` menu. Focus stays put when the click ends with text selected (the
selection survives), lands in a text field or a select, has a
handler that focuses a field, comes from a key (`detail` 0), presses a menu
button, opens a context menu, a dialog, a toggle, the image viewer or the
session switcher, comes from a finger, lands in the sidebar, or lands in a
subagent's thread; on a coarse pointer neither clicks nor keys move it. With
a question open, a click in its panel keeps focus off the composer, a bare
digit still picks and moves nothing, a letter goes to the composer, and from
there Ctrl/Alt+digit picks. The safety nets: a paste on the page lands at the
composer's caret and updates the draft, a pasted file attaches, a paste in
another text field is left alone, ⌘V, Ctrl+V and a printable key move focus
to the composer without being swallowed, and a modifier, a key that types
nothing, Space on a button, typing in another field and an open switcher do
not, nor does Space on the page. After a click gives the composer focus,
↑/↓, PageUp/PageDown, Space, Shift+Space, Home and End scroll the log (by a
line, a page less a line, or to an end, stopping at the top) and leave the
draft and caret alone, until a non-modifier key, Shift+↓, a press in the box,
text arriving or focus leaving ends it; the `/` menu's ↓ stays its own. An
SDK session or a Chat session opened under a context menu leaves focus alone.
The Chat view's composer follows the same rule for clicks, pastes (a
screenshot attaches) and keys; after a click on its log, ↑ in an empty box
scrolls the log instead of recalling the last message, until you click in
the box. A terminal session with Chat off moves no focus. `index.html` and `StaticAssets.swift` both load the script.

## `release-card.test.js` — the release card (crow#2017)

`release-card.js` against what `crowd` sends in each state
(`fixtures/release-cards.json`, which CrowEngine's `ReleaseCardTests` writes and
checks): the four steps with a sign, words and a time each; what it lists before
and after the tag; a repo that publishes, and a tag that starts nothing; the AWS
block with the Inbox's own sign-in controls; no other button that acts; text an
agent wrote drawn as text; redrawing in place; what it says when its data is old
or can't be read; several releases in one session; and the release's one Inbox
entry and its session's row. With the client's own `rpc.js` and a made-up crowd
behind the socket: a change, a stop or a failed read right after an `unchanged`
one; a reconnect; two releases in turn; a login that expires; and a crowd that
has no digest for a release.

With the trial `release.approvals` on (crow#2018, `release-approve.js`): what each
button's dialog lists and sends back; the tag dialog opening on Cancel; a refusal
with its difference; a second click; the countdown, its Cancel, and closing the
page; Hold and Stop; and no button at all with the trial off.

## `inbox.test.js` — the Inbox of open questions and approvals (crow#1714)

Drives the real client against `index.html`'s body with a stubbed rpc that
serves `get-agent-snapshot` per session. Coverage: only waiting SDK sessions
are read (not an exited agent's, a completed session's, a terminal session's
or one with no request), each once with `limit: 1`; an unchanged poll reads
nothing, a row whose request fields changed is read again, and opening the
Inbox (`#/inbox`) or Refresh reads them all. Listing: one card per open
request, oldest first across sessions, each with its kind, its session (which
opens it, as Open session does), its ticket, how long it has waited and when
it was asked; a question's text kept as written (the agent's brief), its
header and options with descriptions, radios or checkboxes, a field for an
answer of one's own, and every question of a request at once; an approval's
command and description, Decline, Approve and the "…" menu. Answering:
`approve` with the session, request and a fresh command id, buttons off and
"Sending…" while in flight, a repeat click ignored, the card leaving and
staying gone until crowd drops the request; Always allow this session; a
failed send keeping the card with its reason. A question: Submit with
nothing picked asks for an answer, a pick marked and replaced, the draft
shared with the session view and dropped once sent, `answer-question` with
the picks, a multi-select's picks and an answer typed in the field (Enter
submits), a named question left unanswered; a field being typed in survives
a poll. A restarted runner's question goes through `send` as "Header: answer"
or is dismissed, and is put away for the session view too. A session whose
read failed stands in with what its row knows and Open session. The count:
the sidebar's rows read Scorecard · Reviews, Scratch · Inbox, Manager
(Scratch · Inbox and no third row without a primary Manager), the Inbox pill's badge and title,
and the phone's ☰ badge and label, both dropping as requests are answered.
The pill
always shows (crow#1987): a terminal session's question counts, on a card that
says what it waits for and opens it, as do an exited agent and a blocked merge
or stuck rebase (one card, a line each); a snoozed session is neither counted
nor listed; and with nothing waiting the board says so. An empty inbox reads nothing and says nothing waits, with no badge; a
question that arrives shows "just now", its wait moves on without a redraw,
and it leaves when answered elsewhere. Failing jobs (crow#1980): one card per
`failing_jobs` entry, shown with no SDK session, with its error as text, how
often it failed, Open job and Open session, gone once crowd stops listing it.
Merge alerts (crow#1982): one card per repo in `merge_alerts`, the same card
while it stands, Open Scorecard, gone once crowd stops listing it.
Dismiss: a merge alert, a failing job and an unreadable release go through
`inbox-dismiss`, a session through a snooze or Finish, and a failure keeps the
card. AWS sign-ins (crow#2014): one card per `aws_waits` entry with the sessions and
steps that wait, Sign in on this Mac only in a local browser, the link and code
only on the page that started the sign-in, Cancel, a failed or refused start,
another account, and a profile that isn't added.
`index.html` and `StaticAssets.swift` both load the script.

## `settings-aws.test.js` — AWS profiles in Settings (crow#2014)

Settings → Integrations → AWS with `rpc` stubbed: the empty state, adding a
profile with its account number, a refused one keeping what was typed, removing
one behind a confirm, names drawn as text, and a remote browser that only reads.

## `settings-releases.test.js` — version URLs in Settings (crow#2016)

Settings → Integrations → Releases with `rpc` stubbed: no URL, allowing one, a
refusal, stopping it, a phone, names drawn as text, an address the recipe
dropped, and a list that can't be read.

## `version-banner.test.js` — version-update banner (#942)

Drives `renderVersionUpdateBanner` / `refreshVersionUpdateBanner` against
mock `localStorage` and `rpc`, with the real `app.css` injected so assertions
use computed style (not just the `hidden` property). Coverage: `[hidden]`
genuinely hides the flex banner, behind/up-to-date toggling, SHA dismiss
surviving a poll, a new SHA re-showing, the `setItem`-throws path with stale
storage, no-SHA session dismiss resetting when a SHA arrives, `getItem` throws
not blocking render or in-memory dismiss, and RPC failure hiding the banner.

## `tui-trace.test.js` — TUI form-factor sampler (CROW-1255)

Drives the real `xterm-addon-crow-tui-trace.js` classifier and HUD wiring.
Coverage: Tauri is desktop even with `visualViewport` (CROW-1045), phone/tablet
are touch/coarse not "has visualViewport", sampler fields (`arrived_at_top`,
`visible_hash`), rAF-coalesced visualViewport, HUD-on without bind sending
zero `tui-sample`/`resize` frames, `not_active` clearing `sessionStorage`, and
playback never `text()`-slurping the streamed GET.

## `brand-mark.test.js` — animated particle crow brandmark (CROW-1469)

Drives the real `brand-particles.js` with a fake WebGL context that records
every call (jsdom has no WebGL). Coverage: 50 `renderSidebar()` calls leave one
WebGL context per mounted mark (sidebar + empty state) and re-append the same
host node; marks hold their first frame until the configured color is known,
and only go `.live` (hiding the `/brand.svg` img) once a frame is drawn; the
sphere → crow formation runs and ends with `uMorph` at 1; `setColor()`
re-uploads the palette and repoints the fallback imgs and the SVG favicon
(`/brand.svg?color=pink`) but never the PNG icon or apple-touch-icon;
`loadUIConfig()` hands `sidebar.brandmarkColor` to the mark; reduced motion
paints one still, formed frame and never re-arms the loop, and turning it on
mid-formation settles on the formed crow; without WebGL no context is requested
and the `/brand.svg` img stays. The Disconnected cover's mark (CROW-1471) is
mounted at boot while the cover is hidden, and each appearance through the real
`syncDisconnectCover()` replays the formation (sphere painted at once, then the
crow) on the same context, three cycles without a new one; a re-sync that
doesn't change visibility doesn't replay; pink recolors it; reduced motion
shows it formed and still; without WebGL its boot-time `/brand.svg` img stays.
On a touch device (`any-pointer: coarse`) no canvas or WebGL context is ever
made, and the static fallbacks stay (crow#1922).

## `motion.test.js` — no CSS animations on touch or with reduced motion (crow#1922)

Applies the matching `@media` blocks of the real `app.css`, `agent-view.css` and
`settings.css` (jsdom evaluates neither these queries nor `!important`) and reads
computed styles. Coverage: desktop keeps its animations; on a touch device and
with `prefers-reduced-motion: reduce` nothing animates, the live "Thinking" label
is solid text, and a working dot has a still ring that an idle one lacks; the
rules use `*`, so new animations are covered too.

## `motion-rest.test.js` — motion rests while nobody is using the window

`motion.js` and the particle marks, with a manual clock, timers and frames.
Coverage: rest on blur, on a hidden page and 30 s after the last input; wake on
focus, input and the pointer over an unfocused window; an endless CSS animation is
held on the first frame of its next cycle (at once if it starts at rest) and goes
on from there, an animation that ends is never held; the crow's formation finishes
and the ball stops at the peak of its beat, and both go on from the held frame.
It also reads the stylesheets: every endless animation must be fully visible at
0%, its resting frame, and none may use `animation-play-state`. jsdom has no Web
Animations, so those are fakes: after changing `motion.js`, check a real browser.

## `run-tests.test.js` — the runner itself

Runs the real `run-tests.js` from a temp folder of tiny tests. Coverage: a test
that exits 1, throws or is killed fails the run and is named in the summary;
its whole output (stderr too) comes after the passing lines; one line per
passing file; running only named files; an unknown name or a bad
`CROW_WEB_TEST_JOBS` exits 2; and with no bundle it says so and still runs.

## Run

Tests must not evaluate a single concern file in isolation: `load-client.js`
concatenates every classic script in `index.html` order (settings.js and settings-*.js optional)
so `let`/`const` bindings stay shared, matching the browser.

```sh
cd Packages/CrowDaemon/web-tests
npm ci                          # once, and again when package-lock.json changes
npm test                        # every *.test.js in this folder
npm test board epics            # only board.test.js and epics.test.js
CROW_WEB_TEST_JOBS=1 npm test   # one file at a time (default: half the CPUs)
node board.test.js              # one file, with its output as it runs
```

`run-tests.js` runs each file in its own node process, several at once. It
prints one line per passing file, then the full output of each failing file,
then a summary. The exit code is non-zero if any file fails.

**Adding a test:** create `<name>.test.js` here; there is no list to add it to.
Files run at the same time, so a test must not use a fixed port or a fixed temp
file name, or depend on how fast it runs.

**The jsdom bundle.** `require('jsdom')` opens about 690 files, which is very
slow on a Mac whose security software checks each one. So the runner first
bundles jsdom into one file with esbuild (`jsdom-bundle.js`), in
`node_modules/.cache/crow-jsdom/`, and points each test's `require('jsdom')` at
it. It is rebuilt when `package-lock.json` or the installed packages change. If
it can't be built, the runner says so and the tests use jsdom as installed.

`package-lock.json` **is** committed (and `npm ci` used in CI) because this suite
now gates every PR — with it ignored, a `jsdom` patch release could turn an
unrelated PR red.

CI runs `npm run test:ci`, which is the same as `npm test`.

> This is a Node-based harness kept separate from the Swift `swift test` suite;
> `node_modules/` here is git-ignored and not part of the app bundle.
