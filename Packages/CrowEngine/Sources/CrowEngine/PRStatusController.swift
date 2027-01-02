import Foundation
import CrowCore
import CrowProvider

/// PR-status piggyback extracted from `IssueTracker` (CROW-1251). Builds
/// `PRStatus` for each session with a `.pr` link, emits checks-failing /
/// needs-refine transitions, and then drives auto-merge / auto-rebase /
/// auto-re-review in that order. Owns the first-observation skip, needs-refine
/// cooldown, idle-terminal gate, sticky `crow:merge` marker (#838), and the
/// shared steady-state log dedupe. Reaches `appState`, the user-toggle
/// closures, the transition callback, and the three watchers through an
/// unowned back-reference. `refresh()` / `applyFetchedBoard` still drive
/// `applyPRStatuses` in the current order.
@MainActor
final class PRStatusController {
    private unowned let owner: IssueTracker
    private var appState: AppState { owner.appState }

    /// Local alias mirroring `IssueTracker.ViewerPR` (both are `PRRecord`).
    typealias ViewerPR = PRRecord

    init(owner: IssueTracker) { self.owner = owner }

    // MARK: - State

    /// Last observed `PRStatus` per session. Ephemeral (not persisted across
    /// Crow restarts post-CROW-508): only used for in-process `.checksFailing`
    /// edge detection. `.changesRequested` no longer reads from this map —
    /// the stateless `PRStatus.needsRefine` rule derives the answer from the
    /// PR snapshot on every poll.
    /// Internal (not private) so `@testable` tests can seed it without going
    /// through a full poll.
    var previousPRStatus: [UUID: PRStatus] = [:]

    /// The PR each Manager's status is of (crow#2089). A Manager stays open
    /// after its PR merges and may link another one next, whose row must not
    /// show the last one's state.
    private(set) var managerPRURLs: [UUID: String] = [:]

    /// Whether `url`, linked to the Manager, was read merged. A merged PR
    /// never changes, and the Manager keeps its link, so the board needn't
    /// read it on every poll from then on.
    func managerPRIsDone(sessionID: UUID, url: String) -> Bool {
        managerPRURLs[sessionID] == url && appState.pendingMergedPRs[sessionID] == nil
            && appState.prStatus[sessionID]?.isMerged == true
    }

    /// Drop what Crow last said about a Manager's PR, unless it is about `url`,
    /// the one it links now.
    private func forgetManagerPR(sessionID: UUID, unless url: String?) {
        guard let known = managerPRURLs[sessionID], known != url else { return }
        managerPRURLs[sessionID] = nil
        previousPRStatus[sessionID] = nil
        appState.prStatus[sessionID] = nil
        appState.autoMergeState[sessionID] = nil
        appState.mergeAsks[sessionID] = nil
        pendingMergeLabelSessions.remove(sessionID)
    }

    /// PR URLs we've observed at least once in this Crow process. First poll
    /// records the URL but does NOT dispatch — the next poll is the earliest
    /// the stateless "needs refine" rule can emit. Ephemeral; a Crow restart
    /// re-arms the skip so a single duplicate prompt across a restart
    /// (acceptable per CROW-508) is the worst case.
    var seenPRs: Set<String> = []

    /// Per-PR cooldown clock for "needs refine" dispatches. Keyed by PR URL
    /// rather than session UUID so that two sessions linked to the same PR
    /// can't both burn through the cooldown. Ephemeral; after a restart the
    /// cooldown runs from the last prompt recorded on the PR's link instead
    /// (`ChangesRequestedPrompts.lastPromptAt`, crow#1919).
    var lastRefineDispatchAt: [String: Date] = [:]

    /// Per-PR record of the `lastChangesRequestedAt` we most recently posted
    /// a macOS notification for. When a cooldown re-fire dispatches for the
    /// same reviewer submission (same timestamp), the emitted transition
    /// carries `isCooldownReFire = true` so `AppDelegate.onPRStatusTransitions`
    /// skips the notification — the agent re-prompt is still useful, but a
    /// fresh banner every 7 min for the same review is pure noise. A new
    /// reviewer submission advances `lastChangesRequestedAt`, so the very
    /// next dispatch is `isCooldownReFire = false` and notifies again.
    /// Ephemeral; restart cost is one duplicate banner per PR, bounded.
    var lastNotifiedChangesRequestedAt: [String: Date] = [:]

    /// Minimum gap between consecutive "needs refine" dispatches for the same
    /// PR (CROW-508). 7 min is a deliberate middle of the 5–10 min range the
    /// ticket suggested: long enough that an agent thinking through a hard
    /// finding doesn't get re-prompted mid-thought, short enough that a true
    /// stall surfaces within ~3 poll cycles. Constant so it can be tuned if
    /// real-world telemetry calls for it.
    nonisolated static let needsRefineCooldown: TimeInterval = 7 * 60

    /// Last automation line emitted per `(channel, PR URL)`, with its
    /// timestamp (CROW-921). Two callers share it: the gated needs-refine
    /// evaluation and the auto-re-request skip reasons.
    ///
    /// `applyPRStatuses` used to log only when needs-refine *fired*, so a PR
    /// that sat in CHANGES_REQUESTED without ever dispatching left no trace at
    /// all — diagnosing #921 meant pulling `prStatus` out of `crow get-state`
    /// and hand-converting Apple reference-date timestamps. But a line every
    /// poll is ~1440/day/PR, which buries the signal just as effectively. So a
    /// line is emitted when the message *changes* (the interesting event) and
    /// at most hourly otherwise — the same rate-limiting shape
    /// `lastAutoRebaseIdleLogAt` uses. Ephemeral; pruned to live PR URLs.
    var steadyStateLogDedupe: [String: (message: String, at: Date)] = [:]

    /// The prompts recorded for `prURL`'s latest "changes requested" review.
    /// Per PR, not per session: two sessions on one PR share it, as they share
    /// the cooldown.
    private func changesRequestedPrompts(prURL: String) -> ChangesRequestedPrompts? {
        Self.latest(prLinks(url: prURL).compactMap(\.changesRequestedPrompts))
    }

    /// ``changesRequestedPrompts(prURL:)`` of every PR, from one pass over the
    /// links. Don't keep it past the main-actor turn that built it.
    private func changesRequestedPromptsByPR() -> [String: ChangesRequestedPrompts] {
        var records: [String: [ChangesRequestedPrompts]] = [:]
        for link in appState.links.values.joined() where link.linkType == .pr {
            if let record = link.changesRequestedPrompts { records[link.url, default: []].append(record) }
        }
        return records.compactMapValues(Self.latest)
    }

    private static func latest(_ records: [ChangesRequestedPrompts]) -> ChangesRequestedPrompts? {
        records.max { ($0.reviewedAt, $0.prompts) < ($1.reviewedAt, $1.prompts) }
    }

    /// Whether `status`'s change request has had every prompt it gets, so Crow
    /// stops once the gates before that one pass: a first poll, a busy agent or
    /// a cooldown hides the stop without ending it (crow#1987).
    func stopsPrompting(_ status: PRStatus, prURL: String) -> Bool {
        guard owner.respondToChangesRequestedProvider(),
              PRStatus.changesRequestedState(status: status) == .needsRefine,
              let reviewedAt = status.lastChangesRequestedAt,
              let record = changesRequestedPrompts(prURL: prURL), record.covers(reviewAt: reviewedAt)
        else { return false }
        return record.prompts >= ChangesRequestedPrompts.limit
    }

    private func prLinks(url: String) -> [SessionLink] {
        appState.links.values.joined().filter { $0.linkType == .pr && $0.url == url }
    }

    private func setChangesRequestedPrompts(_ record: ChangesRequestedPrompts, prURL: String) {
        for link in prLinks(url: prURL) {
            owner.autoRebase.setLinkRecord(
                \.changesRequestedPrompts, record, sessionID: link.sessionID, linkID: link.id)
        }
    }

    /// See ``IssueTracker/noteChangesRequestedPrompt(_:now:)``.
    func noteChangesRequestedPrompt(_ transition: PRStatusTransition, now: Date) {
        guard transition.kind == .changesRequested, let reviewedAt = transition.changesRequestedAt else { return }
        let record = ChangesRequestedPrompts.adding(
            promptAt: now, forReviewAt: reviewedAt, to: changesRequestedPrompts(prURL: transition.prURL))
        setChangesRequestedPrompts(record, prURL: transition.prURL)
        CrowLog.automation(
            "auto-respond: needs-refine prompt \(record.prompts)/\(ChangesRequestedPrompts.limit) for this review "
            + "— session=\(transition.sessionID.uuidString), pr=\(transition.prURL), "
            + "lastCR=\(Self.iso(record.reviewedAt))")
    }

    /// See ``IssueTracker/noteChangesRequestedPromptLost(_:)``.
    func noteChangesRequestedPromptLost(_ transition: PRStatusTransition) {
        guard transition.kind == .changesRequested, let reviewedAt = transition.changesRequestedAt,
              let record = changesRequestedPrompts(prURL: transition.prURL),
              let updated = record.removingPrompt(forReviewAt: reviewedAt) else { return }
        setChangesRequestedPrompts(updated, prURL: transition.prURL)
        CrowLog.automation(
            "auto-respond: needs-refine prompt never reached the agent, not counted "
            + "— session=\(transition.sessionID.uuidString), pr=\(transition.prURL), "
            + "now \(updated.prompts)/\(ChangesRequestedPrompts.limit)")
    }

    /// Show the session as waiting on the operator, or take that back
    /// (`stopped` false), and tell the operator once per review. Returns
    /// whether it told them just now, which the PR's prompt record then says.
    @discardableResult
    private func publishReviewPromptStop(
        stopped: Bool, record: ChangesRequestedPrompts?, sessionID: UUID, prURL: String, prNumber: Int
    ) -> Bool {
        guard stopped, var record else {
            if appState.reviewPromptStops[sessionID] != nil { appState.reviewPromptStops[sessionID] = nil }
            return false
        }
        let stop = ReviewPromptStop(
            message: "Crow asked the agent \(record.prompts) times to address the changes requested on this PR, "
                + "and no new commit followed. Crow has stopped asking until there is a new review.",
            since: record.lastPromptAt)
        if appState.reviewPromptStops[sessionID] != stop { appState.reviewPromptStops[sessionID] = stop }
        guard !record.operatorNotified else { return false }
        record.operatorNotified = true
        setChangesRequestedPrompts(record, prURL: prURL)
        owner.onReviewPromptsStopped?(sessionID, prNumber, stop)
        return true
    }

    /// Re-emit an unchanged steady-state line at most this often.
    nonisolated static let steadyStateLogHeartbeat: TimeInterval = 3600

    /// Channel prefixes for `steadyStateLogDedupe` keys. Two channels can
    /// describe the same PR in one poll and must not evict each other.
    nonisolated static let needsRefineLogChannel = "needs-refine"
    nonisolated static let autoReReviewLogChannel = "auto-re-request"

    nonisolated static func steadyStateLogKey(channel: String, prURL: String) -> String {
        "\(channel)\n\(prURL)"
    }

    /// Sessions whose PR just had `crow:merge` added via `addMergeLabel` but
    /// whose next fetched snapshot may not yet reflect it (#838). Two windows
    /// leave a fresh label temporarily invisible: an in-flight poll that
    /// *started before* the add will overwrite `prStatus` in `applyPRStatuses`
    /// with pre-label data (clearing the optimistic flag), and GitHub's
    /// read-your-write consistency lag. While a session sits here,
    /// `applyPRStatuses` keeps its merge icon lit (ORs `hasMergeLabel`) and
    /// drops the marker the moment a fetched record actually confirms the label
    /// — so the icon never flickers off between the add and the durable
    /// stale-query/union fixes catching up. Ephemeral; pruned to live sessions.
    /// Internal (not private) so `@testable` tests can seed it without driving
    /// a full `addMergeLabel` (which needs a live backend + `gh` call).
    var pendingMergeLabelSessions: Set<UUID> = []

    // MARK: - Piggyback

    /// Build `PRStatus` for each session with a `.pr` link by looking up the PR
    /// in the viewer-PR payload. No extra gh calls. Emits two kinds of
    /// transitions:
    /// - `.checksFailing`: still edge-detected from `previousPRStatus` so a
    ///   new failing commit only fires once per head.
    /// - `.changesRequested`: stateless `PRStatus.needsRefine` rule (CROW-508).
    ///   Compares the latest CHANGES_REQUESTED review timestamp against the
    ///   latest substantive (non-merge, non-rebase) commit timestamp; emits
    ///   when the review is newer, gated by managed-terminal-idle, the
    ///   `respondToChangesRequested` user setting, the first-observation
    ///   skip (a PR's first poll never dispatches), a per-PR cooldown, and a
    ///   limit of `ChangesRequestedPrompts.limit` prompts per review
    ///   submission, after which the session waits on the operator (crow#1919).
    func applyPRStatuses(viewerPRs: [ViewerPR]) {
        guard !viewerPRs.isEmpty else { return }
        let byURL = Dictionary(viewerPRs.map { ($0.url, $0) }, uniquingKeysWith: IssueTracker.mergePRRecords)

        var transitions: [PRStatusTransition] = []
        let now = Date()
        let respondToChangesRequested = owner.respondToChangesRequestedProvider()
        // Snapshot `seenPRs` BEFORE the loop so the first-observation skip
        // is consistent for every session this poll, regardless of order.
        // Two sessions linked to the same PR URL: if we read live state,
        // session A inserts and session B sees the URL already-seen and
        // dispatches on the very first poll. With the snapshot, both
        // sessions see "not seen yet" → both skip, then we record the
        // URL once. Cooldown still bounds it either way, but the snapshot
        // matches the documented "first poll for a PR never dispatches"
        // behavior precisely. (PR #509 review.)
        let seenPRsAtStart = seenPRs
        var promptRecords = changesRequestedPromptsByPR()
        let sessionsWithPRs = appState.sessions
        // Collect live PR URLs as we go so we can drop stale entries at the
        // end of the pass. Without this, deleting a session (or its `.pr`
        // link) leaves its PR URL in `seenPRs`/`lastRefineDispatchAt`/
        // `lastNotifiedChangesRequestedAt` for the rest of the process —
        // bounded but not strictly clean.
        var livePRURLs: Set<String> = []
        for session in sessionsWithPRs {
            let links = appState.links(for: session.id)
            guard let prLink = links.first(where: { $0.linkType == .pr }) else {
                if session.isManager { forgetManagerPR(sessionID: session.id, unless: nil) }
                publishReviewPromptStop(stopped: false, record: nil, sessionID: session.id, prURL: "", prNumber: 0)
                continue
            }
            if session.isManager { forgetManagerPR(sessionID: session.id, unless: prLink.url) }
            guard let pr = byURL[prLink.url] else { continue }
            livePRURLs.insert(prLink.url)

            var newStatus = Self.buildPRStatus(from: pr)
            let oldStatus = previousPRStatus[session.id]

            // #838: after a successful `addMergeLabel`, keep the merge icon lit
            // until a fetch actually confirms `crow:merge`. An in-flight poll
            // that started before the add carries pre-label data and would
            // otherwise clear the optimistic flag here; GitHub's read-your-write
            // lag can do the same. Once a snapshot reports the label, the
            // durable path (stale-query labels + `unionLabels`) has caught up —
            // drop the marker so a genuine later removal isn't masked. Applied
            // before the assignments below; `hasMergeLabel` isn't a transition
            // input, so this doesn't affect checks-failing/needs-refine edges.
            if pendingMergeLabelSessions.contains(session.id) {
                if newStatus.hasMergeLabel {
                    pendingMergeLabelSessions.remove(session.id)
                } else {
                    newStatus.hasMergeLabel = true
                }
            }

            // CROW-1602: a direct merge already marked this PR merged. Hold
            // that over a poll that started before the merge. Applied before
            // the transitions and the needs-refine gate, so neither acts on a
            // merged PR as if it were open.
            applyPendingMerge(sessionID: session.id, prURL: prLink.url, to: &newStatus, now: now)

            // crow#2089: Crow shows a Manager's PR and never prompts the
            // Manager about it, so no transition and no needs-refine for it.
            // `seenPRs` stays as it is: a work session that links the same PR
            // later still gets its own first observation.
            if session.isManager {
                managerPRURLs[session.id] = prLink.url
                previousPRStatus[session.id] = newStatus
                appState.prStatus[session.id] = newStatus
                continue
            }

            // Checks-failing edge: fire only when transitioning from
            // non-failing to failing. `transitions(from:to:…)` returns at
            // most one `.checksFailing` and handles the `old == nil` first-
            // observation case (only fires if `new` is itself failing).
            transitions.append(contentsOf: PRStatus.transitions(
                from: oldStatus,
                to: newStatus,
                sessionID: session.id,
                prURL: prLink.url,
                prNumber: pr.number
            ))

            // Stateless "needs refine" rule (CROW-508). First-observation
            // skip uses the start-of-poll snapshot so two sessions sharing
            // a PR can't race each other through the gate.
            let terminalIdle = isManagedTerminalIdle(sessionID: session.id)
            let firstObservation = !seenPRsAtStart.contains(prLink.url)
            // The prompts this review submission has had (crow#1919). A newer
            // review isn't covered by the record, so it starts at zero.
            let promptRecord = promptRecords[prLink.url]
            let reviewRecord = newStatus.lastChangesRequestedAt.flatMap { at in
                promptRecord.flatMap { $0.covers(reviewAt: at) ? $0 : nil }
            }
            // A prompt still held for the agent hasn't had its chance: the
            // cooldown before its retry starts once it is out.
            let promptQueued = reviewRecord != nil
                && owner.changesRequestedPromptQueuedProvider(session.id, prLink.url)
            if promptQueued { lastRefineDispatchAt[prLink.url] = now }
            let cooldownOK = cooldownElapsed(
                prURL: prLink.url, lastPromptAt: promptRecord?.lastPromptAt, now: now)
            let refineGate = Self.needsRefineGate(
                status: newStatus,
                toggleOn: respondToChangesRequested,
                isReviewSession: session.kind == .review,
                firstObservation: firstObservation,
                terminalIdle: terminalIdle,
                cooldownElapsed: cooldownOK,
                promptQueued: promptQueued,
                promptsForReview: reviewRecord?.prompts ?? 0
            )
            let toldOperator = publishReviewPromptStop(
                stopped: refineGate == .promptLimit, record: reviewRecord,
                sessionID: session.id, prURL: prLink.url, prNumber: pr.number)
            // Another session on this PR must not tell them again.
            if toldOperator { promptRecords[prLink.url] = changesRequestedPrompts(prURL: prLink.url) }
            if refineGate == nil {
                lastRefineDispatchAt[prLink.url] = now
                // Same-review cooldown re-fire suppresses the macOS
                // notification (the dispatch + agent prompt are still
                // valuable; the banner duplicates info the user already
                // saw). A new reviewer submission advances
                // `lastChangesRequestedAt`, flipping the flag back off so
                // the next dispatch notifies.
                let isCooldownReFire = lastNotifiedChangesRequestedAt[prLink.url] == newStatus.lastChangesRequestedAt
                if !isCooldownReFire {
                    lastNotifiedChangesRequestedAt[prLink.url] = newStatus.lastChangesRequestedAt
                }
                transitions.append(PRStatusTransition(
                    kind: .changesRequested,
                    sessionID: session.id,
                    prURL: prLink.url,
                    prNumber: pr.number,
                    headSha: newStatus.headSha,
                    failedCheckNames: [],
                    isCooldownReFire: isCooldownReFire,
                    changesRequestedAt: newStatus.lastChangesRequestedAt
                ))
                lastNeedsRefineGateCleared(prURL: prLink.url)
                CrowLog.automation(
                    "auto-respond: needs-refine fired — session=\(session.id.uuidString), "
                    + "sha=\(newStatus.headSha ?? ""), lastCR=\(Self.iso(newStatus.lastChangesRequestedAt)), "
                    + "lastCommit=\(Self.iso(newStatus.lastSubstantiveCommitAt)), "
                    + "reFire=\(isCooldownReFire ? "yes" : "no")")
            } else if let gate = refineGate,
                      gate != .reviewSession,
                      newStatus.reviewStatus == .changesRequested,
                      newStatus.isOpen {
                // Suppressed evaluation (CROW-921). Only for PRs actually
                // sitting in CHANGES_REQUESTED — logging every healthy PR
                // every poll would bury the signal it exists to surface.
                // `.reviewSession` is excluded too: a review session's linked
                // PR being changes-requested is the *normal* outcome of a
                // review, not a stall worth a line every hour.
                logNeedsRefineGate(
                    prURL: prLink.url,
                    prNumber: pr.number,
                    status: newStatus,
                    gate: gate,
                    terminalIdle: terminalIdle,
                    cooldownElapsed: cooldownOK,
                    now: now
                )
            }
            seenPRs.insert(prLink.url)

            previousPRStatus[session.id] = newStatus
            appState.prStatus[session.id] = newStatus
        }

        // Prune ephemeral state for PRs no longer linked to any live
        // session. Cheap (Set intersection / dictionary filter) and keeps
        // the maps bounded by current PR count rather than lifetime
        // process activity.
        if !seenPRs.isEmpty { seenPRs.formIntersection(livePRURLs) }
        lastRefineDispatchAt = lastRefineDispatchAt.filter { livePRURLs.contains($0.key) }
        lastNotifiedChangesRequestedAt = lastNotifiedChangesRequestedAt.filter { livePRURLs.contains($0.key) }
        // Steady-state log dedupe is keyed `(channel, url)`, so build the live
        // key set rather than intersecting on URL.
        let liveLogKeys = Set(livePRURLs.flatMap {
            [
                Self.steadyStateLogKey(channel: Self.needsRefineLogChannel, prURL: $0),
                Self.steadyStateLogKey(channel: Self.autoReReviewLogChannel, prURL: $0),
            ]
        })
        steadyStateLogDedupe = steadyStateLogDedupe.filter { liveLogKeys.contains($0.key) }
        // Drop pending merge-label markers for sessions that no longer exist
        // (deleted mid-window). Keyed by session, so intersect with live
        // sessions rather than PR URLs (#838).
        if !pendingMergeLabelSessions.isEmpty {
            pendingMergeLabelSessions.formIntersection(Set(sessionsWithPRs.map { $0.id }))
        }
        // Same for what is known of each session's stuck reasons (crow#1928).
        let liveSessions = Set(sessionsWithPRs.map { $0.id })
        owner.stuckReasonsSettled = owner.stuckReasonsSettled.filter { liveSessions.contains($0.key) }
        owner.autoMerge.judgedWithoutVerdict.formIntersection(liveSessions)
        // Same for direct-merge marks (CROW-1602), plus any past their hold
        // window: a mark whose PR this poll didn't fetch has nothing left to
        // guard once a late poll can't be a stale one.
        if !appState.pendingMergedPRs.isEmpty {
            let liveSessionIDs = Set(sessionsWithPRs.map { $0.id })
            appState.pendingMergedPRs = appState.pendingMergedPRs.filter {
                liveSessionIDs.contains($0.key) && !$0.value.hasExpired(at: now)
            }
        }

        if !transitions.isEmpty {
            owner.onPRStatusTransitions?(transitions)
        }

        owner.withPRSharingIndex { owner.autoMerge.applyAutoMerge(viewerPRs: viewerPRs) }
        owner.autoRebase.applyAutoRebase(viewerPRs: viewerPRs)
        owner.autoReReview.applyAutoReRequestReview(viewerPRs: viewerPRs)
    }

    /// Reconcile `status`, just built from a fetched record for `prURL`, with
    /// the session's ``PendingMergedPR`` mark, if any (CROW-1602).
    ///
    /// - The record says merged: the poll has caught up. Drop the mark.
    /// - The record says open, for the PR that was merged, inside the hold
    ///   window: it came from a poll that started before the merge (or
    ///   GitHub's read-after-write lag). Keep the status merged.
    /// - Anything else, fetched data wins and the mark goes: the session now
    ///   links another PR, the PR came back closed without a merge, or an
    ///   open record arrived after the window, from a poll that started after
    ///   the merge.
    private func applyPendingMerge(sessionID: UUID, prURL: String, to status: inout PRStatus, now: Date) {
        guard let pending = appState.pendingMergedPRs[sessionID] else { return }
        let readsOpen = !status.isMerged && status.isOpen && pending.prURL == prURL
        if readsOpen, !pending.hasExpired(at: now) {
            status.mergeable = .merged
            status.isOpen = false
            return
        }
        if readsOpen {
            CrowLog.info("[IssueTracker] \(prURL) still reads open \(Int(now.timeIntervalSince(pending.mergedAt)))s "
                + "after Crow merged it; showing it open again")
        }
        appState.pendingMergedPRs.removeValue(forKey: sessionID)
    }

    /// Why a needs-refine evaluation did NOT dispatch, or `nil` when it did
    /// (CROW-921). Pure and `nonisolated static` so the gate is unit-testable
    /// without an `IssueTracker`; raw values are grep-stable log strings, the
    /// same convention as `AutoMergeSkipReason` / `AutoRebaseDeferReason`.
    ///
    /// Checked in the order a reader would ask the questions: is the feature
    /// on, is this session even eligible, have we seen the PR before, what
    /// state is the PR in, is the agent free, has the cooldown elapsed, has
    /// this review had all its prompts. The limit comes last, so the last
    /// prompt gets its whole cooldown before the session is called stopped.
    nonisolated static func needsRefineGate(
        status: PRStatus,
        toggleOn: Bool,
        isReviewSession: Bool,
        firstObservation: Bool,
        terminalIdle: Bool,
        cooldownElapsed: Bool,
        promptQueued: Bool = false,
        promptsForReview: Int = 0
    ) -> NeedsRefineGate? {
        if !toggleOn { return .toggleOff }
        if isReviewSession { return .reviewSession }
        if firstObservation { return .firstObservation }
        let state = PRStatus.changesRequestedState(status: status)
        switch state {
        case .notApplicable: return .notChangesRequested
        case .awaitingReviewer: return .awaitingReviewer
        case .awaitingReRequest: return .awaitingReRequest
        case .needsRefine: break
        }
        if promptQueued { return .promptQueued }
        if !terminalIdle { return .agentBusy }
        if !cooldownElapsed { return .cooldown }
        if promptsForReview >= ChangesRequestedPrompts.limit { return .promptLimit }
        return nil
    }

    /// Grep-stable reasons a needs-refine evaluation was suppressed.
    enum NeedsRefineGate: String, Sendable, Equatable {
        case toggleOff = "respond-to-changes-requested-off"
        case reviewSession = "review-session"
        case firstObservation = "first-observation"
        case notChangesRequested = "not-changes-requested-or-no-anchor"
        case awaitingReviewer = "awaiting-reviewer"
        case awaitingReRequest = "awaiting-re-request"
        case agentBusy = "agent-busy"
        case cooldown = "cooldown"
        /// Auto-respond still holds this review's last prompt (crow#1919).
        case promptQueued = "prompt-queued"
        /// This review has had its prompt and its retry: Crow has stopped, and
        /// the session waits on the operator (crow#1919).
        case promptLimit = "prompt-limit"
    }

    /// Forget the last gated line for a PR so the next suppression logs
    /// immediately rather than waiting out the heartbeat — a dispatch means
    /// the situation changed, and the next quiet poll is worth a line.
    private func lastNeedsRefineGateCleared(prURL: String) {
        steadyStateLogDedupe.removeValue(
            forKey: Self.steadyStateLogKey(channel: Self.needsRefineLogChannel, prURL: prURL))
    }

    /// Emit `message` for `(channel, prURL)` unless the identical line was
    /// already emitted for that pair within the heartbeat window. Returns
    /// whether it was emitted, so callers can assert on it in tests.
    @discardableResult
    func logSteadyState(
        channel: String, prURL: String, message: String, now: Date
    ) -> Bool {
        let key = Self.steadyStateLogKey(channel: channel, prURL: prURL)
        if let previous = steadyStateLogDedupe[key],
           previous.message == message,
           now.timeIntervalSince(previous.at) < Self.steadyStateLogHeartbeat {
            return false
        }
        steadyStateLogDedupe[key] = (message: message, at: now)
        CrowLog.automation(message)
        return true
    }

    /// Emit one gated-evaluation line per PR. See `steadyStateLogDedupe`.
    private func logNeedsRefineGate(
        prURL: String,
        prNumber: Int,
        status: PRStatus,
        gate: NeedsRefineGate,
        terminalIdle: Bool,
        cooldownElapsed: Bool,
        now: Date
    ) {
        logSteadyState(
            channel: Self.needsRefineLogChannel,
            prURL: prURL,
            message: "needs-refine: #\(prNumber) gated (reason=\(gate.rawValue), "
                + "state=\(PRStatus.changesRequestedState(status: status).rawValue), "
                + "lastCR=\(Self.iso(status.lastChangesRequestedAt)), "
                + "lastCommit=\(Self.iso(status.lastSubstantiveCommitAt)), "
                + "reviewerReRequested=\(status.changesRequestedReviewerIsPending ? "yes" : "no"), "
                + "idle=\(terminalIdle ? "yes" : "no"), "
                + "cooldown=\(cooldownElapsed ? "ok" : "waiting"))",
            now: now)
    }

    /// True when the managed terminal for the session is at agent-launched
    /// readiness with the agent available to accept a prompt — either
    /// `.idle` (fresh, never run) or `.done` (finished a top-level task and
    /// waiting). `.working` and `.waiting` still gate: firing into a busy
    /// or blocked agent would interrupt it. A pre-launch terminal also
    /// gates, because the agent never had a chance to run.
    private func isManagedTerminalIdle(sessionID: UUID) -> Bool {
        // An SDK session's agent runs in a detached runner, not a pane: a
        // live runner is its launched agent (#1621), and so is a parked one
        // (crow#1818), which the prompt starts again.
        if let sdk = sdkRuntimeState(sessionID: sessionID) {
            guard case .published(let runtime) = sdk, runtime.agentTakesInput else { return false }
            return runtime.activity == .idle || runtime.activity == .done
        }
        guard let managedTerminal = appState.terminals(for: sessionID).first(where: { $0.isManaged }) else {
            return false
        }
        guard appState.terminalReadiness[managedTerminal.id] == .agentLaunched else { return false }
        let state = appState.hookState(for: sessionID).activityState
        return state == .idle || state == .done
    }

    /// True when the session's agent has nothing in flight — either it is
    /// idle/done, or there is no launched agent to wait for (CROW-921).
    ///
    /// Deliberately *not* `isManagedTerminalIdle`, whose "no launched
    /// terminal ⇒ false" is right for prompting (you can't type at an agent
    /// that isn't running) and wrong for re-requesting review (a closed
    /// terminal would recreate exactly the permanent dead-end #921 is about).
    ///
    /// Gating on this at all is safe in a way the needs-refine gate is not:
    /// `.awaitingReRequest` is a *stable* condition — it holds until somebody
    /// adds the request — so waiting for the agent only ever delays the
    /// re-request by a poll or two. It buys the guarantee that Crow doesn't
    /// ping a reviewer (or, in auto-review repos, spawn a review session)
    /// while the agent is still working through finding 2 of 3.
    func agentSettled(sessionID: UUID) -> Bool {
        // An SDK session with no live runner has nothing in flight (#1621).
        if let sdk = sdkRuntimeState(sessionID: sessionID) {
            // Not known yet (crowd is restarting): a runner that is
            // reattaching may be mid-turn, so nothing is settled.
            guard case .published(let runtime) = sdk else { return false }
            guard runtime.runnerIsLive else { return true }
            return runtime.activity == .idle || runtime.activity == .done
        }
        // A Manager's pane isn't managed, and its readiness isn't tracked.
        let isManager = appState.isManagerSession(sessionID)
        let managedTerminal = appState.terminals(for: sessionID).first { $0.isManaged }
        guard isManager || managedTerminal.map({ appState.terminalReadiness[$0.id] == .agentLaunched }) == true else {
            return true
        }
        let state = appState.hookState(for: sessionID).activityState
        return state == .idle || state == .done
    }

    /// An SDK-runtime session's status as the gates see it (#1621).
    private enum SDKRuntimeState {
        /// crowd has published the session's derived status.
        case published(RuntimeSessionStatus)
        /// Nothing published yet: the first seconds after a restart, while
        /// the runners reattach and the event store loads.
        case notYetKnown
    }

    /// The SDK session's status, nil for a terminal session. Once crowd
    /// publishes, a session with nothing published has had no runner (see
    /// `AgentStateReport.runtimeStatus`).
    private func sdkRuntimeState(sessionID: UUID) -> SDKRuntimeState? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              session.agentRuntime == .sdk else { return nil }
        if let published = AgentStateReport.publishedRuntimeStatus(for: session, appState: appState) {
            return .published(published)
        }
        guard appState.runtimeStatusPublishing else { return .notYetKnown }
        return .published(AgentStateReport.runtimeStatus(for: session, appState: appState))
    }

    /// True when no prior dispatch is recorded for this PR or the cooldown
    /// has elapsed since the last one. Driven by `needsRefineCooldown`.
    /// `lastPromptAt`, from the PR's link, stands in after a restart.
    private func cooldownElapsed(prURL: String, lastPromptAt: Date?, now: Date) -> Bool {
        guard let last = lastRefineDispatchAt[prURL] ?? lastPromptAt else { return true }
        return now.timeIntervalSince(last) >= Self.needsRefineCooldown
    }

    /// ISO-8601 timestamp string for logging, or "-" for nil.
    nonisolated static func iso(_ date: Date?) -> String {
        guard let date else { return "-" }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: date)
    }

    /// Pure projection of a provider PR record onto the UI-facing `PRStatus`.
    /// `nonisolated static` (like `shouldAttemptAutoMerge`) because it touches
    /// no tracker state — which also makes it directly unit-testable.
    nonisolated static func buildPRStatus(from pr: ViewerPR) -> PRStatus {
        // Checks
        let checksPass: PRStatus.CheckStatus
        var failedChecks: [String] = []
        var awaitsFullSuite = false
        switch pr.checksState {
        case "SUCCESS":
            checksPass = .passing
        case "FAILURE", "ERROR":
            // corveil/corveil's fail-closed `CI Gate` reports red *on purpose*
            // before `ci:full`/approval, and again through the in-flight window
            // while the post-label suite runs (ADR 0082 decision 5, CROW-3716).
            // Suppress those expected reds so Crow neither reports a regression
            // nor fires respond-to-failed-checks — which would `synchronize` the
            // PR and cancel the very run about to go green. All of this is a
            // no-op on every repo without the convention.
            let ciFull = CIGateConvention.hasFullSuiteLabel(pr.labels)
            // When a failing self-review (CROW-1767) is the only red, both are
            // empty: the parser keeps `crow/review` out of `failedCheckNames`
            // and `hasNonGateTerminalNonSuccess`. It is a review verdict,
            // answered by the `.selfReviewFailed` prompt, so it must not also
            // read as failing CI and fire respond-to-failed-checks with nothing
            // to fix.
            // An errored one (crow#1921) is no verdict, and no failing CI either.
            let onlySelfReviewRed = (pr.selfReviewState == .failing || pr.selfReviewState == .errored)
                && pr.failedCheckNames.isEmpty && !pr.hasNonGateTerminalNonSuccess
            // The label persists through the in-flight window even when the
            // dependent `CI Gate` check run doesn't exist yet, so either signal
            // marks a convention PR.
            let conventionPR = pr.ciGatePresent || ciFull
            if onlySelfReviewRed {
                checksPass = .unknown
            } else if !conventionPR {
                checksPass = .failing
                failedChecks = pr.failedCheckNames
            } else if pr.anyCheckPending {
                // The gated run has not settled. Its authoritative `CI Gate`
                // conclusion hasn't posted yet, and a sibling worker that has
                // already failed does NOT make the PR actionable — reacting now
                // cancels the in-flight suite. Stay pending until it settles.
                checksPass = .pending
            } else {
                let effective = CIGateConvention.actionableFailedChecks(
                    rawFailed: pr.failedCheckNames,
                    ciFullPresent: ciFull,
                    hasOtherTerminalNonSuccess: pr.hasNonGateTerminalNonSuccess
                )
                if effective.isEmpty {
                    // Only an expected `CI Gate` red remained: the pre-approval
                    // fail-closed state, or a stale lone gate red. Not-yet-run,
                    // never failing. A PR whose latest run of every check
                    // passed never gets here: the parser already turned its
                    // stale-red rollup into SUCCESS (CROW-1675).
                    checksPass = .unknown
                    awaitsFullSuite = !ciFull
                } else {
                    checksPass = .failing
                    failedChecks = effective
                }
            }
        case "PENDING", "EXPECTED":
            checksPass = .pending
        default:
            checksPass = .unknown
        }

        // Reviews — prefer reviewDecision (branch protection); fall back to latestReviews
        let reviewStatus = PRStatus.ReviewStatus.from(
            reviewDecision: pr.reviewDecision, latestReviewStates: pr.latestReviewStates)

        // Merge — PR state first (MERGED set by the stale-PR follow-up query),
        // then fall back to mergeable for OPEN PRs.
        let mergeStatus: PRStatus.MergeStatus
        if pr.state == "MERGED" {
            mergeStatus = .merged
        } else {
            switch pr.mergeable {
            case "MERGEABLE": mergeStatus = .mergeable
            case "CONFLICTING": mergeStatus = .conflicting
            default: mergeStatus = .unknown
            }
        }

        return PRStatus(
            checksPass: checksPass,
            reviewStatus: reviewStatus,
            mergeable: mergeStatus,
            failedCheckNames: failedChecks,
            headSha: pr.headRefOid.isEmpty ? nil : pr.headRefOid,
            isOpen: pr.state == "OPEN",
            lastChangesRequestedAt: pr.lastChangesRequestedAt,
            lastSubstantiveCommitAt: pr.lastSubstantiveCommitAt,
            // Reviewer-scoped, not PR-wide: an unrelated reviewer who is still
            // pending from the original request must not read as "the ball is
            // with the reviewer" (review of #930).
            changesRequestedReviewerIsPending: PRStatus.changesRequestedReviewerIsPending(
                changesRequestedReviewers: pr.changesRequestedReviewerLogins,
                pendingReviewers: pr.pendingReviewerLogins,
                anyPendingRequest: pr.hasPendingReviewRequest
            ),
            // Same case-insensitive match `shouldAttemptAutoMerge` gates on —
            // surfaced for the UI so the sidebar can show "labeled for merge"
            // separately from "auto-merge already enabled" (CROW-773).
            hasMergeLabel: pr.labels.contains {
                $0.name.caseInsensitiveCompare(AutoMergeController.autoMergeLabel) == .orderedSame
            },
            // Whether this PR's checks include `CI Gate` (ADR 0082, CROW-3716).
            usesCIGate: pr.ciGatePresent,
            fullSuite: fullSuiteState(of: pr),
            awaitsFullSuite: awaitsFullSuite,
            reviewingBy: pr.reviewingStatus?.reviewer(of: pr.url) ?? pr.reviewingBy,
            selfReviewState: pr.selfReviewState
        )
    }

    /// The suite's state on a PR that carries `ci:full`, nil without it
    /// (crow#2007). Read from `CI Gate`, not from the whole rollup, so a red
    /// check outside the suite doesn't read as a failed suite. While any
    /// check is pending it is running: a gate red from before the label can
    /// still be there then.
    nonisolated static func fullSuiteState(of pr: ViewerPR) -> PRStatus.FullSuiteState? {
        guard CIGateConvention.hasFullSuiteLabel(pr.labels) else { return nil }
        if pr.anyCheckPending { return .running }
        let failed = CIGateConvention.actionableFailedChecks(
            rawFailed: pr.failedCheckNames, ciFullPresent: true,
            hasOtherTerminalNonSuccess: pr.hasNonGateTerminalNonSuccess)
        if failed.contains(CIGateConvention.checkName) { return .failed }
        // Neither red nor green: no gate on this head yet, a cancelled one, or
        // a lone red left from before the label.
        return pr.ciGatePassed ? .passed : .pending
    }
}

// MARK: - IssueTracker compatibility surface (CROW-1251)
//
// Preserves the `IssueTracker.<symbol>` / `tracker.<member>` spelling used by
// the tests, by `addMergeLabel`, and by auto-re-review (owner.logSteadyState /
// owner.agentSettled / IssueTracker.buildPRStatus). All logic and state live
// on `PRStatusController`.
extension IssueTracker {
    typealias NeedsRefineGate = PRStatusController.NeedsRefineGate

    func applyPRStatuses(viewerPRs: [ViewerPR]) {
        prStatus.applyPRStatuses(viewerPRs: viewerPRs)
    }

    nonisolated static func needsRefineGate(
        status: PRStatus,
        toggleOn: Bool,
        isReviewSession: Bool,
        firstObservation: Bool,
        terminalIdle: Bool,
        cooldownElapsed: Bool,
        promptQueued: Bool = false,
        promptsForReview: Int = 0
    ) -> NeedsRefineGate? {
        PRStatusController.needsRefineGate(
            status: status,
            toggleOn: toggleOn,
            isReviewSession: isReviewSession,
            firstObservation: firstObservation,
            terminalIdle: terminalIdle,
            cooldownElapsed: cooldownElapsed,
            promptQueued: promptQueued,
            promptsForReview: promptsForReview
        )
    }

    @discardableResult
    func logSteadyState(
        channel: String, prURL: String, message: String, now: Date
    ) -> Bool {
        prStatus.logSteadyState(channel: channel, prURL: prURL, message: message, now: now)
    }

    func agentSettled(sessionID: UUID) -> Bool {
        prStatus.agentSettled(sessionID: sessionID)
    }

    nonisolated static func iso(_ date: Date?) -> String {
        PRStatusController.iso(date)
    }

    nonisolated static func buildPRStatus(from pr: ViewerPR) -> PRStatus {
        PRStatusController.buildPRStatus(from: pr)
    }

    nonisolated static var needsRefineCooldown: TimeInterval { PRStatusController.needsRefineCooldown }
    nonisolated static var steadyStateLogHeartbeat: TimeInterval { PRStatusController.steadyStateLogHeartbeat }
    nonisolated static var needsRefineLogChannel: String { PRStatusController.needsRefineLogChannel }
    nonisolated static var autoReReviewLogChannel: String { PRStatusController.autoReReviewLogChannel }

    nonisolated static func steadyStateLogKey(channel: String, prURL: String) -> String {
        PRStatusController.steadyStateLogKey(channel: channel, prURL: prURL)
    }

    var previousPRStatus: [UUID: PRStatus] {
        get { prStatus.previousPRStatus } set { prStatus.previousPRStatus = newValue }
    }
    var seenPRs: Set<String> {
        get { prStatus.seenPRs } set { prStatus.seenPRs = newValue }
    }
    var lastRefineDispatchAt: [String: Date] {
        get { prStatus.lastRefineDispatchAt } set { prStatus.lastRefineDispatchAt = newValue }
    }
    var lastNotifiedChangesRequestedAt: [String: Date] {
        get { prStatus.lastNotifiedChangesRequestedAt } set { prStatus.lastNotifiedChangesRequestedAt = newValue }
    }
    var steadyStateLogDedupe: [String: (message: String, at: Date)] {
        get { prStatus.steadyStateLogDedupe } set { prStatus.steadyStateLogDedupe = newValue }
    }
    var pendingMergeLabelSessions: Set<UUID> {
        get { prStatus.pendingMergeLabelSessions } set { prStatus.pendingMergeLabelSessions = newValue }
    }
}
