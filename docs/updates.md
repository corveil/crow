# Updating Crow, and going back

Crow can update itself where it was built from source, with a trial start and a way back. It can also tell you which of your machines run an old build. Why it works this way is in [ADR 0058](adr/0058-update-with-a-trial-and-a-way-back.md).

## Which build each machine runs

```bash
crow machines builds
```

**Settings → About → Your machines** shows the same list: each machine's version, commit, the commit's date, and how many commits it is behind `main`. When another machine is behind and its build is more than a week old, a line at the top of Crow says so.

A machine is in the list when it is on your tailnet with [`machines.tailnet`](tailnet.md) on, or registered in Corveil. A machine on your tailnet that can't say which build it runs is named below the list: there is no Crow there, or one that is too old or not set up to answer. Look on that machine: `crow version check`.

## Update this machine

```bash
crow update start --wait
```

or **Settings → About → Update Crow**. Crow:

1. gets the newest `main` into a clone of its own and builds it, at low priority. This takes minutes, and Crow keeps working;
2. goes away for about a minute, copies its state, and starts the new build on trial;
3. keeps it if it can read the state and answers, and goes back if not.

Sessions keep running: terminals and SDK agents don't depend on `crowd`. An agent that talks to `crowd` while it is away waits or tries again.

It needs what building Crow needs (`git`, `make`, Swift, and `npm` for the agent runtime), and about 8 GB free the first time. `crow update status` shows where it is, and the build's output is in the file it gives as `log`.

- `--commit <hash>` updates to another commit of `main`.
- `--build <folder>` tries a build you made yourself, such as `.build/debug` in a worktree.

The folder you built Crow in isn't touched. When you build there again, that build runs at the next start.

It can't update a **Crow app from a release** (download the new one), and it doesn't rebuild the desktop window itself.

## When Crow goes back by itself

- The new build doesn't start, ends, can't read the state, or doesn't answer on trial. The state is put back exactly as it was.
- In the 10 minutes after its trial, it crashes, hangs or doesn't finish starting. What happened since the update is kept.

`crow update status` and Settings → About say what happened and why.

## Go back yourself

```bash
crow update rollback --wait
```

or **Settings → About → Roll back**. It works at any time after an update, with no network. What happened since is kept: Crow takes back only what the newer build changed in its files. If the older build still can't read one, it gets the copy from the update, plus the sessions, workspaces and jobs added since. `notes` in `crow update status` then says what was lost.

If Crow doesn't run at all, the command writes the rollback down, and Crow does it at its next start.

If even `crow` doesn't start, move `active.json` away from the `update` folder (below). The build you launch then runs. It gets no help reading newer files that way, so copy `store.json` and `config.json` from the newest folder in `update/snapshots/` first if it is older than the one that ran.

## Where things are

Everything is in `update/`, beside `store.json`: `~/Library/Application Support/crow/update` on a Mac, `~/.local/share/crow/update` on Linux.

| | |
|---|---|
| `record.json` | the last update or rollback |
| `active.json` | the build that runs, and the one before it |
| `builds/` | the builds, the newest five |
| `snapshots/<id>/before` | the state when that update began. It holds `config.json` with its keys, so only you can read the folder |
| `source/` | Crow's clone. You can delete it; the next update gets it again |
| `build.log` | the last build's output |

## Another machine

Crow can't yet be told from one machine to update another. Run `crow update start` there, over SSH for example.
