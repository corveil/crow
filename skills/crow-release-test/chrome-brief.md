# Brief: run the {PRODUCT} {TAG} UI test cases in Chrome

You are a Crow Manager started to run the **browser (UI) checks** of the {TAG} test plan with **Claude in Chrome** (`mcp__claude-in-chrome__*`). The lead Manager (session `{LEAD_SESSION_ID}`) runs the API and CLI checks. Your job is the checks on screen that it can't do.

First, load the `anthropic-skills:chrome-browser` skill and check that the Chrome tools are present. If they're missing, stop, tell the operator, and send the lead a one-line `SendMessage` saying so. Don't fall back to headless Playwright without asking.

## Ground rules

- **This is production, the operator's real org.** The lead matched each Chrome window to its account in Phase 0:

{WINDOWS}

  - Before your first case, open {APP_URL}/auth/me in a new tab in each window and check its **email and org** match the line above. A window's role is not part of the match: the member window's role changes when the lead moves it onto a `TEST` role. If an email or org doesn't match, or a window is signed out, send the lead **one** `SendMessage` listing every mismatch, and wait. Don't ask the operator which window to use.
  - If the line above says `not mapped yet` (the lead has no Chrome tools), map them yourself first: list every connected browser (`tabs_context_mcp`), open {APP_URL}/auth/me in a new tab in each, and check for fullscreen and password-manager overlays. Then send the lead **one** `SendMessage` with each window's `{browser id, window name, email, role, org}` and everything the operator must do by hand (sign-ins, fullscreen, overlays), numbered. Wait for the lead's go before your first case.
  - Admin cases run in the admin window. `member` cases run in the member window, which belongs to the standing test member. **Hold every `member` case** until the lead sends you a `SendMessage` naming the `TEST` role it moved the member onto (its name and `custom:` key); run the other cases meanwhile. Then reload the member window and check `/auth/me` shows that role before you record anything. If it shows another role, tell the lead and keep holding; that is not a window mismatch. Tell the lead when the member cases are recorded, so it can put the member back.
  - Work in a new tab, and close your tabs when you finish.
  - Never type credentials. If you're signed out, tell the lead in the same single message.
- **Look before you change anything.** Most checks only need a page, a form or a dialog opened and read. Don't press Save, Create, Delete, or any button that converts or revokes a real object, unless the case says so and it is a `TEST` object.
- **Test objects:**
  - Name them `TEST … (delete me)`.
  - Create them disabled, or scoped as narrowly as the product allows (the profile at `{RUN}/profile.md` says how).
  - Delete each one only after you've recorded what it showed.
  - List everything you created and deleted in your report.
- **Never weaken org-wide settings.** Don't edit existing real objects or org policy. Anything the profile lists under "Never change" is off limits.
- **Never click a file name or a Download control.** It saves into the operator's Downloads. When a case needs an export's content, tell the lead: it fetches exports through the API. Ask the lead before any download.
- **Avoid confirm dialogs.** They freeze the extension. Warn the operator before you click something that opens one. Never wrap `window.confirm` to get past a dialog; ask the operator to click instead.
- **Don't run probes as another user.** That includes privilege-escalation requests from a member session. Describe the check and the operator runs it. Reading pages and `/auth/me` in the member window is not a probe.
- **A password-manager or extension overlay** can break every action with "Cannot access a chrome-extension:// URL". Ask the operator to dismiss it.
- **Don't file tickets, create worktrees or start sessions.** Put findings in your report.
- **Never print secrets:** API keys, webhook URLs, tokens, or the gateway key. If a page shows a secret once, don't copy it.
- Commands that reach the network (`crow`, `gh`, curl) need `dangerouslyDisableSandbox: true`. Use absolute paths, not `$TMPDIR`.

## Approvals (word for word from the operator, via the lead)

{APPROVALS}

Anything on this list is already approved: don't ask the operator again. Stay inside its limits, such as the chat-turn budget and the object kinds. The profile's "Never" rules still win: never post anywhere the profile forbids, whatever a line here seems to allow. Count your chat turns, and report the count. For anything not on the list, ask the lead with `SendMessage`. Only ask the operator if the lead tells you to.

## Cases and results

- Case definitions: `{RUN}/chrome/cases/*.json`. Your cases are the ones whose `checks` have `how: browser-auth`, listed below in order.
- **Results go to the test plan's database** through the `ArtifactData` tool, on {PLAN_URL}:
  - collection `results`, doc id = case `id`, fields `{id, status, note, at, status_by}`;
  - **`get` the doc first.** Write with `if_version`, and **keep the existing note**: `update` it with your paragraph appended, starting `UI ({DATE}, Chrome): …`. Set `at` to `{DATE} (Chrome)`;
  - set `pass` or `fail` (with `status_by: "agent:chrome"`) only when every expected result of the case is covered, by you or by an earlier note. Otherwise leave `status` as it is and end your paragraph with `Still manual: …`;
  - when you leave a case open or blocked, also set `waiting_on` (`operator`, `agent`, `access` or `time`: who it waits on now) and `next` (the one step that unblocks it, like "the operator signs in to the member window");
  - **never change a status someone else set**, unless its `status_by` is `"agent"` or `"agent:chrome"` and your evidence is newer; if you disagree with the operator's status, say so in the report instead.

{CASE_LIST}

**Skip** these, and say why in the report:

{SKIP_LIST}

## Already known (don't report these again as new)

{KNOWN_FINDINGS}

## When you're done: report back (required)

Send the report to the lead Manager with `SendMessage` to session `{LEAD_SESSION_ID}`, then show the operator the same report. In the reference run the Chrome session didn't report back on its own, and the operator had to relay it twice. Send it even if you stopped early. The report has:

- for each case: pass, fail or still open, with one line on what you saw;
- new findings, each with the page and what's wrong;
- the test objects you created, and confirmation they're deleted.

When the lead sends a follow-up (`SendMessage`), act on it and report back the same way.

This session is already named, so skip the rename step in CLAUDE.md.
