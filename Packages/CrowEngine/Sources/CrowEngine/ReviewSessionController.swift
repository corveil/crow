import Foundation
import CrowCore
import CrowPersistence
import CrowProvider

/// Review-session creation (CROW-1113), extracted from `SessionService`.
/// This file keeps the creator: `createReviewSession` and `ReviewClonePrep`.
///
/// Split across sibling files by CROW-1302 so a prompt-wording change reviews
/// apart from the hostile-head strip. The per-agent strips and
/// `removeReviewCloneConfig` live in `ReviewCloneStrips`, the off-main-actor
/// clone in `ReviewSessionController+Clone`, the prompt builders in
/// `ReviewSessionController+Prompt`, and the `SessionService` facade in
/// `ReviewSessionController+SessionService`.
///
/// This is a **behavior-preserving** split: the strip rules, prompt format,
/// clone/checkout steps, and kickoff dedup are unchanged. Reaches `appState`,
/// the shared **injected** `JSONStore`, `providerManager`, and the shared
/// shell / `prepareTerminal` primitives through an unowned back-reference
/// (ADR 0012 / #728). The static strips/prompt helpers and `createReviewSession`
/// are re-exposed on `SessionService` as facades so the launch gate, tests, and
/// other modules call them unchanged.
@MainActor
final class ReviewSessionController {
    unowned let owner: SessionService
    // Internal, not `private`: the SDK launch in `ReviewSessionController+SDK`
    // reads them (Swift `private` is file-scoped).
    var appState: AppState { owner.appState }
    var store: JSONStore { owner.store }
    /// SDK reviews whose kickoff (runner start and first message) is running
    /// now, so the startup re-drive never doubles one (crow#1635).
    var sdkKickoffsInFlight: Set<UUID> = []
    /// "Budget spent" notices that failed to post (crow#1816), keyed by
    /// ``ReviewSessionController/spentNoticeKey(prURL:budget:)``: when Crow
    /// tries the PR again. In memory only: a `crowd` restart tries at once.
    var spentNoticeRetryAfter: [String: Date] = [:]
    /// The review policy of the workspace claiming a repo slug, as a re-driven
    /// kickoff renders it (crow#1635). Tests inject one (ADR 0012).
    var reviewPolicy: (String) -> (blocking: [ReviewSeverity], instructions: String?) = { slug in
        guard let devRoot = ConfigStore.loadDevRoot() else { return (ReviewSeverity.defaultBlocking, nil) }
        return ReviewSessionController.workspaceReviewPolicy(repoSlug: slug, devRoot: devRoot)
    }
    /// The dev root a kickoff runs under. Tests inject one (ADR 0012).
    var devRootProvider: () -> String? = { ConfigStore.loadDevRoot() }
    private var providerManager: ProviderManager? { owner.providerManager }
    private var telemetryPort: UInt16? { owner.telemetryPort }

    init(owner: SessionService) { self.owner = owner }

    /// Create a review session for an incoming PR review request.
    ///
    /// Returns the new session's ID on success, or `nil` if the PR URL could not
    /// be resolved or session creation failed. `selectAfterCreate` defaults to
    /// false: review kickoff is normally driven by `AppDelegate.enqueueReviewKickoff`
    /// which intentionally leaves the user's current detail-pane focus alone, so
    /// new review sessions appear in the sidebar without yanking the view.
    /// Concurrent writes to `appState.selectedSessionID` from racing kickoffs are
    /// what produced the SwiftUI reentrant-layout crash in #266.
    ///
    /// `runtime` is the runtime the caller asked for (`crow start-review
    /// --runtime`, crow#1635); nil takes `sdkRuntime.byKind.review`. A review
    /// runs on the SDK only when the flag is on and its agent is Claude Code.
    /// An explicit `sdk` it can't use creates nothing (the RPCs refuse it
    /// first, with the reason: `SessionService.reviewRuntime(requested:settings:)`).
    ///
    /// A PR the `gh` viewer wrote starts nothing, whatever the `origin`,
    /// unless a workspace opts its repo into self-review (crow#1916).
    ///
    /// `origin` says who asked (crow#1816). A kickoff the budget binds (a
    /// requested review, a self-review, or an agent's) starts no
    /// round past the PR's review round budget: it says so on the PR and
    /// returns nil. The operator's own request (the default) always runs, and
    /// takes the PR's size now as the growth stop's new baseline.
    ///
    /// `parentSessionID` is the session that asked for the review, already
    /// resolved by `SessionLineage.parent` (crow#1820). It is recorded only
    /// on a new session: a review already open for the PR keeps its own.
    @discardableResult
    public func createReviewSession(
        prURL: String, selectAfterCreate: Bool = false, runtime requestedRuntime: AgentRuntime? = nil,
        origin: ReviewKickoffOrigin = .operator, parentSessionID: UUID? = nil
    ) async -> UUID? {
        try? await startReviewSession(
            prURL: prURL, selectAfterCreate: selectAfterCreate, runtime: requestedRuntime, origin: origin,
            parentSessionID: parentSessionID
        ).get()
    }

    /// ``createReviewSession(prURL:selectAfterCreate:runtime:origin:parentSessionID:)``
    /// with the reason a kickoff started nothing (crow#1863). The reason is
    /// what `crowd-automation.log` records as `[ReviewKickoff] error`, so
    /// `start-review` can tell the operator why rather than only that it failed.
    public func startReviewSession(
        prURL: String, selectAfterCreate: Bool = false, runtime requestedRuntime: AgentRuntime? = nil,
        origin: ReviewKickoffOrigin = .operator, parentSessionID: UUID? = nil
    ) async -> Result<UUID, ReviewKickoffFailure> {
        /// Log the failure as a kickoff `error` and return it.
        func fail(_ reason: String) -> Result<UUID, ReviewKickoffFailure> {
            Self.logKickoff("error", "\(prURL) \(reason)")
            return .failure(ReviewKickoffFailure(reason: reason))
        }
        // The duplicate/round guard lives *below*, after `fetchPRMetadata`,
        // because deciding it needs the PR's real head — see the note there.

        // Parse org/repo and PR number from URL like "https://github.com/org/repo/pull/123"
        guard let parsed = Session.parseReviewPR(url: prURL) else {
            return fail("could not parse PR URL")
        }
        let owner = parsed.owner
        let repoName = parsed.repo
        let prNumber = parsed.number
        let repoSlug = "\(owner)/\(repoName)"

        // Determine clone path
        guard let devRoot = devRootProvider() else {
            return fail("no devRoot")
        }

        // All git/network/file-write work runs off the main actor so the UI
        // never beachballs while a review spins up (#404). The detached task
        // hands back just the metadata the main-actor tail needs to build
        // the Session/Worktree/Terminal/Link rows.
        //
        // The resolved review-agent kind is captured here (main actor) so the
        // detached prepareReviewClone can pick the right prompt-file content
        // — Claude reads a `/crow-review-pr` slash command; Cursor reads the
        // expanded SKILL.md body (#431).
        //
        // With the owning workspace's `crossModelReview` on, the agent is the
        // other model family from the one the PR's work session runs
        // (crow#1816), so it is resolved per PR, not once for every review.
        let config = ConfigStore.loadConfig(devRoot: devRoot)
        let reviewAgentKind = reviewAgentKind(forPRURL: prURL, config: config, devRoot: devRoot)
        // The runtime, sampled with the agent for the same reason: the clone's
        // prompt form and the session's launch must agree (crow#1635).
        let runtime: AgentRuntime
        do {
            runtime = try Self.reviewRuntime(
                requested: requestedRuntime, agent: reviewAgentKind,
                settings: config?.sdkRuntime ?? SDKRuntimeSettings())
        } catch {
            return fail(error.localizedDescription)
        }
        // Which severities gate this review's verdict (CROW-963). Resolved by repo
        // slug, NOT by worktree path: a review clone lives at
        // `{devRoot}/crow-reviews/…`, whose first path component matches no
        // workspace — the same trap that silently unset the gateway for every
        // review in CROW-891. Sampled here, on the main actor and before the
        // `await`s, for the same reason `reviewAgentKind` is: a config save
        // landing mid-clone would otherwise render a policy the session was never
        // launched under. Nil (no workspace claims the repo, or it never set the
        // field) means Crow's default, not "nothing blocks".
        //
        // The workspace's review instructions (CROW-1340) ride the same lookup and
        // the same sampling point, for the same reasons. Only `reviewInstructions`
        // is read — `customInstructions` is work-session guidance and must never
        // reach a reviewer.
        let (reviewBlocking, reviewInstructions) = Self.workspaceReviewPolicy(repoSlug: repoSlug, devRoot: devRoot)
        // The workspace's review round budget (crow#1885), by the same repo
        // slug lookup and from the same config sample. Nil means no budget: the
        // workspace has it off (the default, crow#1894), none claims the repo,
        // or there is no config.
        let workspaceRoundBudget = config?.reviewRoundBudget(forRepoSlug: repoSlug)
        let env = ShellEnvironment.shared.env

        // Fetch PR metadata via the GitHub CodeBackend (ADR 0005) before
        // dispatching the heavyweight clone work to a detached task. Done
        // here on the main actor so the providerManager dependency doesn't
        // need to cross the actor boundary into the detached task.
        let prMetadata: PRMetadata
        do {
            guard let manager = providerManager else {
                return fail("no providerManager")
            }
            let backend = manager.codeBackend(for: .github)!
            prMetadata = try await backend.fetchPRMetadata(prURL: prURL)
        } catch {
            return fail(error.localizedDescription)
        }

        // Never a self-review unless the repo is opted in, whoever asked
        // (crow#1916). Before anything below reuses, retires or counts a
        // round, clones, or labels the PR.
        if let refusal = await selfReviewRefusal(
            prURL: prURL, repoSlug: repoSlug, author: prMetadata.author, config: config,
            backend: providerManager?.codeBackend(for: .github)) {
            Self.logKickoff("error", "\(prURL) \(refusal)")
            return .failure(ReviewKickoffFailure(reason: refusal, isSelfReviewRefusal: true))
        }

        // Duplicate/round guard — the *one* kickoff decision, run through the
        // same pure function the daemon's auto-review hook uses so the
        // manual/board path and the `autoReviewRepos` path can't disagree about
        // whether a round is still open (CROW-945; before this there were two
        // divergent dedup rules and only the auto path could ever re-review).
        //
        // Deliberately placed here, after the metadata fetch, for two reasons.
        // It needs the PR's *real* head to tell "already covered" from "the
        // author pushed and this is a new round" — `appState.reviewRequests` is
        // up to a poll stale and is simply absent for a PR hidden by the board
        // filters or for a voluntary `crow start-review` on a PR nobody asked
        // you to review, which would pin the decision to `.skip` forever with
        // no way out. And reading `existingReviewSession` *after* the awaits
        // keeps the CROW-406 property the old top-of-function check had: a
        // session that landed while we were fetching is still seen. (Callers
        // are serialized on the review kickoff queue, so this is belt and
        // braces.) The fetch is not extra work — the clone below needs it
        // regardless.
        var staleRoundID: UUID?
        if let existing = appState.existingReviewSession(forPRURL: prURL) {
            let action = IssueTracker.reviewKickoffAction(
                reviewSessionID: existing.id,
                headRefOid: prMetadata.headRefOid,
                linkedSession: existing,
                existingByPRSessionID: existing.id
            )
            switch action {
            case .skip, .create:
                // `.create` is unreachable here (it requires no existing
                // session) — treat it as `.skip` rather than racing the live
                // session with a second one for the same PR.
                Self.logKickoff("skip", "\(prURL) reusing \(existing.id)")
                if selectAfterCreate { appState.selectedSessionID = existing.id }
                return .success(existing.id)
            case .reReview(let staleID):
                // Retired below, once the round budget lets a new round start.
                staleRoundID = staleID
            }
        }

        // The review round budget (crow#1816). Decided after the round guard,
        // which may reuse a live round (no new round, nothing counted), and
        // before the stale round is retired: an automatic kickoff past the
        // budget starts nothing, so it must not end the round that is there.
        // `openReviewRound` keeps that order and is what the tests drive.
        guard let opened = await openReviewRound(
            prURL: prURL, origin: origin, budget: workspaceRoundBudget,
            backend: providerManager?.codeBackend(for: .github),
            retireStaleRound: {
                guard let staleID = staleRoundID else { return }
                // Retire the stale round before creating the new one. Called
                // directly rather than through `appState.onCompleteSession`:
                // that callback is optional and only CrowDaemon wires it, so a
                // nil one would complete nothing and then leave two live
                // sessions on one PR — the CROW-406 double-session this guard
                // exists to prevent. Completing (not deleting) also writes the
                // round's end-of-run analytics snapshot, and makes it invisible
                // to `existingReviewSession`, which is what lets the create
                // below proceed.
                //
                // Keep `crow:reviewing` across the handoff (CROW-1310). The
                // new round starts in this same call; removing the label here
                // would flash it off, and a poll during the clone would sweep
                // it because the old session is already gone.
                Self.logKickoff("reReview", "\(prURL) retiring \(staleID)")
                self.owner.completeSession(id: staleID, keepReviewingLabel: true)
            })
        else {
            // `openReviewRound` logged it as `budgetSpent`, not an error.
            return .failure(ReviewKickoffFailure(reason: "its review round budget is spent"))
        }
        let (round, roundBudget) = opened
        // What the round is told about itself: its number, the diff size, the
        // growth stop's baseline and whether the stop fired, all from crowd's
        // ledger and this fetch, never from the PR body. An operator round
        // measures from its own size.
        let roundArguments = reviewRoundArguments(
            prURL: prURL, round: round, budget: roundBudget, diffLines: prMetadata.diffLines, origin: origin)
        if roundArguments.growthStop {
            Self.logKickoff("growthStop", "\(prURL) round \(round): \(roundArguments.rendered)")
        }

        // Held until the new session exists and the label add has been
        // attempted, so the stale sweep doesn't see a gap (CROW-1310).
        ReviewingLabelService.hold(prURL)
        defer { ReviewingLabelService.release(prURL) }

        // The clone is in use from here on, though the session isn't registered
        // until it is ready (crow#1921): deleting an older round of this PR
        // must keep the folder. Waits for a removal that is already running.
        let clonePath = Self.reviewClonePath(devRoot: devRoot, repoName: repoName, prNumber: prNumber)
        await self.owner.cloneClaims.beginKickoff(path: clonePath)
        defer { self.owner.cloneClaims.endKickoff(path: clonePath) }

        let prep: ReviewClonePrep
        // Detached so the clone stays off the main actor. Cancellation does
        // not cross `Task.detached` on its own — a kickoff timeout cancels
        // *this* task, and without forwarding that cancel the wedged
        // `git checkout` keeps running after the serializer has moved on
        // (CROW-1323).
        let cloneTask = Task.detached(priority: .userInitiated) {
            try await Self.prepareReviewClone(
                prURL: prURL,
                repoSlug: repoSlug,
                repoName: repoName,
                prNumber: prNumber,
                devRoot: devRoot,
                env: env,
                reviewAgentKind: reviewAgentKind,
                reviewBlocking: reviewBlocking,
                reviewInstructions: reviewInstructions,
                prMetadata: prMetadata,
                inlinePrompt: runtime == .sdk,
                roundArguments: roundArguments.rendered
            )
        }
        do {
            prep = try await withTaskCancellationHandler {
                try await cloneTask.value
            } onCancel: {
                cloneTask.cancel()
            }
        } catch {
            return fail(error.localizedDescription)
        }
        if Task.isCancelled {
            return fail("cancelled")
        }

        // Create session
        let session = Session(
            name: "review-\(repoName)-\(prNumber)",
            kind: .review,
            // Reuse the `reviewAgentKind` captured before the clone `await`s
            // (#829 review round 11), NOT a fresh `appState.agentKind(for:)`.
            // `SessionService` is `@MainActor` but the PR-metadata fetch and the
            // `gh repo clone` both suspend, so a config save landing in that
            // window would otherwise make the launching agent differ from the
            // one that gated the `.cursor/`/`.codex/` strip and picked the
            // prompt body — a Claude→Cursor drift would run Cursor unstripped in
            // the hostile clone AND hand it a `/crow-review-pr` slash line it has
            // no engine for. Sampling once makes the strip gate, prompt format,
            // attribution, and launching agent the same value by construction.
            agentKind: reviewAgentKind,
            agentRuntime: runtime,
            ticketTitle: prep.prTitle,
            provider: .github,
            lastReviewedHeadSha: prep.headRefOid,
            reviewAuthor: prMetadata.author.isEmpty ? nil : prMetadata.author,
            parentSessionID: parentSessionID
        )

        let worktree = SessionWorktree(
            sessionID: session.id,
            repoName: repoName,
            repoPath: prep.clonePath,
            worktreePath: prep.clonePath,
            branch: prep.headBranch,
            isPrimary: true
        )

        let prLink = SessionLink(
            sessionID: session.id,
            label: "PR #\(prNumber)",
            url: prURL,
            linkType: .pr
        )

        // A terminal review's agent runs in a managed tmux window. An SDK
        // review's runs in its runner (crow#1635), so it gets no terminal:
        // `launchSDKReview` below starts it.
        var preparedTerminal: SessionTerminal?
        if runtime == .terminal {
            let terminal = SessionTerminal(
                sessionID: session.id,
                name: session.agentKind.displayName,
                cwd: prep.clonePath,
                isManaged: true
            )
            // Backend dispatch — prepareTerminal returns the row with
            // backend/tmuxBinding set and starts the surface or tmux window.
            preparedTerminal = self.owner.prepareTerminal(terminal, trackReadiness: true)
        }

        // Add to state
        appState.sessions.append(session)
        appState.worktrees[session.id] = [worktree]
        appState.terminals[session.id] = preparedTerminal.map { [$0] } ?? []
        appState.links[session.id] = [prLink]
        if let preparedTerminal {
            appState.terminalReadiness[preparedTerminal.id] = .uninitialized
            appState.autoLaunchTerminals.insert(preparedTerminal.id)
        }

        // Persist
        store.mutate { data in
            data.sessions.append(session)
            data.worktrees.append(worktree)
            if let preparedTerminal { data.terminals.append(preparedTerminal) }
            data.links.append(prLink)
        }
        // Count the round only now that it exists (crow#1816): on this
        // session's link, on every other `.pr` link to the PR (the owning
        // work session's included) and in the store's per-PR map, so neither
        // a restart nor the retention reaper resets the count. The PR's first
        // measured round records the growth stop's baseline, and an operator
        // round replaces it.
        recordReviewRoundStarted(
            prURL: prURL, round: round, baseline: roundArguments.baseline,
            replacingBaseline: roundArguments.replacesBaseline, budgeted: roundBudget != nil)

        // Select the new session
        if selectAfterCreate {
            appState.selectedSessionID = session.id
        }

        Self.logKickoff(
            "create",
            "\(prURL) session \(session.id) runtime \(runtime.rawValue) agent \(reviewAgentKind.rawValue) "
                + "round \(round) of \(roundBudget) (\(origin.rawValue))")
        if runtime == .sdk {
            // Not awaited: the runner coming up and taking the first message
            // can take a while, and the kickoff serializer moves on. The
            // terminal review's launch is just as asynchronous (it waits for
            // the shell). A failure falls back to a terminal review.
            let id = session.id
            let prompt = prep.initialPrompt
            Task { @MainActor [weak self] in await self?.launchSDKReview(sessionID: id, prompt: prompt) }
        }
        // The daemon labels the PR. The review clone runs untrusted code, so
        // it is never handed this write. A missing label permission is logged
        // inside the service and does not fail the session we just created.
        await ReviewingLabelService.addOnReviewStart(
            prURL: prURL,
            repo: repoSlug,
            backend: providerManager?.codeBackend(for: .github)
        )
        return .success(session.id)
    }

    /// Why a kickoff on `prURL` may not start, or nil when it may (crow#1916).
    ///
    /// A PR the `gh` viewer wrote is reviewed only in a repo some workspace
    /// lists in ``WorkspaceInfo/selfReviewRepos``. In any other repo an unknown
    /// author or viewer is refused too: Crow can't tell that it isn't a
    /// self-review. An opted-in repo costs no call. The text reaches agents, so
    /// it names no command that turns self-review on, and no `gh` output.
    func selfReviewRefusal(
        prURL: String, repoSlug: String, author: String, config: AppConfig?, backend: CodeBackend?
    ) async -> String? {
        if config?.selfReviews(repoSlug: repoSlug) == true { return nil }
        let author = author.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !author.isEmpty else {
            return "self-review is off for \(repoSlug), and Crow could not read who wrote this PR"
        }
        var viewer = ""
        do {
            viewer = try await backend?.viewerLogin(prURL: prURL)
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        } catch {
            CrowLog.automation("[ReviewKickoff] \(prURL) gh viewer lookup failed: \(error.localizedDescription)")
        }
        guard !viewer.isEmpty else {
            return "self-review is off for \(repoSlug), and Crow could not read which account gh is signed in as"
        }
        // GitHub logins are case-insensitive.
        guard viewer.lowercased() == author.lowercased() else { return nil }
        return "\(author) wrote this PR, and self-review is off for \(repoSlug)"
    }

    /// Kickoff decisions go to `crowd-automation.log`, not only stdout.
    /// Desktop-launched `crowd` leaves stdout on a TTY nobody tails, which
    /// is why a 10-hour wedge left no review-kickoff line (CROW-1323).
    /// `decision` is `create`, `reReview`, `skip`, `budgetSpent` and
    /// `growthStop` (crow#1816), or `error`. Timeout is
    /// logged by `ReviewKickoffSerializer`.
    static func logKickoff(_ decision: String, _ detail: String) {
        CrowLog.automation("[ReviewKickoff] \(decision) \(detail)")
    }

    /// Metadata produced by the off-main-actor `prepareReviewClone` step.
    /// Holds everything the main-actor tail of `createReviewSession` needs to
    /// build the `Session` / `SessionWorktree` / `SessionTerminal` rows.
    /// Internal (not `private`) so `prepareReviewClone` in
    /// `ReviewSessionController+Clone` can return it — Swift `private` is
    /// file-scoped (CROW-1302).
    struct ReviewClonePrep: Sendable {
        let prTitle: String
        let headBranch: String
        let headRefOid: String?
        let clonePath: String
        /// The first message, as written to `.crow-review-prompt.md`. An SDK
        /// review sends it to its runner (crow#1635).
        var initialPrompt: String = ""
    }
}

/// Why a review kickoff started nothing (crow#1863): the text
/// `crowd-automation.log` records for it, for the RPC error.
public struct ReviewKickoffFailure: Error, Sendable, Equatable {
    public let reason: String
    /// Whether the self-review rule refused it (crow#1916). That reason is
    /// Crow's own text, so an MCP caller may read it; other reasons can carry
    /// `gh` output or local paths.
    public let isSelfReviewRefusal: Bool

    public init(reason: String, isSelfReviewRefusal: Bool = false) {
        self.reason = reason
        self.isSelfReviewRefusal = isSelfReviewRefusal
    }

    /// `start-review`'s error: `Could not start a review for <url>: <reason>`,
    /// or without the reason when there is none (a kickoff that timed out).
    public static func message(prURL: String, failure: ReviewKickoffFailure?) -> String {
        let base = "Could not start a review for \(prURL)"
        guard let reason = failure?.reason, !reason.isEmpty else { return base }
        return "\(base): \(reason)"
    }
}
