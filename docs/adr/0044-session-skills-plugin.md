# 0044 — Work, review and job sessions get their Crow skills from a plugin named at launch

- **Status:** Accepted
- **Date:** 2026-12-26
- **Deciders:** @dhilgaertner

## Context

Crow installs its skills in `{devRoot}/.claude/skills/`. Only a Manager could use them. `{devRoot}/.claude/CLAUDE.md` reaches every session, because Claude Code reads that file from every parent folder, and it told them all about `crow-cli` and a dozen other skills. But skills are looked up differently:

- **Claude Code** looks for `.claude/skills/` from the working directory up to the root of the git repository. A session's worktree is a repository root of its own, so the search never leaves it ([skills docs](https://code.claude.com/docs/en/skills)).
- **Codex** does the same with `.agents/skills/`, and adds `~/.agents/skills` and `/etc/codex/skills`. It has no launch flag for another folder.

So a work session was told to use a skill it couldn't load, and Crow's own auto-rebase asked sessions to run `/crow-catch-up`, which they didn't have (crow#1989).

## Decision

**Crow writes the skills a session can use into one small plugin, `{devRoot}/.claude/session-plugin/`, and names it on every work, review and job launch. A Manager doesn't get it: it already loads all of Crow's skills.**

- **What is in it.** `crow-cli`, `crow-catch-up` and `crow-show-image` (`SessionSkills.names`). The other skills set up, triage or watch other sessions, so they stay a Manager's. A review gets `crow-review-pr` as before: from its clone in a terminal, inlined on the SDK runtime.
- **How each launch names it.** Both harnesses list the skills as `crow:<name>`; in Claude Code the bare `/<name>` runs them too.

  | | Terminal | SDK runtime |
  |---|---|---|
  | Claude Code | `--plugin-dir <plugin>` | `skills_plugin` start option → the SDK's `plugins` |
  | Codex | a copy in `$CODEX_HOME/plugins/cache/crow-sessions/crow/local/`, turned on by `-c plugins.crow@crow-sessions.enabled=true` | `skills_plugin` start option → `skills/extraRoots/set` before the thread loads |

- **Crow owns the folder.** The scaffold writes it at every launch and deletes anything else in it, since a plugin can carry hooks. It is outside every repository, so nothing shows in `git status`.
- **The shared context names a Manager's skill only under "Managers only".** A test holds it to that.

## Consequences

**Easier.** A session can look up a `crow` verb it wasn't told about, and the auto-rebase's catch-up prompt works. An SDK review gets the skills although it loads only the operator's own settings: a plugin named at launch doesn't depend on the setting sources, and nothing in it comes from the pull request.

**Harder.** Every session pays for three descriptions: about 480 tokens in Claude Code by its own `/skills` count, about 440 in Codex 0.171 and about 95 in Codex 0.180, which lists names and locations only. A skill added to the plugin costs every session, so it needs a use in most of them.

**Live with.** The skills are on disk up to three times. Codex's plugin cache is an internal layout, checked on 0.171.0 and 0.180.0; if it changes, terminal Codex sessions go back to having no Crow skills, and nothing else breaks. A Codex that refuses `skills/extraRoots/set` starts its session without them and logs it. The other harnesses are unchanged: their sessions can still read `{devRoot}/.claude/skills/crow-cli/reference.md` as a file.

## Alternatives considered

- **`--add-dir {devRoot}`.** Loads the skills, but makes the development root a writable working directory, lists every Manager skill, and needs the `project` setting source, which SDK reviews turn off.
- **Copy the skills into each worktree.** Puts files in the user's repository.
- **Install them in `~/.claude/skills` and `~/.agents/skills`.** They would show in every session the operator starts outside Crow.
- **`codex plugin add`.** Writes `enabled = true` to `config.toml`, so it has the same problem.
- **A symlink in Codex's plugin cache.** Codex doesn't follow it.
- **Only fix the text.** Stops the false promise, and leaves sessions without the reference that keeps them from guessing flags.

## References

- Issue: https://github.com/corveil/crow/issues/1989
- Related ADRs: [0030](./0030-codex-through-the-workspace-gateway.md), [0032](./0032-slim-manager-context-on-demand-cli-reference.md), [0040](./0040-judgment-in-skills-mechanics-in-crowd.md), [0042](./0042-codex-on-the-sdk-runtime.md), [0043](./0043-fewer-skills-one-owner-per-rule.md)
- Code: `Packages/CrowCore/Sources/CrowCore/SessionSkills.swift`, `Packages/CrowCodex/Sources/CrowCodex/CodexSessionSkills.swift`, `Packages/CrowEngine/Sources/CrowEngine/Scaffolder.swift` (`sessionSkillFiles`), `Packages/CrowDaemon/agent-runtime/runner-core.mjs`, `Packages/CrowDaemon/agent-runtime/codex-bridge.mjs`, `skills/crow-workspace/setup.sh`
