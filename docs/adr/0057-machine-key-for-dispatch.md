# 0057 — crowd dispatches with a key of its own, and no agent ever holds it

- **Status:** Accepted
- **Date:** 2027-01-02
- **Deciders:** @dhilgaertner

## Context

[Dispatch](../dispatch.md) lists, claims, completes and sends Crow sessions through Corveil. Corveil refuses a gateway key there, so a workspace whose machines dispatch needs a full-access key. Crow has one key per gateway, and it exports that key to every agent in the workspace. An agent's environment is easy to print, and a full-access key reads and changes the whole org. So the one feature made every agent in the workspace a place the org's key could leak from.

Corveil is getting a **machine key**: it may only list, claim, complete and send its owner's own Crow sessions, list their machines, and say whose key it is. It can still start a session on its owner's machines, so it can't simply replace the key the agents get.

## Decision

A workspace's gateway can hold a second key, its machine key. `crowd` sends it on the dispatch calls and nowhere else.

- **It is stored beside the gateway key,** as `gateway.machineKey` in `config.json`: one per workspace gateway, as the key or an `op://` reference, like the keys Crow already keeps. A machine key belongs to one Corveil and one org, and so does a workspace's gateway ([ADR 0020](0020-first-class-corveil-integration.md)). One per Corveil connection would leave out every gateway entered by hand.
- **It is not one of the gateway's headers.** Every header is exported to the agents. Nothing that builds an agent's environment, settings, arguments or prompt reads this field, and a test compares each of them with and without it.
- **Dispatch has its own destination type,** `DispatchDestination`. The heartbeat, the live-session push and log uploads keep `MachineHeartbeatService.Destination`, which has only the gateway key. The compiler keeps the two apart.
- **No machine key set: nothing changes.** Dispatch uses the gateway key, full-access or not, with the same destinations as before.
- **A machine key that is set is the only key dispatch uses.** If Corveil refuses it, if 1Password can't read it, or if the stored value isn't a machine key, dispatch for that workspace stops and says why. It never goes back to the gateway key by itself: that would hide that the narrow key does nothing. Another workspace's key never claims its runs either.
- **It must be the gateway's org, and an unknown org stops dispatch.** A run queued in one org must never start in another org's workspace, so `crowd` asks `whoami` whose key it is before it takes or sends anything, and compares that with the gateway's org. The Corveil connection knows that org for a gateway it made. For one entered by hand nothing does, because Corveil answers `whoami` for a machine key but not for a plain gateway key. There the operator confirms it once, as an org id, with `crow gateway machine-key confirm-org` (`gateway.machineKeyOrg`), and until then `crowd` takes and sends nothing. The confirmation describes the gateway, so it outlives a new machine key and goes when the gateway's key or address changes.
- **It stays with its Corveil.** Editing a gateway or rotating its key keeps the machine key. A new base URL removes it, and the answer says so.
- **No read returns it.** Not `gateway get --reveal`, not `get-config`, not the browser. `gateway get` says only that one is set. It is written only on the machine `crowd` runs on.
- **Redaction knows the whole `crv_` family** and not just `sk-citadel-`, in transcripts, in the activity an MCP client reads, in the live-session push, and in every line `crowd` logs. A stored key is also redacted by value.

## Consequences

- Once every workspace that dispatches has a machine key, its gateway key can be a plain gateway key, and no agent's environment holds more than that.
- An agent still runs as the operator's own user, so one that goes looking can read `config.json`. An `op://` reference keeps the key itself out of that file.
- There is one more secret to create, replace and revoke. Connect can't create one yet, so the operator makes it in Corveil and pastes it in.
- Revoking the key stops its next call. It doesn't stop a run it has claimed: Corveil gave that run a token of its own.
- A gateway entered by hand needs one more step, and the check is then as good as the operator's answer. Crow can't see another org's gateway key being put behind the same `op://` reference, or a key edited into `config.json` by hand.
- On an older Corveil every machine key is refused, with a message that says it may be too old.

## Alternatives considered

- **A narrower gateway key that may also dispatch:** it would still be in every agent's environment, and it could start sessions on the operator's machines.
- **Another header on the gateway, left out of the exports:** each place that exports headers would have to remember to skip it.
- **Swap the key in the shared destination:** the heartbeat and the live-session push would send a key Corveil refuses on those calls.
- **One machine key for the whole machine, in `machine.json`:** it can't cover two orgs or two Corveils.
- **Only warn when the gateway's org is unknown:** work from one org could then start in another's workspace without anyone noticing.
- **Learn the org from the machine registry:** the id Corveil gives this machine when the gateway key registers it would also show in the machine key's list of machines, if both are one org's. It proves more, but it needs the heartbeat on, and it refuses a gateway key a team shares.
- **Try the gateway key when the machine key is refused:** a revoked key would go unnoticed, and the full-access key would stay in use.

## References

- Related ADRs: [0020](0020-first-class-corveil-integration.md), [0030](0030-codex-through-the-workspace-gateway.md), [0012](0012-tests-never-touch-live-data.md)
- Docs: [Dispatch, "The key it uses"](../dispatch.md#the-key-it-uses)
- Code: `Packages/CrowDaemon/Sources/CrowDaemon/DispatchDestination.swift`, `Packages/CrowCore/Sources/CrowCore/Machine/CorveilMachineKey.swift`, `Packages/CrowCore/Sources/CrowCore/LogSync/TranscriptRedactor.swift`
- Tests: `MachineKeyDispatchTests`, `MachineKeyIsolationTests`, `CorveilMachineKeyTests`
