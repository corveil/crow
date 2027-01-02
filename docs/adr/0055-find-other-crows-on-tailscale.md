# 0055 — crowd finds your other Crows through Tailscale, and a public descriptor says which Crow answers

- **Status:** Accepted
- **Date:** 2027-01-02
- **Deciders:** @dhilgaertner

## Context

An operator with more than one machine has a Crow on each, and no Crow knows where the others are. Corveil lists the machines but not how to reach them, and every address is typed by hand. A map of the machines, links between them and one sidebar for all of them each need an address first.

Tailscale already connects the machines, names them and gives each an HTTPS certificate for its name. Crow never ran `tailscale` before this.

## Decision

`crowd` reads `tailscale status` once a minute and asks each of the operator's online machines whether it is a Crow, at its tailnet name.

- **The question is `GET /.well-known/crow/machine`,** and the answer has five fields: `version`, `machine_id`, `label`, `build`, `protocol`. It needs no sign-in, because the asker has none yet. So it holds nothing about sessions, repos or the operator.
- **The question carries nothing.** No credential, cookie or id of the asking machine, and no redirect is followed. Most machines asked aren't Crows.
- **A credential is sent only to an address checked right before,** through `TailnetPeerService.verifiedAddress(of:)`: the same Tailscale machine, giving the expected machine id. Records are kept by Tailscale's own id for a machine, because a name can be given to another one.
- **Only the operator's machines are asked:** their own user's and tagged ones, and only macOS and Linux. On a company tailnet, the rest are other people's.
- **Crow reads Tailscale and never changes it.** Setting up `tailscale serve` stays the operator's step.
- **This machine's address is the one `tailscale serve` really sends to `crowd`,** not its tailnet name alone. It goes to Corveil as the heartbeat's `web_url`. No address is better than one that doesn't open.
- **The list is in memory,** since a pass fills it within seconds of a start.
- **It is a trial flag,** `machines.tailnet`, off by default. It covers both asking and answering.

## Consequences

- Two machines find each other with no address typed, and without Corveil.
- Both need the flag on and `tailscale serve` on port 443. One served on another port is missed; its own `crow machines peers` says so.
- Anyone on the tailnet can read a Crow's id, label and build while the flag is on. Requests through Tailscale Funnel are refused. Another public proxy in front of `crowd` passes them on.
- The machine id is a claim, not a secret. With the certificate for the name and Tailscale's id for the machine, it catches an address that changed hands. It doesn't catch a machine that was taken over, so later links between machines need a credential for each pair.
- Tailscale doesn't promise the format of its JSON. A field that goes missing reads as unknown, and an answer that can't be read keeps the last list and says so.
- Two processes start each minute while the flag is on.

## Alternatives considered

- **Addresses from Corveil only.** Needs an account, and Corveil only knows what each machine tells it, which is this same address.
- **Typed addresses.** What this replaces.
- **Tailscale's local API in place of its command.** Faster, but its socket and access differ between the Mac App Store app, the standalone app and Linux.
- **Bonjour.** Finds machines on one network only.
- **The descriptor behind the web password.** Then a Crow would have to send a credential to learn whether it may.
- **Taking the tailnet name as the address without asking Tailscale what it serves.** Corveil would show links that don't open.

## References

- Prior art: T3 Code (MIT) asks for a public descriptor at a well-known path too. No code was taken from it.
- Related ADRs: [0016](./0016-cli-control-plane-parity.md), [0019](./0019-read-only-mcp-server.md)
- Docs: [`docs/tailnet.md`](../tailnet.md)
- Code: `Packages/CrowCore/Sources/CrowCore/Machine/CrowPeerDescriptor.swift`, `TailscaleStatus.swift`; `Packages/CrowEngine/Sources/CrowEngine/TailscaleCLI.swift`; `Packages/CrowDaemon/Sources/CrowDaemon/TailnetPeerService.swift`, `PeerProbe.swift`, `MachineDescriptorRoute.swift`
