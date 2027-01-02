# 0056 — crowd sets up `tailscale serve` itself, and touches only its own route

- **Status:** Accepted
- **Date:** 2027-01-02
- **Deciders:** @dhilgaertner

## Context

Crow is opened from another device through an HTTPS proxy, and `tailscale serve` is the one most people use. The operator ran it by hand, and nothing noticed when its route was gone. [ADR 0055](./0055-find-other-crows-on-tailscale.md) needs the same address, and said that Crow reads Tailscale and never changes it.

`tailscale serve` has traps. It replaces what the root of a port opened without a word. Without HTTPS on the tailnet it prints a link, and then ends well or waits. `off` without a path takes every app's path on the port. It also ends Funnel on the port it writes to.

## Decision

Settings → Web access has one switch, **Tailscale** (`crow tailscale on`), off by default. While it is on, `crowd` keeps one `tailscale serve` route to itself. This changes one line of ADR 0055: Crow changes Tailscale's setup only for this route, and only while the switch is on.

- **No web password, no address.** The switch can't be turned on without one. When the password is removed, so is the route.
- **A port another app uses is never taken.** `crowd` takes 443, else 8443, 9443 or 10443. A port counts as used when any path on it opens something else, since a page there would share Crow's origin and the signed-in browser. The exception is a port whose root is Crow's already, because the operator set it up by hand or the app's path came later: `crowd` keeps it, since removing it would break an address in use, and Settings, the CLI and `crow machine doctor` say which app shares it. Also used is a port an app listens on without `tailscale serve`, and a config that can't be read.
- **Another port is another origin.** The WebSocket, upload and secret routes compare the page's port as well as its host, so the app on 443 can't open Crow's terminal on 8443. Cookies can't be kept apart by port ([RFC 6265 §8.5](https://www.rfc-editor.org/rfc/rfc6265#section-8.5)): a browser sends `crow_session` to every HTTPS app on the machine's tailnet name, also when Crow has 443. An app that reads it could sign in to Crow with it. Settings says so when Crow isn't on 443, and the docs do in every case.
- **It is for one tailnet,** the one it was turned on for. Tailscale keeps what a machine serves apart per account, so after a switch to a work account Crow's port there looks free. `crowd` sets nothing up there and says so. It keeps one record per tailnet, and drops it only when the route on that tailnet is gone.
- **It stays on its port.** If another app takes that port later, `crowd` says so and doesn't move by itself: bookmarks, Home Screen apps and push belong to an address. Turning the switch off and on picks again.
- **What Tailscale has afterwards counts,** not how the command ended.
- **The address is checked by machine id.** `crowd` opens it every 30 s and asks for the descriptor of ADR 0055. With `machines.tailnet` off, the descriptor answers only that one question, which carries a random value that stops working once `crowd` has its answer, within 5 seconds. So the switch shows nobody the machine id.
- **It repairs only a route that is its own or gone.** `machine.json` has the switch, its tailnet, and for each route the HTTPS port and the port `crowd` listened on, saved before the route is made. Not `config.json`: a copied config would open the second machine too, as for the dispatch opt-in.
- **Never public.** `tailscale funnel` isn't run, and a port that Funnel opens isn't used. Funnel turned on later for Crow's port is reported and left.
- **The route stays when `crowd` stops.** A restart or an update doesn't drop the address, and the next `crowd` takes care of it.
- **Changing the switch is local-only,** like the password. A signed-in remote browser sees its state.

## Consequences

- One click gives the phone and the other machines an address that keeps working.
- A reverse proxy of your own on another port than 443 has to send that port in `X-Forwarded-Host`, as `tailscale serve` does. Without it Crow refuses the page's WebSocket.
- On another port than 443 the address works, but other Crows don't find this one. Settings and the CLI say so.
- While the address works, `crowd` makes one web request to itself every 30 s and starts two `tailscale` processes every five minutes. Off, nothing runs, except one `tailscale status` every 30 s while a route on another tailnet waits to be removed.
- While `crowd` is down the address answers with an error. Another program that takes `crowd`'s port meanwhile would be open to the tailnet.
- On Linux, Tailscale takes changes only from root or its operator. Crow shows the command that sets the operator, and doesn't use `sudo`.
- A machine that can't resolve its own tailnet name fails the check though others can open the address. The message says to try another device.
- Removing the web password also takes the address from MCP clients that use a token.

## Alternatives considered

- **Show the command and let the operator run it.** What this replaces. Nothing checks or repairs it.
- **Ask which port to use.** One more decision, for something `crowd` can find out.
- **Share port 443 with another app's paths.** It keeps discovery working, but the other app's pages would have Crow's own origin and could act as the signed-in operator.
- **Take over a route whose app isn't running,** as T3 Code does. That app may only be stopped.
- **Remove the route when `crowd` stops,** as T3 Code does. `crowd` restarts often, and a crash would leave it anyway.
- **Turn the public descriptor on with the switch.** Simpler, but it would show the machine id, label and build to the tailnet without anyone asking for that.

## References

- Prior art: T3 Code's `packages/tailscale` (MIT). The rules for whose a port is, and for when to write, are ported from it; the notice is in `TailscaleServe.swift`.
- Related ADRs: [0055](./0055-find-other-crows-on-tailscale.md), [0016](./0016-cli-control-plane-parity.md)
- Docs: [`docs/tailnet.md`](../tailnet.md)
- Code: `Packages/CrowCore/Sources/CrowCore/Machine/TailscaleServe.swift`; `Packages/CrowEngine/Sources/CrowEngine/TailscaleCLI.swift`; `Packages/CrowDaemon/Sources/CrowDaemon/TailscaleServeService.swift`, `MachineDescriptorRoute.swift` (`SelfCheck`)
