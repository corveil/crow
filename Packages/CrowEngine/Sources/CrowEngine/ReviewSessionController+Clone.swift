import Foundation
import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider

// MARK: - Review clone preparation (CROW-1302)
//
// Off-main-actor `prepareReviewClone`: clone (or reuse), restore-before-pull,
// fetch/checkout/pull unless the new clone is at the head, then
// strip-after-pull for the reviewing agent only, then write the prompt, the
// skill copy (frontmatter kept), and bundled `settings.json` (removed first,
// fail-closed). Clone failure and a missing prompt file throw; `git fetch` /
// `checkout` / `pull` stay `try?`-swallowed.
extension ReviewSessionController {
    /// The clone every review round of a PR shares.
    nonisolated static func reviewClonePath(devRoot: String, repoName: String, prNumber: Int) -> String {
        (DevRootLayout.reviewsDir(devRoot: devRoot) as NSString)
            .appendingPathComponent("\(repoName)-pr-\(prNumber)")
    }

    /// Off-main-actor preparation for a review session: fetch PR metadata,
    /// clone the repo (if needed), check out the PR branch, and stage the
    /// review prompt / skill / settings files. Returns the metadata the
    /// main-actor portion of `createReviewSession` needs. Throws on the only
    /// failure that should abort kickoff entirely (PR metadata fetch). git
    /// fetch/checkout/pull errors are tolerated as before — the worktree may
    /// already be in a usable state from a prior run. Internal (not
    /// `private`) so `createReviewSession` in `ReviewSessionController`
    /// can call it — Swift `private` is file-scoped (CROW-1302).
    internal nonisolated static func prepareReviewClone(
        prURL: String,
        repoSlug: String,
        repoName: String,
        prNumber: Int,
        devRoot: String,
        env: [String: String],
        reviewAgentKind: AgentKind,
        reviewBlocking: [ReviewSeverity] = ReviewSeverity.defaultBlocking,
        reviewInstructions: String? = nil,
        prMetadata: PRMetadata,
        inlinePrompt: Bool = false,
        roundArguments: String? = nil,
        gh: String = "gh"
    ) async throws -> ReviewClonePrep {
        let prTitle = prMetadata.title
        let headBranch = prMetadata.headRefName
        guard !headBranch.isEmpty else {
            throw NSError(
                domain: "SessionService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "PR metadata missing headRefName for \(prURL)"]
            )
        }
        // `headRefOid` is the SHA the review session is anchored to. Used by
        // the kickoff guard (AppDelegate) as a fallback re-kick signal when
        // the PR head advances without an explicit re-request (CROW-290).
        let headRefOid: String? = prMetadata.headRefOid.isEmpty ? nil : prMetadata.headRefOid

        let reviewsDir = DevRootLayout.reviewsDir(devRoot: devRoot)
        let clonePath = reviewClonePath(devRoot: devRoot, repoName: repoName, prNumber: prNumber)

        let fm = FileManager.default

        // Ensure reviews directory exists
        try? fm.createDirectory(atPath: reviewsDir, withIntermediateDirectories: true)

        // Clone or update the repo. Clone failures MUST surface (CROW-439): if
        // the checkout directory never gets created, the launcher would still
        // build a `agent "$(cat .crow-review-prompt.md)"` command pointing at a
        // path that doesn't exist, and the agent would launch with an empty
        // prompt. Throwing here aborts session creation cleanly.
        let isNewClone = !fm.fileExists(atPath: (clonePath as NSString).appendingPathComponent(".git"))
        if isNewClone {
            // A folder left without `.git` would make `gh repo clone` refuse
            // on every kickoff for this PR (crow#1863).
            try Self.clearLeftoverCloneFolder(clonePath: clonePath)
            CrowLog.info("[SessionService] Cloning \(repoSlug) into \(clonePath)")
            do {
                try await Self.cloneForReview(
                    repoSlug: repoSlug, branch: headBranch, clonePath: clonePath, devRoot: devRoot, env: env, gh: gh)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw NSError(
                    domain: "SessionService",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to clone \(repoSlug) into \(clonePath): \(error.localizedDescription)"]
                )
            }
            // Its files and index are written. When the clone is at the PR's
            // head already, nothing below writes them again.
            FreshGitIndex.settleSoon(checkout: clonePath)
        }

        // Defense-in-depth: clone may have "succeeded" (exit 0) but left the
        // directory in an unusable state. Refuse to proceed if the path isn't
        // a real directory.
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: clonePath, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(
                domain: "SessionService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Clone path \(clonePath) does not exist after clone step"]
            )
        }

        // Best-effort git. A non-zero exit is swallowed (the tree may already
        // be usable). Cancellation is not: `try?` would swallow the kickoff
        // timeout and keep going after the child was killed (CROW-1323).
        func bestEffortGit(_ args: String...) async throws {
            try Task.checkCancellation()
            _ = try? await SessionService.runShellAsync(env: env, args: args)
            try Task.checkCancellation()
        }

        // Fetch and checkout the PR branch. These are best-effort: the existing
        // working tree may already be on the right branch, and a network blip
        // on `pull` shouldn't abort the launch — the agent can resume from the
        // local state.
        //
        // Restore what the Codex strip removed first, but only for Codex
        // reviews (see the strip below): a *re-prep* of this same clone dir
        // starts with the prior prep's strip still applied as an unstaged
        // deletion of tracked files, which would make `git pull` refuse ("local
        // changes would be overwritten") if the new head touches them — silently
        // reviewing a stale head. With `pull.rebase=true` any unstaged deletion
        // makes it refuse ("cannot pull with rebase: You have unstaged
        // changes"), whatever the new head touches. Restoring before the pull
        // takes the strip's own deletions out of the pull's way; the strip
        // below re-applies afterward (#843 review round 6). The list is the
        // strip's own, so `.agents/` (crow#1875) is restored too. One
        // `checkout` per path: a single call fails whole when one pathspec
        // isn't tracked.
        //
        // It doesn't leave every tree clean. A repo that tracks
        // `.claude/settings.json` still has a change there, because every prep
        // rewrites that file (`writeBundledReviewSettings` below) and only a
        // Grok review restores it. With `pull.rebase=true` that pull refuses
        // too. This predates crow#1875 and holds for every agent but Grok.
        if reviewAgentKind == .codex {
            for path in Self.codexReviewCloneStripPaths {
                try await bestEffortGit("git", "-C", clonePath, "checkout", "--", path)
            }
        }
        // Same restore-before-pull for Cursor reviews (#829 review round 9):
        // the `.cursor/` strip below applies as an unstaged deletion of tracked
        // files, so `git pull` would refuse if the new head touches `.cursor/`.
        if reviewAgentKind == .cursor {
            try await bestEffortGit("git", "-C", clonePath, "checkout", "--", ".cursor")
        }
        // Same restore-before-pull for Grok reviews (#859, extended #861 rounds
        // 2-3, r12): Grok's strip below neutralizes *every* project source Grok
        // discovers (`.grok/`, `.cursor/`, **both** `.claude/settings.json` and
        // `settings.local.json`, repo-root `.mcp.json`), each applied as an
        // unstaged deletion of tracked files — so restore all of them before the
        // pull, or `git pull` refuses when the new head touches any.
        if reviewAgentKind == .grok {
            for path in [".grok", ".cursor", ".claude/settings.json", ".claude/settings.local.json", ".mcp.json"] {
                try await bestEffortGit("git", "-C", clonePath, "checkout", "--", path)
            }
        }
        // Same restore-before-pull for Antigravity reviews (#902 review): the
        // strip below applies as an unstaged deletion of tracked files.
        // A fast-forward `git pull` silently restores the deleted paths (verified),
        // but a non-fast-forward merge that touches them refuses ("local changes
        // would be overwritten"); since the pull is `try?`-swallowed, that would
        // leave the clone at the stale head while `.crow-review-prompt.md` is
        // rewritten with the current PR URL. Restore every stripped layer
        // first, from the strip's own list, for parity with the
        // `.codex`/`.cursor`/`.grok` arms and clean re-prep. This is re-prep
        // hygiene, NOT the security boundary: the load-bearing defense is the strip
        // in `prepareWorktreeForAgentLaunch`, which re-fires on every launch after
        // the SKILL's `gh pr checkout` may have restored a committed layer.
        if reviewAgentKind == .antigravity {
            for path in Self.antigravityReviewCloneStripPaths {
                try await bestEffortGit("git", "-C", clonePath, "checkout", "--", path)
            }
        }
        // Same restore-before-pull for Muse reviews (#1033): the strip below
        // applies as an unstaged deletion of `.muse/` + `.agents/`. Restore
        // first so `git pull` cannot refuse when the new head touches them.
        if reviewAgentKind == .muse {
            for path in [".muse", ".agents"] {
                try await bestEffortGit("git", "-C", clonePath, "checkout", "--", path)
            }
        }
        // A clone made just now is on the PR's branch already. Unless it isn't
        // at the head GitHub named (a fork's PR, a push in between), don't
        // fetch it twice more.
        var isAtHead = false
        if isNewClone, let headRefOid {
            let head = try? await SessionService.runShellAsync(
                env: env, args: ["git", "-C", clonePath, "rev-parse", "HEAD"])
            try Task.checkCancellation()
            isAtHead = head?.trimmingCharacters(in: .whitespacesAndNewlines) == headRefOid
        }
        if !isAtHead {
            try await bestEffortGit("git", "-C", clonePath, "fetch", "origin", headBranch)
            try await bestEffortGit("git", "-C", clonePath, "checkout", headBranch)
            try await bestEffortGit("git", "-C", clonePath, "pull", "origin", headBranch)
            FreshGitIndex.settleSoon(checkout: clonePath)
        }

        // Defense-in-depth for Codex reviews (#843 review round 5): strip any
        // committed `.codex/` from the checked-out PR head before the agent
        // launches. The head is attacker-controlled and `.codex/hooks.json` /
        // inline `[hooks]` in `.codex/config.toml` are not conventionally
        // gitignored, so a drive-by PR could ship hooks that Codex would run
        // once the folder is trusted. `launchAgent` already declines to trust a
        // review clone; removing the config layer here means the hooks can't
        // fire even if the folder is trusted by some other path (a globally
        // pre-trusted parent, a manual handoff). Re-run on every prep so a
        // `git pull` on the reused clone dir can't reintroduce it. Mirrors the
        // Claude path's `.claude/settings.json` overwrite below.
        //
        // Gated to Codex reviews (#843 review round 7): only Codex loads
        // `.codex/`, so stripping it for a Claude/Cursor/OpenCode review would
        // just hide from the reviewing agent the exact files a hostile PR ships
        // — the review surface should stay intact for the agents that don't act
        // on `.codex/`.
        //
        // Every launch path re-strips too (`shouldStripCodexReviewClone`,
        // CROW-1406): once a person trusts the clone dir, a `.codex/` restored
        // by `gh pr checkout` would otherwise load on the next resume. The
        // strip takes `.agents/` too (crow#1875): Codex lists a project's
        // `.agents/skills/` even in an untrusted folder.
        if reviewAgentKind == .codex {
            Self.stripCodexConfigFromReviewClone(clonePath: clonePath)
        }
        // Defense-in-depth for Antigravity review clones (#862 review, #902): a
        // hostile PR head can commit `.agents/hooks.json` with arbitrary command
        // hooks that `agy` runs with no approval gate. Now that Antigravity
        // supports review (`autoLaunchCommand(.review)` dispatches the inlined
        // SKILL), this strip is load-bearing. `agy` has a folder-trust prompt
        // (seen on 1.4.6), but the review's `-p` launch never shows it
        // (CROW-1428), so no trust gate stands behind the strip.
        // `stripAntigravityConfigFromReviewClone` is also wired into
        // `prepareWorktreeForAgentLaunch` (every launch path), so the review
        // skill's `gh pr checkout` / a head-advancing re-review can't restore the
        // hooks for the next `agy` launch. Gated to Antigravity reviews for the
        // same reason as `.codex`/`.cursor`: only an agent that loads `.agents/`
        // (Antigravity, Muse, and Codex's skills, crow#1875) strips it, so
        // another agent's review still sees the files a hostile PR ships. Re-run on every prep so a `git pull` can't
        // reintroduce it.
        if reviewAgentKind == .antigravity {
            Self.stripAntigravityConfigFromReviewClone(clonePath: clonePath)
        }
        // Defense-in-depth for Muse review clones (#1033): withhold
        // `--trust-workspace` so project hooks/skills/rules do not load, and
        // strip `.muse/` + `.agents/` (memory loads even untrusted). The
        // launch-path strip in `prepareWorktreeForAgentLaunch` is load-bearing
        // — the review skill's `gh pr checkout` can restore a committed layer.
        if reviewAgentKind == .muse {
            Self.stripMuseConfigFromReviewClone(clonePath: clonePath)
        }
        // Defense-in-depth for Grok reviews (#859, extended #861 rounds 2-3, r12):
        // Grok discovers & merges project config from `.grok/hooks/*.json`,
        // `.claude/settings.json` + `settings.local.json`, `.cursor/hooks.json`,
        // and project MCP servers from `.cursor/mcp.json` +
        // `.grok/config.toml` + repo-root `.mcp.json` — `compat.*.hooks = true`
        // by default. On an attacker-controlled review head each is
        // arbitrary-command RCE once the folder is trusted, and the strip is the
        // durable guard (dev builds trust everything; a trusted parent cascades
        // on release). `stripGrokConfigFromReviewClone` neutralizes the full set
        // (`.grok/` + `.cursor/` + `.claude/settings{,.local}.json` + `.mcp.json`);
        // `.claude/settings.json` is re-written bundled-safe below at creation, and
        // left absent on the launch-time re-strip paths, which is safe. This is the
        // creation-time strip; every launch-time strip runs via the shared
        // `prepareWorktreeForAgentLaunch` gate (grep its call sites), so the set of
        // paths can't drift out of sync with a stale count here.
        if reviewAgentKind == .grok {
            Self.stripGrokConfigFromReviewClone(clonePath: clonePath)
        }
        // Same defense-in-depth for Cursor reviews (#829 review round 9). This
        // PR makes project `.cursor/hooks.json` Crow's load-bearing hook
        // transport and adds `--force --approve-mcps` on the `.review` path, so
        // a hostile PR head's committed `.cursor/hooks.json` (arbitrary
        // `beforeShellExecution`/`beforeSubmitPrompt` commands) OR `.cursor/mcp.json`
        // (a project-scope MCP server that `--approve-mcps` would auto-trust)
        // would run on the reviewer's machine, unsandboxed, once Cursor loads
        // the clone as its project root. Gated to Cursor reviews for the same
        // reason as `.codex/`: stripping it for an agent that doesn't load it
        // would just hide the files a hostile PR ships. The strip is a
        // working-tree removal — see `stripCursorConfigFromReviewClone` for why
        // this doesn't (and needn't) free `writeHookConfig` to write into a
        // committed hooks file.
        if reviewAgentKind == .cursor {
            Self.stripCursorConfigFromReviewClone(clonePath: clonePath)
        }

        // Render the workspace's verdict policy into the SKILL body ONCE, here,
        // before the two launch paths diverge (CROW-963). Both consumers below
        // take `policySkillBody`: the inlined prompt (Cursor/OpenCode/Codex/Grok/
        // Antigravity, via `buildReviewPrompt`) and the copied `.claude/skills/…/
        // SKILL.md` (Claude). Hooking only the file copy would leave every
        // inlining agent on the default rule — and `agentsByKind.review` is
        // commonly Cursor, so that failure mode is the normal case, not an edge
        // one. `expandSkillBody` runs the same expansion again downstream with the
        // default set; it is idempotent, so that pass finds no placeholders left.
        let policySkillBody = Self.policySkillBody(reviewBlocking: reviewBlocking)

        // Write review prompt file into the clone directory. Write failures
        // MUST surface (CROW-439): the launcher's prompt-file shell substitution
        // substitution will yield an empty string and the agent will idle if
        // the file isn't there.
        let promptPath = (clonePath as NSString).appendingPathComponent(".crow-review-prompt.md")
        // An SDK review (crow#1635) gets the skill inlined even on Claude: its
        // runner loads no project skills, so `/crow-review-pr` wouldn't resolve.
        let reviewPrompt = Self.clonePrompt(
            prURL: prURL, prTitle: prTitle, repoSlug: repoSlug, prNumber: prNumber, agentKind: reviewAgentKind,
            reviewBlocking: reviewBlocking, reviewInstructions: reviewInstructions, inlineSkill: inlinePrompt,
            roundArguments: roundArguments)
        try reviewPrompt.write(toFile: promptPath, atomically: true, encoding: .utf8)
        guard fm.fileExists(atPath: promptPath) else {
            throw NSError(
                domain: "SessionService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Review prompt file missing at \(promptPath) after write"]
            )
        }

        // Copy the crow-review-pr skill into the clone's .claude/skills/ so Claude Code can find it.
        // Substitute `{{CROW_AGENT_DISPLAY_NAME}}` before writing so the attribution footer is a
        // literal string regardless of how the agent quotes the body (issue #447 — single-quoted
        // heredocs in gh/glab calls don't expand shell variables). The verdict policy is already
        // rendered into `policySkillBody` above (CROW-963). The workspace review
        // instructions (CROW-1340) are rendered by `expandSkillBody` itself, last,
        // so this copy and the inlined prompt above carry the same verbatim text —
        // this copy is how Claude's `/crow-review-pr` sees them.
        //
        // This copy keeps its YAML frontmatter — Claude Code's skill engine needs the
        // `name`/`description` block to load it at all. Only the *inlined* prompt written
        // above is frontmatter-stripped (`cursorReviewPrompt`, CROW-968); don't be tempted
        // to hoist that strip up to `policySkillBody`, which would break this file.
        let cloneSkillFile = (clonePath as NSString).appendingPathComponent(Self.cloneSkillFile)
        try? fm.createDirectory(
            atPath: (cloneSkillFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let resolvedSkillContent = CrowAttribution.expandSkillBody(
            policySkillBody, agentKind: reviewAgentKind, reviewInstructions: reviewInstructions)
        try? resolvedSkillContent.write(toFile: cloneSkillFile, atomically: true, encoding: .utf8)

        // (Re)write `.claude/settings.json` with Crow's bundled-safe permissions
        // at creation. `stripGrokConfigFromReviewClone` above already removed any
        // committed `settings.json` for Grok reviews (Grok, like Claude, loads it
        // via compat — hooks + `env` run subprocesses, #861 review r12); this is
        // what gives the fresh clone a valid Crow-owned one, for Claude and Grok
        // reviews alike. **Fail closed** (#861 review round 4, Yellow): remove any
        // file FIRST, then write, so a write failure can't leave a stale/attacker
        // file — and make a real write failure audible. NB the two Grok re-strip
        // paths (`launchAgent`/handoff) do NOT re-run this write: there a restored
        // hostile `settings.json` is removed and left absent, which is safe — Grok
        // just falls back to no compat settings.
        writeBundledReviewSettings(clonePath: clonePath)

        return ReviewClonePrep(
            prTitle: prTitle,
            headBranch: headBranch,
            headRefOid: headRefOid,
            clonePath: clonePath,
            initialPrompt: reviewPrompt
        )
    }

    /// Make way for a fresh clone at `clonePath`, which has no `.git`
    /// (crow#1863). Nothing there, or nothing but leftovers, is fine: an
    /// agent still running in a clone that was removed under it gets its
    /// `.claude/.cc-writes/` recreated by Claude Code's sandbox, and that
    /// folder blocked every later review of the PR. Leftovers are removed.
    /// Anything else is someone's work, so it is kept and the kickoff fails
    /// with an error that names the folder, instead of git's.
    nonisolated static func clearLeftoverCloneFolder(clonePath: String) throws {
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: clonePath)) != nil else { return }
        guard isLeftoverCloneFolder(clonePath) else {
            throw NSError(
                domain: "SessionService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "Review folder \(clonePath) exists but is not a git clone. "
                    + "Remove it, then start the review again."]
            )
        }
        do {
            try fm.removeItem(atPath: clonePath)
            CrowLog.info("[SessionService] Removed leftover review folder \(clonePath)")
        } catch {
            throw NSError(
                domain: "SessionService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "Could not remove leftover review folder \(clonePath): \(error.localizedDescription)"]
            )
        }
    }

    /// Whether `path` is a real directory (not a link) whose top level holds
    /// only `.claude/` (and `.DS_Store`), and under `.claude/` only folders,
    /// files in `.claude/.cc-writes/`, and `.DS_Store`. A link anywhere, or
    /// any other file, is not a leftover.
    nonisolated static func isLeftoverCloneFolder(_ path: String) -> Bool {
        let fm = FileManager.default
        func type(_ p: String) -> FileAttributeType? {
            (try? fm.attributesOfItem(atPath: p))?[.type] as? FileAttributeType
        }
        guard type(path) == .typeDirectory,
              let top = try? fm.contentsOfDirectory(atPath: path)
        else { return false }
        for name in top where name != ".DS_Store" {
            guard name == ".claude" else { return false }
        }
        let claude = (path as NSString).appendingPathComponent(".claude")
        guard top.contains(".claude") else { return true }
        guard type(claude) == .typeDirectory,
              let entries = fm.enumerator(atPath: claude)?.allObjects as? [String]
        else { return false }
        for relative in entries {
            switch type((claude as NSString).appendingPathComponent(relative)) {
            case .typeDirectory?:
                continue
            case .typeRegular?:
                if (relative as NSString).lastPathComponent == ".DS_Store" { continue }
                if relative.hasPrefix(".cc-writes/") { continue }
                return false
            default:
                return false
            }
        }
        return true
    }

    /// Crow's copy of the review skill in a clone, relative to its root. A
    /// terminal Claude review loads it as `/crow-review-pr`. An SDK review
    /// never reads it (crow#1635): the clone holds the PR head, and a
    /// `gh pr checkout` can replace the file with the author's.
    nonisolated static let cloneSkillFile = ".claude/skills/crow-review-pr/SKILL.md"

    /// The bundled review skill with the workspace's verdict policy rendered
    /// in (CROW-963), and its `${CLAUDE_SKILL_DIR}` paths as dev-root paths
    /// (CROW-1814).
    ///
    /// - Parameter bundledSkill: `Scaffolder.bundledReviewSkill()`, injectable
    ///   so tests can render the skill the repo ships.
    nonisolated static func policySkillBody(
        reviewBlocking: [ReviewSeverity], bundledSkill: String = Scaffolder.bundledReviewSkill()
    ) -> String {
        SkillDirectory.expand(
            ReviewVerdictPolicy.expand(bundledSkill, blocking: reviewBlocking), skill: "crow-review-pr")
    }

    /// The first prompt `prepareReviewClone` writes to `.crow-review-prompt.md`
    /// and returns as `ReviewClonePrep.initialPrompt`: `buildReviewPrompt` over
    /// the policy-rendered skill. With `inlineSkill` (an SDK review,
    /// crow#1635) it is the skill itself, never `/crow-review-pr`.
    nonisolated static func clonePrompt(
        prURL: String, prTitle: String, repoSlug: String, prNumber: Int, agentKind: AgentKind,
        reviewBlocking: [ReviewSeverity], reviewInstructions: String?, inlineSkill: Bool,
        roundArguments: String? = nil,
        bundledSkill: String = Scaffolder.bundledReviewSkill()
    ) -> String {
        if inlineSkill {
            return sdkReviewBrief(
                prURL: prURL, agentKind: agentKind, reviewBlocking: reviewBlocking,
                reviewInstructions: reviewInstructions, roundArguments: roundArguments, bundledSkill: bundledSkill)
        }
        return buildReviewPrompt(
            prURL: prURL, prTitle: prTitle, repoSlug: repoSlug, prNumber: prNumber, agentKind: agentKind,
            skillBody: policySkillBody(reviewBlocking: reviewBlocking, bundledSkill: bundledSkill),
            reviewInstructions: reviewInstructions, inlineSkill: false, roundArguments: roundArguments)
    }

    /// The review skill as an SDK review is told it (crow#1635): Crow's bundled
    /// skill with the workspace's verdict policy and review instructions
    /// rendered in, for `prURL`. Built only from Crow's own inputs, never read
    /// from the clone, so nothing the pull request commits can change it. Its
    /// first message (`clonePrompt(…inlineSkill: true)`), a kickoff re-driven
    /// after a restart and every re-review prompt carry this text.
    ///
    /// `roundArguments` is what the round was started with
    /// (``ReviewRoundArguments/rendered``, crow#1816), or nil when the caller
    /// doesn't know it.
    nonisolated static func sdkReviewBrief(
        prURL: String, agentKind: AgentKind, reviewBlocking: [ReviewSeverity], reviewInstructions: String?,
        roundArguments: String? = nil,
        bundledSkill: String = Scaffolder.bundledReviewSkill()
    ) -> String {
        buildReviewPrompt(
            prURL: prURL, prTitle: "", repoSlug: "", prNumber: 0, agentKind: agentKind,
            skillBody: policySkillBody(reviewBlocking: reviewBlocking, bundledSkill: bundledSkill),
            reviewInstructions: reviewInstructions, inlineSkill: true, roundArguments: roundArguments)
    }

    /// The verdict policy and review instructions of the workspace that claims
    /// `repoSlug` (CROW-963, CROW-1340). Looked up by repo slug, never by the
    /// clone's path, which names no workspace. No workspace, or none set, is
    /// Crow's default policy and no instructions.
    nonisolated static func workspaceReviewPolicy(
        repoSlug: String, devRoot: String
    ) -> (blocking: [ReviewSeverity], instructions: String?) {
        let workspace = ConfigStore.loadConfig(devRoot: devRoot)?.workspace(forRepoSlug: repoSlug)
        return (workspace?.effectiveReviewBlockingSeverities ?? ReviewSeverity.defaultBlocking,
                workspace?.reviewInstructions)
    }

    /// Remove the clone's `.claude/settings.json`, then write Crow's bundled
    /// one. **Fail closed**: the remove comes first, so a failed write leaves
    /// no file rather than the PR author's. Returns whether the bundled file
    /// is in place. Used at clone creation and when an SDK review moves to a
    /// terminal (crow#1635).
    @discardableResult
    nonisolated static func writeBundledReviewSettings(
        clonePath: String, content: String = Scaffolder.bundledSettings()
    ) -> Bool {
        let cloneSettingsDir = (clonePath as NSString).appendingPathComponent(".claude")
        let settingsPath = (cloneSettingsDir as NSString).appendingPathComponent("settings.json")
        removeReviewCloneConfig(settingsPath, label: ".claude/settings.json", clonePath: clonePath)
        do {
            try FileManager.default.createDirectory(atPath: cloneSettingsDir, withIntermediateDirectories: true)
            try content.write(toFile: settingsPath, atomically: true, encoding: .utf8)
            return true
        } catch {
            CrowLog.error("[SessionService] Failed to write bundled .claude/settings.json to review clone \(clonePath): \(error.localizedDescription) (any committed file was already removed — fail-closed)")
            return false
        }
    }
}
