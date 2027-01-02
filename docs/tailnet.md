# Crow on Tailscale

- [Open Crow on your tailnet](#open-crow-on-your-tailnet): an HTTPS address for your phone and other machines.
- [Your other Crows](#your-other-crows): finding the Crows on your other machines (trial).

## Open Crow on your tailnet

1. Set a web password, in **Settings → Web access** or with `crow web-password set`.
2. Turn on **Tailscale** there, or run `crow tailscale on`.

Crow then has an address such as `https://macbook.example.ts.net`, which only your tailnet reaches. `crowd` sets it up with `tailscale serve`, opens it every 30 seconds to check that it reaches this Crow, and sets it up again when it is gone. The reasons for each rule are in [ADR 0056](adr/0056-crow-sets-up-tailscale-serve.md).

- **It needs a web password.** Without one the switch can't be turned on. When you remove the password, the address goes too, also for MCP clients with a token, and comes back once you set one.
- **It needs HTTPS certificates on the tailnet.** If they are off, Crow links to [the page that turns them on](https://login.tailscale.com/admin/dns).
- **It never takes another app's port.** Crow uses 443, or 8443, 9443 or 10443 when something else has it. On another port than 443 the address works in a browser and for MCP clients, but [your other Crows](#your-other-crows) don't find this one. To move it, free port 443 (`tailscale serve status` shows what has it), then turn the switch off and on.
- **Trust the other apps on this machine's tailnet name.** Their pages can't open Crow, because the port makes them another origin. But browsers don't keep cookies apart by port, so a browser signed in to Crow also sends its sign-in cookie to any other HTTPS app on that name, whichever port each has. An app that reads the cookie could use it to sign in to Crow. An app on a path of Crow's own address, such as `/grafana`, is worse: its pages can do in Crow what you can. Crow never puts itself beside one, but keeps an address where one is there already, and says so.
- **It is for one tailnet,** the one the machine was on when you turned it on, or the first one after if Tailscale was off. On another, such as your work account, Crow sets nothing up. To use it there instead, turn the switch off and on. A route left on the first tailnet is removed when the machine is there again.
- **It is never public.** Crow doesn't run `tailscale funnel` and doesn't use a port it opens. If you open Crow's port with Funnel later, Crow tells you and changes nothing.
- **It stays when Crow stops or restarts.** Turn the switch off to remove it. Only Crow's own route goes.
- **You change it on the machine itself,** in a browser there or with `crow`. A remote browser shows the state.

If you ran `tailscale serve --bg 8787` yourself, turning the switch on keeps that address.

`crow tailscale status` prints:

```json
{"version": 1, "enabled": true, "password_set": true, "state": "ok", "reason": null,
 "message": "https://macbook.example.ts.net:8443 reaches this Crow", "fix": null,
 "url": "https://macbook.example.ts.net:8443", "port": 8443,
 "port_note": "https://macbook.example.ts.net:8443 isn't on HTTPS port 443, the only port other Crows look on. …",
 "shared_note": null, "checked_at": "2027-01-02T15:04:05Z"}
```

| `state` | Meaning |
|---|---|
| `off` | Off. `url` is set when `tailscale serve` sends an address here anyway |
| `checking` | Set up, and no answer yet. The first certificate can take a minute or two |
| `ok` | `url` reaches this Crow |
| `problem` | `reason` and `message` say what, and `fix` what to run or open. Crow tries again by itself |
| `removing` | Off, but the route couldn't be removed yet. Crow tries again by itself |

| `reason` | Meaning |
|---|---|
| `no_password` | The web password was removed |
| `not_loopback` | `crowd` listens on an address `tailscale serve` can't send to |
| `not_installed`, `not_connected` | Tailscale is missing, or not connected |
| `other_tailnet` | The switch was turned on for another tailnet than the one the machine is on |
| `https_off` | The tailnet gives out no HTTPS certificates |
| `no_free_port` | Other apps have all four ports |
| `port_taken` | Another app has Crow's port now |
| `funnel` | Tailscale Funnel opens Crow's port to the internet |
| `not_permitted` | Linux: run `sudo tailscale set --operator=$USER` once |
| `no_answer` | This machine gets no answer at the address. Try another device |
| `wrong_answer` | Something other than this Crow answers there |
| `tailscale_failed` | A `tailscale` command failed, or printed something Crow can't read |
| `config_failed` | `machine.json` couldn't be saved |

`port_note` is set when the address isn't on port 443, and `shared_note` when another app is on a path of it.

## Your other Crows

Crow can find the other machines on your tailnet that run Crow, with no address typed anywhere. `crow machines peers` lists them.

It is a [trial](trial-flags.md), off until you turn it on, **on each machine**:

```bash
crow flag on machines.tailnet
```

It needs no Corveil. The [Machines page](machines-map.md) draws the same list as a map. Why it works this way is in [ADR 0055](adr/0055-find-other-crows-on-tailscale.md).

### Set up a machine to be found

1. Set a web password, so the address can be used: `crow web-password set`.
2. Turn on the [Tailscale switch](#open-crow-on-your-tailnet): `crow tailscale on`. The address has to be on port 443, which Crow takes when it is free.
3. Turn the trial on there.

`crow machines peers` on that machine then shows its own address as `this_machine.web_url`, and a `hint` while something is missing.

### How it works

Once a minute `crowd` runs `tailscale status --json` and `tailscale serve status --json`. It then asks each of your online Macs and Linux machines one question, `GET https://<tailnet name>/.well-known/crow/machine`:

- **A Crow** is asked every minute.
- **Anything else** is asked again after ten minutes, when it comes back online, or when you run `crow machines peers --refresh`.
- **Phones, Windows machines and other people's machines** aren't asked. Yours are the machines of your own Tailscale user, and tagged ones, which belong to no user. On a machine that is itself tagged, every machine of the tailnet counts, except those shared from another one.

The list is in memory. A Crow that goes away stays in it, with `reachable: false`, until `crowd` restarts or the machine leaves the tailnet.

### The public descriptor

`GET /.well-known/crow/machine` answers with no sign-in:

```json
{"version": 1, "machine_id": "BBBB0000-0000-4000-8000-0000000000B1", "label": "Mac mini",
 "build": "1.2.3+abc1234", "protocol": 1}
```

| Field | Meaning |
|---|---|
| `version` | The shape of this object. A new field doesn't change it, and readers ignore fields they don't know. A change that an old reader would misread gets a new path |
| `machine_id` | The [machine id](configuration.md#machine-identity), a UUID |
| `label` | The machine's label, or its short host name |
| `build` | Crow's version and commit |
| `protocol` | What this `crowd` speaks to another `crowd`. 1 is this descriptor and nothing more |

Anyone who can open the address can read these five fields, so nothing else goes in. It is a 404 while the trial is off (except for `crowd`'s own check of its address, which carries a random value that stops working once `crowd` has its answer), for a host that connects directly and not through a proxy on the machine, and for a request from the public internet through Tailscale Funnel. Another public proxy, such as ngrok, does pass it on.

### The list

`crow machines peers` and the `machines-peers-get` RPC print:

```json
{"version": 1,
 "flag": {"key": "machines.tailnet", "on": true},
 "tailscale": {"state": "Running", "error": null, "checked_at": "2027-01-02T15:04:05Z"},
 "this_machine": {"machine_id": "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F", "label": "MacBook", "build": "1.2.3+abc1234",
                  "protocol": 1, "node": "macbook", "web_url": "https://macbook.example.ts.net", "hint": null},
 "peers": [{"machine_id": "BBBB0000-0000-4000-8000-0000000000B1", "label": "Mac mini", "build": "1.2.3+abc1234",
            "protocol": 1, "web_url": "https://mac-mini.example.ts.net", "node": "mac-mini", "node_id": "nAbC123CNTRL",
            "os": "macOS", "owner": "you@example.com", "online": true, "reachable": true, "path": "direct",
            "last_seen_at": null, "last_ok_at": "2027-01-02T15:04:05Z", "last_error": null}],
 "others": [{"node": "nas", "os": "linux", "online": true, "reason": "not_crow", "error": null}]}
```

- **`peers`** has each machine id once, and never this machine's. `node_id` is Tailscale's id for the machine, which [a later link](#before-a-credential-is-sent) needs. `reachable` means online, and the last question got a good answer. `online`, `owner`, `path` and `last_seen_at` are Tailscale's; `path` is `direct` or `relayed`, and null while no traffic flows.
- **`others`** are your machines that aren't in `peers`, each with a `reason`:

  | `reason` | Meaning |
  |---|---|
  | `offline` | Tailscale says it is offline |
  | `not_asked` | Its turn hasn't come yet |
  | `no_answer` | Nothing answered over HTTPS on port 443; `error` says why |
  | `not_crow` | Something else answered, or a Crow with the trial off |
  | `duplicate_machine_id` | Another machine gave the same id, so Crow can't tell whose it is and lists neither. A cloned disk image does this, and so does a machine added to Tailscale again: remove its old entry there |
  | `this_machine_id` | It gives this machine's own id |

- **`tailscale.state`** is Tailscale's own word (`Running`, `Stopped`, `NeedsLogin`), or `not_installed`. After a failed read, `error` is set and the last list is kept.
- **`version`** is raised only for a change that a reader of the old shape would misread.

### The address in Corveil

While `machines.identity` is on too, the [heartbeat](session-log-collector.md#machine-identity-and-heartbeat-crow1821) carries this machine's address as `web_url`, which Corveil shows only to the machine's owner. It is sent only when `tailscale serve` sends HTTPS traffic for the whole site to `crowd`'s port. Otherwise, and with the trial off, it is left out, and Corveil forgets it.

### Before a credential is sent

Finding machines sends no credential, and nothing in Crow sends a peer one yet. A machine id is public, so any machine on the tailnet can claim another's, for example while that one is asleep. The list is therefore only what machines say about themselves.

Code that will send a credential must:

1. Let you accept one machine, and store its `machine_id` and `node_id` from the list with the credential.
2. Take the address from `TailnetPeerService.verifiedAddress(of: machineID, on: nodeID)` each time. It reads Tailscale again for the address that machine has now, asks there again, and gives the address only when the Crow there gives the accepted machine id.
3. Send the credential to that address only, and follow no redirect.

`node_id` is Tailscale's own id for the machine. Another machine can take its name, but not this id. A machine added to Tailscale again gets a new one, so you have to accept it again.

This doesn't catch a machine of yours that someone took over. A credential for another machine should therefore be good for that one machine.
