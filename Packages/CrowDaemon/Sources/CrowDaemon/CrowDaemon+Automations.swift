import CrowClaude
import CrowCore
import CrowEngine
import CrowPersistence
import Foundation

/// Tracker + terminal automation wiring extracted from `CrowDaemon` (CROW-1279).
/// `wireTrackerAutomations` stays unconditional (no tmux/`SessionService` gate);
/// `wireTerminalAutomations` is the tmux-only half (CROW-782).
extension CrowDaemon {
    /// Wire the terminal-independent half of the automation wiring: the
    /// config-flag providers, plus the outcome hooks that only need `eventHub` to
    /// push a user-facing notification to connected web clients (CROW-768 —
    /// restoring what the retired native NotificationManager did). Each provider
    /// reads `{devRoot}/.claude/config.json` fresh on every poll so Settings edits
    /// take effect without a restart (CROW-581).
    ///
    /// MUST be called unconditionally, not from inside a `if let sessionService`
    /// (i.e. tmux-present) branch: a provider left at its `{ false }` default
    /// disables the whole watcher — `applyAutoMerge`'s first guard — even though
    /// enabling auto-merge and rebasing a branch need no terminal at all
    /// (CROW-782). `internal` (not `private`) so `CrowDaemonTests` can assert the
    /// providers come up armed.
    ///
    /// `autoRespond` is optional here precisely because it's nil without tmux: the
    /// conflict hand-off is then skipped, but the notification still fires.
    @MainActor
    static func wireTrackerAutomations(
        tracker: IssueTracker,
        appState: AppState,
        devRoot: String,
        autoRespond: AutoRespondCoordinator? = nil,
        eventHub: EventHub? = nil
    ) {
        func config() -> AppConfig? { ConfigStore.loadConfig(devRoot: devRoot) }
        // The tracker's hooks are synchronous; the hub is an actor. Hop off in a
        // detached-from-the-caller Task so a broadcast never blocks a watcher.
        func notify(_ event: NotificationEvent, key: String, title: String, body: String) {
            guard let eventHub else { return }
            Task { await eventHub.broadcastNotification(event: event, key: key, title: title, body: body) }
        }
        // Name a session for a notification title, as the native manager did.
        func sessionName(_ id: UUID) -> String {
            appState.sessions.first(where: { $0.id == id })?.name ?? "session"
        }

        // crow:auto — gate only; the dispatch lives in wireTerminalAutomations.
        // The tracker refuses to strip the label when no handler is wired, so an
        // armed provider with no Manager terminal can't burn the trigger (#787).
        tracker.autoCreateWatcherEnabledProvider = { (config()?.autoCreateWatcherEnabled ?? false) }

        // Auto-respond / auto-rebase gates. The rebase + force-push itself runs in
        // the tracker (pure git); only the conflict hand-off needs a terminal.
        tracker.respondToChangesRequestedProvider = { (config()?.autoRespond.respondToChangesRequested ?? false) }
        tracker.autoRebaseAndResolveConflictsProvider = { (config()?.autoRespond.autoRebaseAndResolveConflicts ?? false) }
        // Rebase vs merge (CROW-1544): the session's workspace override, else
        // the global setting. The same resolver feeds the conflict prompt.
        func prUpdateStrategy(_ sessionID: UUID) -> PRUpdateStrategy {
            PRUpdateStrategyResolver.strategy(
                forSessionID: sessionID, appState: appState, config: config(), devRoot: devRoot)
        }
        tracker.prUpdateStrategyProvider = { session in prUpdateStrategy(session.id) }
        // Old PRs go to /crow-catch-up instead of being updated (crow#1811).
        tracker.modernizeAfterDaysProvider = {
            config()?.autoRespond.modernizeAfterDays ?? AutoRespondSettings.defaultModernizeAfterDays
        }

        // Auto re-request review (CROW-921). Needs no terminal at all — the
        // daemon calls the host API directly — which is the point: the PRs it
        // rescues are exactly the ones no prompt can reach.
        tracker.autoReRequestReviewProvider = { (config()?.autoRespond.autoReRequestReview ?? false) }

        // Auto-rebase outcomes. The conflict hand-off dispatches to the session's
        // agent when a coordinator exists, but the notification fires either way —
        // conflicts need a human's attention even with no terminal to paste into.
        tracker.onAutoRebasePushed = { sessionID, _, number, update in
            // Same event name for both; only the copy says what happened. Not
            // read from the setting: `rebase` mode merges some branches too.
            switch update {
            case .rebase:
                notify(.autoRebasePushed, key: sessionID.uuidString,
                       title: "Branch rebased — \(sessionName(sessionID))",
                       body: "PR #\(number) was rebased onto its base and force-pushed.")
            case .merge:
                notify(.autoRebasePushed, key: sessionID.uuidString,
                       title: "Branch updated — \(sessionName(sessionID))",
                       body: "PR #\(number) was updated from base (merged, pushed without force).")
            }
        }
        tracker.onAutoRebaseConflicts = { sessionID, _, number in
            // Only claim the agent was asked to resolve when the prompt actually
            // reached a managed terminal — with no coordinator, no terminal, or a
            // refused review session the body would otherwise mislead (review).
            let result = autoRespond?.dispatchManual(action: .fixConflicts, sessionID: sessionID)
            let body: String
            if result?.isSent == true {
                body = "PR #\(number) has conflicts. Crow asked the agent to resolve them."
            } else if result == .heldForAgentExited {
                // CROW-1540: queued until the agent is relaunched.
                body = "PR #\(number) has conflicts. The agent isn't running; Crow will ask it to resolve them once it is relaunched."
            } else if result == .heldForUsageLimit {
                // CROW-1541: queued behind the agent's usage limit.
                body = "PR #\(number) has conflicts. Crow will ask the agent to resolve them once its usage limit resets."
            } else if result?.isHeld == true {
                // crow#1623: an SDK session's runner isn't attached, or its
                // agent waits on an approval or question.
                body = "PR #\(number) has conflicts. Crow will ask the agent to resolve them once it can take a message."
            } else {
                body = "PR #\(number) has conflicts that need attention."
            }
            notify(.autoRebaseConflicts, key: sessionID.uuidString,
                   // Not "rebase" or "merge": the setting doesn't decide which.
                   title: "Conflicts with base — \(sessionName(sessionID))",
                   body: body)
        }
        // An old PR auto-rebase didn't update (crow#1811): ask the agent to run
        // /crow-catch-up, and tell auto-rebase what became of the prompt. It
        // waits on a prompt that was sent or is held, and retries one that
        // reached no agent, so a PR is never held for an agent nobody asked.
        tracker.onAutoRebaseModernize = { request in
            let result = autoRespond?.dispatchModernize(request)
            let dispatch: AutoRebaseModernizeDispatch
            if result?.isSent == true {
                dispatch = .sent
            } else if let result, result.isHeld {
                dispatch = .held(why: result.skipReason ?? "held")
            } else {
                dispatch = .notSent(why: result?.skipReason ?? "no terminal automations on this daemon")
            }
            let outcome = switch dispatch {
            case .sent: "sent"
            case .held(let why): "held: \(why)"
            case .notSent(let why): "not sent: \(why)"
            }
            CrowLog.automation("auto-rebase: #\(request.prNumber) modernize prompt \(outcome) (session \(request.sessionID))")
            return dispatch
        }
        // Held prompts live in the coordinator's memory. Auto-rebase asks
        // whether a held modernize prompt is still there, and hears when it
        // reaches the agent, so a restart neither strands nor repeats it.
        tracker.modernizePromptQueuedProvider = { sessionID, prURL in
            autoRespond?.isPromptQueued(
                sessionID: sessionID, key: QuickActionPrompts.modernizePromptKey(prURL: prURL)) ?? false
        }
        // crow#1817: each session's agent hears its merge setting's contract from
        // crowd (`IssueTracker.deliverAutonomySeeds`), sent the way auto-respond
        // prompts are and held while the agent can't take it. Without a
        // coordinator there is nowhere to send it, so nothing is marked given.
        if let autoRespond {
            tracker.onAutonomySeed = { sessionID, mode in
                autoRespond.dispatchAutonomySeed(sessionID: sessionID, mode: mode)
            }
        }
        autoRespond?.onPromptDelivered = { [weak tracker] sessionID, key in
            // A held merge-setting seed reached the agent: it has that contract now.
            let seedPrefix = QuickActionPrompts.autonomySeedPromptKeyPrefix
            if key.hasPrefix(seedPrefix) {
                if let mode = SessionAutonomy(rawValue: String(key.dropFirst(seedPrefix.count))) {
                    tracker?.markAutonomySeeded(sessionID: sessionID, mode: mode)
                }
                return
            }
            let prefix = QuickActionPrompts.modernizePromptKey(prURL: "")
            guard key.hasPrefix(prefix) else { return }
            tracker?.markModernizePromptDelivered(sessionID: sessionID, prURL: String(key.dropFirst(prefix.count)))
        }
        // Two prompts about one review and no commit (crow#1919): the agent
        // left it as it was, so only the operator can move it on.
        tracker.onReviewPromptsStopped = { sessionID, number, stop in
            notify(.agentWaiting, key: sessionID.uuidString,
                   title: "Review needs you — \(sessionName(sessionID))",
                   body: "PR #\(number): \(stop.message)")
        }
        // The third auto-rebase outcome, and the one with no automated next
        // step: a dirty worktree, or a branch holding commits `origin` doesn't.
        // Deliberately no `dispatchManual` — there are no conflicts to resolve,
        // and an agent told to "fix" a diverged branch reaches for a reset that
        // would destroy the very commits blocking the rebase (#944). It also
        // carries `conflicts-unresolved`: a head whose conflicts the agent has
        // been asked to fix twice already, where a third prompt is the loop
        // CROW-1453 removed.
        // `state.message` is the daemon's own sentence, rendered verbatim —
        // same contract as `onAutoMergeBlocked` below.
        tracker.onAutoRebaseStuck = { sessionID, _, number, state in
            notify(.autoRebaseStuck, key: sessionID.uuidString,
                   title: "Rebase stuck — \(sessionName(sessionID))",
                   body: "PR #\(number): \(state.message)")
        }

        // Auto-merge (Crow merges a Ship PR once the merge gate passes). The
        // audit line goes to the automation log at the tracker's call site
        // regardless of whether any client is connected to receive the notification.
        tracker.autoMergeWatcherEnabledProvider = { (config()?.autoMergeWatcherEnabled ?? false) }
        // Per-repo merge-without-review opt-in (CROW-1763); read fresh so a
        // `crow workspace edit` takes effect on the next poll.
        tracker.mergeWithoutReviewConfigProvider = { config() }
        // crow#1817: Merge PR follows the watcher's merge-without-review rule.
        autoRespond?.manualMergeRulesProvider = { sessionID, repo in
            .forSession(sessionID, repoSlug: repo, approval: .board, appState: appState, config: config())
        }
        tracker.onAutoMergeEnabled = { sessionID, _, number in
            notify(.autoMergeEnabled, key: sessionID.uuidString,
                   title: "Merged — \(sessionName(sessionID))",
                   body: "PR #\(number) was set to Ship and passed the merge gate, so Crow merged it.")
        }
        // The counterpart, and the one that actually needed a channel: a
        // permanent skip latches, so no later poll re-announces it. Before #888
        // the only trace was one line in crowd-automation.log (CROW-621).
        tracker.onAutoMergeBlocked = { sessionID, _, number, state in
            notify(.autoMergeBlocked, key: sessionID.uuidString,
                   title: "Auto-merge blocked — \(sessionName(sessionID))",
                   body: "PR #\(number): \(state.message)")
        }
    }

    /// Build and start the CI queue controller (crow#1787, experimental).
    /// Terminal-independent like the auto-merge watcher: it only reads GitHub
    /// and adds or removes `ci:full`. It does nothing until
    /// `ciQueue.enabled` is on, read fresh every tick, so the Settings toggle
    /// and `crow ci-queue set` take effect without a restart.
    ///
    /// Its operator decisions arrive as `ciQueueDecision` notifications whose
    /// buttons call the same RPCs as `crow ci-queue`. With respond-to-failed-
    /// checks off, a failed holder's fix goes to its coder through
    /// `autoRespond`, as the skill did with `crow quick-action`.
    @MainActor
    static func startCIQueueController(
        appState: AppState,
        tracker: IssueTracker,
        devRoot: String,
        autoRespond: AutoRespondCoordinator?,
        eventHub: EventHub
    ) -> CIQueueController {
        func config() -> AppConfig? { ConfigStore.loadConfig(devRoot: devRoot) }
        let controller = CIQueueController(
            appState: appState,
            store: CIQueueControlsStore(devRoot: devRoot),
            enabledProvider: { config()?.ciQueue.enabled ?? false })
        controller.autoMergeWatcherEnabledProvider = { config()?.autoMergeWatcherEnabled ?? false }
        // A PR on Hold is never queued, and `leave` is Hold (crow#1977).
        controller.mergeSettingProvider = { [weak tracker] in tracker?.autonomy(for: $0)?.mode }
        controller.holdMerge = { [weak tracker] sessionID in
            _ = try await tracker?.setMergeSetting(sessionID: sessionID, to: .hold, verb: "ci-queue leave")
        }
        // The queue follows the repo's merge-without-review and self-review
        // lists (crow#1909).
        controller.mergeGateRulesProvider = { sessionID, repo in
            .forSession(sessionID, repoSlug: repo, approval: .decision, appState: appState, config: config())
        }
        controller.respondToFailedChecksProvider = { config()?.autoRespond.respondToFailedChecks ?? false }
        controller.dispatchFix = { sessionID in
            autoRespond?.dispatchManual(action: .fixChecks, sessionID: sessionID).isSent == true
        }
        controller.onNotice = { notice in
            let actions = notice.actions.map(\.json)
            Task {
                await eventHub.broadcastNotification(
                    event: .ciQueueDecision, key: notice.url, title: notice.title, body: notice.body,
                    actions: actions)
            }
        }
        // Holds itself through its loop, like the daemon's other polls.
        controller.start()
        return controller
    }

    /// Build and start the merge train (crow#1978) in shadow: `MergeTrain`'s
    /// public initializer takes no way to write to GitHub. It does nothing
    /// until the `merge.trainShadow` trial is on, read fresh every tick.
    @MainActor
    static func startMergeTrain(
        appState: AppState, tracker: IssueTracker, storeURL: URL, devRoot: String
    ) -> MergeTrain {
        func config() -> AppConfig? { ConfigStore.loadConfig(devRoot: devRoot) }
        let train = MergeTrain(
            appState: appState, directory: storeURL.deletingLastPathComponent(),
            enabledProvider: { ExperimentFlags.isOn(.mergeTrainShadow, in: config() ?? AppConfig()) })
        train.mergeSettingProvider = { [weak tracker] in tracker?.autonomy(for: $0)?.mode }
        train.mergeGateRulesProvider = { sessionID, repo in
            .forSession(sessionID, repoSlug: repo, approval: .decision, appState: appState, config: config())
        }
        train.start()
        return train
    }

    /// Start counting what each merge costs (crow#1982). A changed alert is
    /// broadcast, so an open Inbox shows it without a reload.
    @MainActor
    static func startMergeNumbers(
        appState: AppState, storeURL: URL, devRoot: String, eventHub: EventHub
    ) -> MergeNumbersService {
        let service = MergeNumbersService(
            appState: appState,
            url: storeURL.deletingLastPathComponent().appendingPathComponent("merge-numbers.json"),
            io: .live(),
            configProvider: { ConfigStore.loadConfig(devRoot: devRoot) })
        service.onAlertsChanged = { Task { await eventHub.broadcast() } }
        service.start()
        return service
    }

    /// Wire the automation hooks that need somewhere to act: the daemon's Manager
    /// terminal, the session's managed terminal, or `SessionService`. Only called
    /// when the tmux cockpit came up (CROW-581). Notifications for these paths go
    /// to connected web clients over `eventHub` (CROW-768).
    @MainActor
    static func wireTerminalAutomations(
        tracker: IssueTracker,
        appState: AppState,
        sessionService: SessionService,
        autoRespond: AutoRespondCoordinator?,
        devRoot: String,
        reviewSerializer: ReviewKickoffSerializer,
        eventHub: EventHub,
        dispatcher: DeterministicDispatcher
    ) {
        func config() -> AppConfig? { ConfigStore.loadConfig(devRoot: devRoot) }
        // The tracker's hooks are synchronous; the hub is an actor. Hop off in a
        // detached-from-the-caller Task so a broadcast never blocks a watcher.
        func notify(_ event: NotificationEvent, key: String, title: String, body: String) {
            Task { await eventHub.broadcastNotification(event: event, key: key, title: title, body: body) }
        }
        // Name a session for a notification title, as the native manager did.
        func sessionName(_ id: UUID) -> String {
            appState.sessions.first(where: { $0.id == id })?.name ?? "session"
        }

        // CROW-1527: a Claude auto-mode launch whose settings block outside
        // reads. `SessionService` runs the check at launch, logs it and
        // de-duplicates it; this pushes the notification. Crow only reports
        // the setting.
        sessionService.onClaudeOutsideReadsBlocked = { session, finding in
            notify(.claudeOutsideReadsBlocked, key: session.id.uuidString,
                   title: "Claude may stall on approvals — \(session.name)",
                   body: finding.message)
        }

        // crow#1624: the SDK runtime flag is off and a session couldn't be
        // moved to the terminal (its runner won't stop, or no terminal
        // opened). The runtime switch reports it once per problem.
        sessionService.onRuntimeSwitchProblem = { session, body in
            notify(.agentRuntimeFallback, key: session.id.uuidString,
                   title: "SDK runtime switch didn't finish — \(session.name)", body: body)
        }

        // CROW-1540: a work session's agent exited to a shell. Auto-respond
        // holds its prompts and the exit monitor marks the card; both announce
        // an exit once. Crow never relaunches it on its own.
        func notifyAgentExited(_ sessionID: UUID, _ terminal: SessionTerminal, _ reason: AgentExitReason) {
            let body: String
            switch reason {
            case .exited:
                body = "Its terminal is back at a shell. Relaunch the agent to continue."
            case .relaunchTimedOut:
                body = "Crow launched the agent, but none was running after \(Int(AgentExitMonitor.relaunchTimeout))s. Relaunch it by hand."
            case .promptHeld:
                body = "Its terminal is at a shell, so Crow is holding an automated prompt until the agent is relaunched."
            }
            notify(.agentExited, key: sessionID.uuidString,
                   title: "Agent exited — \(sessionName(sessionID))", body: body)
        }
        // Closure literals, not the local function itself: Swift 6.1 won't
        // convert a local function value to the `@MainActor` callback type.
        autoRespond?.onAgentExited = { id, terminal, reason in notifyAgentExited(id, terminal, reason) }
        let agentExitMonitor = AgentExitMonitor(appState: appState, autoRespond: autoRespond)
        agentExitMonitor.onAgentExited = { id, terminal, reason in notifyAgentExited(id, terminal, reason) }
        // Holds itself through its loop, like the daemon's other polls.
        agentExitMonitor.start()

        // crow:auto — run /crow-workspace for a newly-labeled assigned issue
        // (the tracker strips the label after, so once-only). Usually on the
        // primary Manager; when its context is large and its prompt cache has
        // expired, on an extra `auto-dispatch` Manager instead, so the dispatch
        // doesn't pay to rebuild the primary's cache (CROW-1501).
        let autoDispatch = AutoDispatchController(
            appState: appState,
            configProvider: { config() },
            launchCommand: { urls, explore in autoDispatchLaunchCommand(urls: urls, explore: explore) },
            io: AutoDispatchController.IO(
                send: { terminal, text in TerminalRouter.send(terminal, text: text) },
                paneCommands: { TerminalRouter.paneCurrentCommands() },
                createManager: { name, prompt, workspaceID in
                    await sessionService.createManagerSessionOnTheDefaultRuntime(
                        name: name, cwd: devRoot, initialPrompt: prompt, workspaceID: workspaceID)
                },
                // An SDK Manager takes each line as a queued turn, held until
                // its runner can take it (crow#1634).
                deliverToRuntime: { sessionID, text, commandID in
                    try await sessionService.deliverToSDKManager(
                        sessionID: sessionID, text: text, origin: .autoDispatch, commandID: commandID)
                }),
            onRouted: { dispatch in
                // A dropped dispatch (no Manager terminal) announces nothing, as before.
                guard let target = dispatch.sessionID else { return }
                let onPrimary = target == AppState.managerSessionID
                for request in dispatch.requests {
                    // No session exists yet — key the notification on the issue URL.
                    notify(.autoWorkspaceCreated, key: request.url,
                           title: request.explore
                            ? "Auto-creating exploration — \(request.repo)"
                            : "Auto-creating workspace — \(request.repo)",
                           body: "#\(request.number): \(request.title)"
                            + (onPrimary ? "" : " (on \(sessionName(target)))"))
                }
            })
        tracker.onAutoCreateRequest = { issue, kind in
            // Deterministic dispatch (crow#1804): with the flag on, the label
            // runs `start-work --unattended` and CROW-1501's routing above is
            // bypassed; nothing is typed into any Manager. The dispatcher logs
            // the line and sends the notification once the session exists.
            if config()?.deterministicDispatch.enabled == true {
                let request = DispatchRequest(
                    url: issue.url, explore: kind == .explore, unattended: true,
                    origin: kind == .explore ? .explore : .auto,
                    label: "#\(issue.number): \(issue.title)")
                Task { await dispatcher.start([request]) }
                return
            }
            autoDispatch.enqueue(.init(
                url: issue.url, repo: issue.repo, number: issue.number, title: issue.title,
                explore: kind == .explore))
        }

        // Auto-respond to PR transitions (changes-requested / checks-failing) and
        // auto-rebase conflict hand-off — both go through the coordinator, which
        // pastes the prompt into the session's managed terminal.
        if let autoRespond {
            tracker.onPRStatusTransitions = { transitions in
                autoRespond.handle(transitions)
            }
            // The limit on prompts per review (crow#1919) counts what reached
            // an agent, or is held for one.
            autoRespond.onChangesRequestedPrompted = { [weak tracker] in tracker?.noteChangesRequestedPrompt($0) }
            autoRespond.onChangesRequestedPromptLost = { [weak tracker] in tracker?.noteChangesRequestedPromptLost($0) }
            tracker.changesRequestedPromptQueuedProvider = {
                autoRespond.isChangesRequestedPromptQueued(sessionID: $0, prURL: $1)
            }
        }
        // Note: the auto-rebase/auto-merge OUTCOME hooks (onAutoRebasePushed,
        // onAutoRebaseConflicts, onAutoMergeEnabled) and the config-flag providers
        // are wired in `wireTrackerAutomations` instead — they need only `eventHub`
        // (and, for the conflict hand-off, an optional coordinator), so gating them
        // on tmux would silence notifications for automations that still run
        // (CROW-768 + CROW-782).

        // Auto-complete on merge/close, and auto-move-to-inReview when a
        // session's PR opens, run INSIDE the tracker's own refresh via these
        // `AppState` callbacks (not tracker hooks). The app wires them in
        // AppDelegate; the daemon must too, or `autoCompleteFinishedSessions`
        // / `autoCompleteFinishedReviews` compute the right decisions and then
        // no-op against a nil callback — leaving merged PRs' sessions stuck in
        // `.active`. Authority-gated so the daemon only drives them with the
        // app down; while it's up the app's own refresh owns them (CROW-581).
        appState.onCompleteSession = { id in
            sessionService.completeSession(id: id)
        }
        appState.onSetSessionInReview = { id in
            sessionService.setSessionInReview(id: id)
        }

        // Auto-cleanup — the retention reaper asks the tracker to delete a
        // session; run the daemon's own SessionService teardown.
        tracker.onDeleteSession = { id in
            await sessionService.deleteSession(id: id)
        }

        // Each poll, fail the reviews whose clone was deleted (crow#1921).
        tracker.onCheckReviewClones = { sessionService.failReviewsWithLostClone() }

        // Review auto-kickoff — for review requests on repos opted into
        // `autoReviewRepos`, spawn a review session (mirrors the desktop's
        // enqueueReviewKickoff). Fires on every refresh so requests pending at
        // startup are picked up; deduped by a (request, headSHA) fingerprint plus
        // the persisted reviewSessionID, and serialized so a burst can't race
        // duplicate clones. `onNewReviewRequests` is notification-only → dropped.
        //
        // Two kickoff conditions, ported from the legacy `AppDelegate` the
        // headless migration dropped (ADR 0008 / CROW-756): (A) no session yet →
        // create; (B) a linked session's `lastReviewedHeadSha` is stale vs. the
        // PR's current head → complete the stale round and re-review the new head
        // (force-push, or round-2 commits landing before Signal A —
        // `decideReviewCompletions` rule 1 — completed round 1). The SHA-keyed
        // fingerprint makes each head its own round so B isn't blocked by A.
        //
        // Both decisions now live in `SessionService.createReviewSession`, which
        // runs the same `IssueTracker.reviewKickoffAction` against the head it
        // fetches itself (CROW-945). This hook deliberately does NOT pre-decide:
        // it would have to use `request.headRefOid` — a board snapshot up to a
        // poll old — and two callers deciding from two different heads is
        // exactly the divergence that let a round go on shadowing its PR. So
        // this stays a filter + a rate guard, and the service owns the verdict.
        // SHA-keyed dedup lives in the queue: a new head is a fresh round; an
        // unchanged head never re-kicks (also guards the in-flight clone window
        // before the session's link/reviewSessionID land). The fingerprint is
        // cleared when the kickoff returns nil, so a timeout or clone failure
        // is retried on the next poll instead of being stuck until restart
        // (CROW-1323). In-memory only — a daemon restart can re-ask, and
        // `createReviewSession` still refuses to duplicate a live round.
        //
        // Both automatic paths pass their origin, for the kickoff log.
        let kickoffs = AutoReviewKickoffQueue(serializer: reviewSerializer)
        // A review whose clone was deleted (crow#1921): say so, and let the
        // watchers start the PR's next round on the same head.
        sessionService.onReviewFailed = { session, prURL in
            if let prURL { kickoffs.allowRetry(url: prURL) }
            notify(.reviewFailed, key: session.id.uuidString,
                   title: "Review failed — \(session.name)",
                   body: "Its checkout was deleted before the review was posted. "
                       + "Start it again, unless Crow reviews this repo automatically.")
        }
        tracker.onReviewRequestsRefreshed = { requests in
            let patterns = (config()?.workspaces ?? []).flatMap { $0.autoReviewRepos }
            guard !patterns.isEmpty else { return }
            kickoffs.schedule(requests: requests, patterns: patterns) { url in
                await sessionService.createReviewSession(prURL: url, selectAfterCreate: false, origin: .requested)
            }
        }
        // Self-review kickoff (CROW-1767): the viewer's own PRs in
        // `selfReviewRepos` repos, which `review-requested:@me` never lists.
        // Same queue, so one fingerprint per (PR, head) across both paths; same
        // `createReviewSession`, so the round logic (reuse a live round,
        // re-review a new head) is the requested path's. No review request is
        // added: the review session finds it is a self-review on its own
        // (`crow review self-start`, CROW-1766).
        tracker.onSelfReviewCandidates = { candidates in
            guard !candidates.isEmpty else { return }
            kickoffs.schedule(selfReviews: candidates) { url in
                await sessionService.createReviewSession(prURL: url, selectAfterCreate: false, origin: .selfReview)
            }
        }
    }
}
