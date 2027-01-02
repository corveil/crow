# 0056 — An update is tried before it is kept, can always be undone, and is asked for from the machine itself

- **Status:** Accepted
- **Date:** 2027-01-02
- **Deciders:** @dhilgaertner

## Context

A machine nobody sits at keeps the Crow it was set up with. Nothing says that it is old, and features that need two machines are silently missing on it. Updating means a pull, a build and a restart by hand, on that machine.

Doing it from elsewhere has a worse failure than being old: a build that doesn't start leaves an unattended machine without Crow until somebody gets to its keyboard. So going back matters more than updating.

Two facts make going back hard. A newer build may change `store.json`, `config.json` or the SDK event store so that the older one can't read them. And an older `crowd` that can't read `store.json` starts with an empty one.

## Decision

**Show it.** `crow machines builds`, Settings → About and the banner list each machine's build and how far behind `main` it is. They join what machines already say: the answer on Tailscale ([0055](./0055-find-other-crows-on-tailscale.md)) and the heartbeat in Corveil.

**Update in steps that each can be taken back.** `crowd` builds the new version in a clone of its own while it keeps working. Then it shuts down and becomes a **supervisor**, in the same process, which:

1. copies Crow's state;
2. starts the new build on trial. It opens and migrates the state, serves a health check, and does nothing else: no poll, no job, no message to an agent;
3. keeps it, or stops it, puts the state back and starts the old build;
4. stays as its parent. In the 10 minutes after the trial, a crash, a hang or a start that doesn't finish makes it roll back by itself.

- **The supervisor is the build being left,** the one known to work. A new build never judges itself.
- **Nothing that was there is changed.** Both builds are copies under `update/`. The binary that the desktop app, the login item or the shell starts is never written: it looks in `update/active.json` and becomes the build named there. When somebody rebuilds it by hand, its time changes and it runs itself again.
- **Every step is saved before it is taken.** After a power cut, the next start finishes the step or puts the state back before it opens any.
- **Sessions aren't part of it.** Terminals and SDK runners are processes of their own, and already outlive `crowd`.

**Roll back by hand, later too.** `crow update rollback` goes to the build before. By then there is work to keep, so it doesn't restore the copy. It takes back only the migration: what differs between the state before the update and the same state as the new build first wrote it. The older build then checks each file itself (`crowd --check-state`). One it can't read falls back to the copy plus the sessions, workspaces and jobs added since, then to the copy alone, and the record says what was lost. If it can read none, nothing happens. The older build gets a trial as well.

**Who may ask.** A person or an agent on the machine itself. `update-start` and `update-rollback` are refused on `/rpc` from anywhere else, web password or not, and aren't in MCP.

**Asking from another machine is not built yet.** When it is:

- It uses the key that one machine gives one other for dispatch. There is no second machine credential. Updating is a permission of its own on that key, off until the operator turns it on **at the machine to be updated**.
- It can ask for two things: "update to the newest `main`" and "go back". It can't name a commit, a folder, a repo or a command. So a stolen key can at most install what `main` has, or undo that.
- It goes to an address checked right before, as [0055](./0055-find-other-crows-on-tailscale.md) says.
- The machine that is updated runs all of it, by these rules. The one that asks only reads how it went.

## Consequences

- A build that never starts, can't read the state, crashes or hangs costs an unattended machine a few minutes, not a visit.
- Trust in an update is trust in `main`: the machine builds and runs what was merged there.
- Crow is away for about a minute, and a browser sees "Crow is being updated".
- The trial covers opening the state and answering. The rest of the start comes after it, because a build on trial must not act on sessions, and the watch covers that.
- A crash after the 10 minutes doesn't roll back by itself. `crow update rollback` also works with `crowd` down: Crow then goes back at its next start.
- It costs disk: one clone with its build (several GB), up to five builds, and a copy of the state. On APFS the copies share their blocks.
- When an older `config.json` has to be used, tokens renewed since are lost with the rest, so Corveil may have to be connected again.
- One build is kept to go back to. After a rollback there is none.
- The first build with this can't be taken back to one before it: those know neither a trial nor the state check. `updateProtocol` in `version.json` says which builds do.
- A Crow app from a release can't update itself this way, and says so. Neither does the desktop window's own binary, which seldom changes.
- While an updated Crow runs, `crowd` is two processes. The parent only waits.

## Alternatives considered

- **Replace the binary in place and restart.** What people do by hand. Nothing is left to go back to, and the process that would notice the failure is the one that was replaced.
- **A separate updater program.** It would be one more thing to install, start and keep current on each machine. `crowd` already is on all of them.
- **Restore the copy on every rollback.** Simple, and right after a failed trial, where it is used. Days later it would throw away every session started since.
- **Ask each release to write a down-migration.** It would be the code least tested when it is needed.
- **Blue and green, both running.** Two `crowd`s can't share `store.json`, the port or the sessions.
- **Let the web password allow it.** That password is for using Crow from a phone. Replacing the program that runs agents is more.
- **Updating through Corveil.** It would make Corveil able to change what runs on a machine, and need an account.

## References

- Prior art: T3 Code (MIT) stages a version, copies its database, tries it, and commits or goes back, while threads keep running. The idea is theirs; no code was taken.
- Related ADRs: [0012](./0012-tests-never-touch-live-data.md), [0016](./0016-cli-control-plane-parity.md), [0024](./0024-tauri-sidecar-app.md), [0055](./0055-find-other-crows-on-tailscale.md)
- Docs: [`docs/updates.md`](../updates.md)
- Code: `Packages/CrowUpdate`; `Packages/CrowDaemon/Sources/CrowDaemon/CrowDaemon+Update.swift`, `UpdateService.swift`, `MachineBuildsService.swift`
