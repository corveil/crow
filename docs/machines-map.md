# The Machines page

One look at what is attached, what is down and where there is room: the window you are in, your machines and Corveil, with a wire for each route and the sessions on each machine.

It is a [trial](trial-flags.md), off until you turn it on:

```bash
crow flag on machines.map
```

**Machines** is then in the sidebar, at `#/machines`. The page only shows. It turns nothing on, and works with one machine and no other trial: **What to do next** at its end says what would add something.

## The map and the list

- **Map**: three columns, with your window, your machines and Corveil. Point at a card or a label, or move to it with Tab, and everything it is wired to lights up. Click it for its details, under the map.
- **List**: the same cards, one under the other. Click one to open its details in place. It is the default on a phone.

Your choice of the two is kept in the browser.

## The wires

Each wire is one route that exists. Its state shows in its dash, and the legend names it.

| Wire | From, to | Its states |
|---|---|---|
| **Local**, **Tailscale** or **Web** | This window, to the Crow that serves it | In use |
| **Tailscale** | This window, to another machine's own page, found with [`machines.tailnet`](tailnet.md) | Ready, in a tab of its own; or Down, when Crow there doesn't answer the machine that serves this page |
| **Check-in** | A machine, to Corveil, with `machines.identity` | Control only, no sessions; No answer yet; or Down |

Two orgs at one Corveil address are one wire. It shows the worse of the two check-ins, and its details name both.

Corveil never carries a session and never calls a machine, so nothing is drawn from it to them.

## The cards

A machine's card has its state, its Crow build, its load while [`machines.picker`](dispatch.md#picking-the-machine) measures it, and how many sessions need you, are stuck, work or sit idle. A machine that both Tailscale and Corveil know is one card.

**This machine's sessions** are the ones in the sidebar. **Another machine's** come from Corveil, and only while `machines.identity` and `machines.fleet` are on at both ends and Corveil's `crow_fleet` switch is on for the org. Reading them also takes a full-access Corveil key on a workspace here: a gateway-only key, the kind Corveil makes by default, can check in and nothing more. Every agent in a workspace can use its key, so weigh that before you widen one. A [machine key](dispatch.md#the-key-it-uses) can't read them either: where one is set, Crow doesn't ask with it, and the sessions aren't known unless another workspace's gateway key can read them. They cover the workspaces that [upload session logs](session-log-collector.md), and were true at that machine's last report.

Corveil knows less of a session than its own machine does, so its state here can differ from the one there:

- **Needs you**: the agent asks something, or the session waits on you for its PR, such as Ship or Hold.
- **Stuck**: the agent is idle, and a merge or a rebase is stuck. Crow there may still be retrying it, or it may need you. Corveil isn't told which.
- A session that is snoozed there, or that needs you for a release or a second PR, doesn't show that here.

Otherwise the card says **Sessions not known**, and the details say why. That is also what you see when Corveil has no session at all for a machine, since an idle machine and one that doesn't send its sessions look the same from here. An old report or load sample isn't shown as the current one.

Tailscale machines that aren't drawn, such as one that is offline or has no Crow, are in a list under the map with the reason.

## What it asks

While the page is open it asks `crowd` every 20 seconds for the tailnet list and this machine's check-ins, both of which `crowd` already has. It asks Corveil for your machines at most once a minute, and only while one of `machines.identity`, `machines.fleet`, `machines.dispatch` or `machines.picker` is on. **Check now** asks all of them at once.

From the CLI, [`crow machines peers`](cli-reference.md#crow-machines-peers) and [`crow machines list --sessions`](cli-reference.md#crow-machines-list) print the same.
