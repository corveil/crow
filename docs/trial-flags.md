# Trial flags

Each new Crow feature that might not stay runs first as a **trial flag**: on for a week, then kept or killed by its owner (crow#1810). The flag says who owns the trial and what it should move, and the verdict is recorded, here and in Corveil.

## The lifecycle

| State | Means | Behavior |
|---|---|---|
| `off` | No trial has started, or it was turned off before a verdict. | Off, except in sessions that override a `perSession` flag to on. |
| `on` | A trial is running. `days_left` counts down to `expires_at`. | On. |
| `needs_verdict` | The trial passed `expires_at` with no verdict. | **Still on.** Expiry never changes behavior under anyone. The flag waits on its owner. |
| `kept` | The verdict was keep. | On. A follow-up makes the behavior the default and deletes the flag. |
| `killed` | The verdict was kill. | Off in every session, whatever their overrides. A follow-up removes the code. |

A flag **waits on a person** when it needs a verdict, or when its trial is within 2 days of expiring. Those flags show on the control room and count as waiting, and Settings → Experimental → Trials badges them.

```bash
crow flag on ci.fullChip                      # start a 7-day trial (--days 1 to 30)
crow flag list                                # where every flag stands
crow flag verdict ci.fullChip kill --note "Nobody looked at it"
```

`crow flag on` on a flag that already ran starts a **new** trial: a new `started_at`, and no verdict yet. `crow flag off` ends a trial. To end one with a record, give the verdict first. Neither loses a verdict already given: it moves to the flag's `earlier_verdicts`, which never change whether the flag is on, so the control room still records it in Corveil. The full verb reference is in [`cli-reference.md`](cli-reference.md#crow-flag-list--on--off--clear--verdict).

## Where things live

- **Definitions are code.** `ExperimentRegistry.all` in `Packages/CrowCore/Sources/CrowCore/Models/ExperimentRegistry.swift` lists every flag as an `ExperimentSpec`: `key` (dotted words, such as `ci.fullChip`), `summary`, `owner` (a GitHub handle, without `@`), `metric`, `scope` and the `issue` that added it. A key that isn't registered can't be turned on: `crow flag` refuses it and lists the known keys.
- **State is config.** `experiments` in `{devRoot}/.claude/config.json`, keyed by flag, holds `enabled`, `startedAt`, `expiresAt`, `verdict`, `verdictAt`, `verdictBy` and `note` for the current trial, and `earlierVerdicts` for trials a restart or `off` replaced ([configuration](configuration.md)). Only `crow flag` and the Trials group write it; a Settings save keeps the stored block.
- **Per-session overrides are on the session.** `Session.experimentOverrides`, set by `crow flag on|off <key> --session <uuid>` and cleared by `crow flag clear`. Only `perSession` flags read it.

## Adding a flag

1. Add a `static let` to `ExperimentSpec` in `ExperimentRegistry.swift` and list it in `ExperimentRegistry.all`:

   ```swift
   extension ExperimentSpec {
       public static let ciFullChip = ExperimentSpec(
           key: "ci.fullChip",
           summary: "Show a CI chip in the session header and on its sidebar row.",
           owner: "dgershman",
           metric: "Times the operator opens GitHub to find out whether a PR has ci:full",
           scope: .global,
           issue: 2007)
   }
   ```

   `ExperimentFlagsTests` fails the build if a spec has no summary, owner or metric, a key that isn't dotted words, or a key registered twice.

2. Gate the behavior on the one read path, with the config (and the session, for a `perSession` flag) you already hold:

   ```swift
   if ExperimentFlags.isOn(.ciFullChip, session: session, in: config) { … }
   ```

   Never read `config.experiments` directly: `isOn` is where a kill beats an override, and an override beats the global state.

3. Ship it off. The trial starts when its owner runs `crow flag on`.

4. After the verdict, the follow-up deletes the flag: keep makes the behavior the default and removes the gate; kill removes the code. Either way the spec leaves the registry. State left in `config.json` for a key no longer registered is ignored.

## Verdicts in Corveil

The control room (`/crow-control-room`) reads `crow flag list` on every run. When a verdict isn't recorded yet, on the current trial or in `earlier_verdicts`, or a link it left pending (an issue or Person not in the graph yet) is due a retry within 7 days, it follows the `crow-flags` surface of the [decision-page reference](../skills/crow-decision-pages/REFERENCE.md), which writes one Corveil **Decision** per verdict: the flag key, the verdict, the note, who decided and when, and the metric, linked to the issue that added the flag. Its external id is `crow:flag:<key>:<started_at>`, so a changed verdict updates the same Decision, and a restarted trial gets a new one. The recorded marks live in `{devRoot}/.claude/crow-flags/recorded.json`, so a second run writes nothing new. With no Corveil MCP server, the step skips and says so; the next run records them.
