# 0054 — crowd posts an agent's last reply to a webhook, and the agent isn't told

- **Status:** Accepted. Amendment "a session that needs you" proposed, awaiting approval
- **Date:** 2026-12-29
- **Deciders:** @dgershman

## Context

The operator wants a finished session to notify something outside Crow: a Slack channel, Discord, a bot. Asking the agent to do it is unreliable, because it may forget, and it puts the address, which is a secret, in the agent's context.

Where a reply should go differs. One bot may get everything, while one repo or one session goes somewhere else.

## Decision

`crowd` posts the agent's last reply when the agent finishes a turn.

- **Done is a finished turn,** the moment Crow shows the session as Done. Not a merged PR, and not a session set to completed. An interrupted or failed turn sends nothing, unless its harness reports it as a finished one, as OpenCode's terminal sessions do.
- **It starts from the finish event, not from polling.** For a terminal session that is its `Stop` hook, whose payload has the reply (`last_assistant_message`). For an SDK session it is the change to Done, and the reply is read from the event store. If a harness doesn't report the reply, the message is sent with `response: null`.
- **Webhooks have names, and routes choose one.** A route is the default, or is for a workspace, a repo or a session. The nearest one wins and replaces the wider ones, so a finished turn goes to at most one webhook. `off` is a route too: it silences a repo under a default.
- **A Manager follows only its own route.** It finishes a turn at every message the operator sends, so a default meant for work sessions would post each of its replies.
- **The agent isn't told.** Nothing about webhooks is in a prompt, the environment, a hook's output, the session's record, `config.json` or an MCP tool. What the webhook answers is read for its status code only, so it can't reach the agent either.
- **Addresses and header values live in `webhooks.json`,** readable only by the user. No reply returns them: the host and the header names are what a client sees.
- **Only the machine itself can add or change a webhook.** `webhook-set` is local-only, because it takes a secret and decides where `crowd` sends requests. A signed-in browser elsewhere can choose routes among the stored ones.
- **Addresses are `https://`,** or `http://` to this machine. Redirects aren't followed: one would hand the reply and the headers to an address nobody entered.
- **It is a trial flag,** `session.webhooks`, off until its owner turns it on. Webhooks and routes can be set up and tested while it is off.

## Consequences

- Any receiver works through the JSON format. Slack's and Discord's own webhooks work without one in between.
- An agent's reply leaves the machine. It can hold code or a secret the agent printed.
- A failed delivery is retried three times over about a minute, in memory. A restart of `crowd` in that minute loses it.
- "The agent isn't told" is not "the agent can't find out". Agents run as the operator's user, so one that goes looking can read `webhooks.json` or run `crow webhook list`, as with gateway keys.
- A harness whose `Stop` hook doesn't fire sends nothing.

## Amendment: a session that needs you

**Status of this amendment:** proposed, awaiting approval.

An agent outside Crow that works for the operator had to poll to notice a question, an approval or a merge that waits. So `crowd` also posts `session.needs_you` when a session begins to wait on the operator.

- **What counts is `needs_you`,** the list the sidebar and the Inbox already show ([the four sections](../automation.md#the-sidebars-four-sections)). Nothing is worked out a second time.
- **Each reason is sent once, when it appears.** One that goes away and comes back is new. A snoozed session sends nothing.
- **It starts from `crowd`'s own state as it changes,** not from a hook, because most reasons have none. Two changes within half a second count as one, so a terminal agent's second question right after its first can be missed.
- **What waited before `crowd` started is not news.** The first 30 seconds set the baseline, and the first three minutes for reasons that come from a PR.
- **The same route and the same flag.** A receiver that wants one kind reads `event`.

## Alternatives considered

- **Telling the agent to call the webhook.** Not reliable, and the address would be in its context.
- **A hook in each worktree's settings.** The agent can read and edit those, and each harness needs its own.
- **Every matching route sends.** Pinning a session to another webhook would then need a second step to silence the default, which is the case the operator described.
- **Routes in `config.json`.** Every settings client reads that file whole, and a Settings save rewrites it.

## References

- Related ADRs: [0016](./0016-cli-control-plane-parity.md), [0053](./0053-web-push-from-crowd.md)
- Code: `Packages/CrowDaemon/Sources/CrowDaemon/WebhookService.swift`, `WebhookStore.swift`, `WebhookRPCHandlers.swift`, `Resources/web/webhooks.js`; `Packages/CrowCore/Sources/CrowCore/Models/SessionWebhook.swift`; `AppState.onAgentDone`
