import Foundation
import CrowCore
import CrowIPC

// MARK: - Retry a stuck auto-merge (CROW-1793)
//
// The watcher latches a PR it gave up on, in memory, keyed by PR URL: the
// `autoMergeInFlight` marker plus its `autoMergePermanentSkips` reason, and the
// per-head `autoUpdateBranchAttempted` guard. Nothing clears those latches but
// a crowd restart. So once a human fixed the blocker (a conflict resolved, a
// repo setting flipped, a review in), the PR still sat as `auto_merge_stuck`
// and had to be merged by hand. `retry-auto-merge` clears the latches for one
// session's PR and re-evaluates it at once, through the same targeted fetch
// `add-merge-label` uses. Every gate still runs on that fresh fetch: a retry
// only gives the watcher a second look, it never merges something the watcher
// wouldn't.

/// What `retry-auto-merge` did, for the RPC receipt.
public struct AutoMergeRetryResult: Sendable, Equatable {
    public let sessionID: UUID
    public let prURL: String
    /// The verdict before the retry, if there was one.
    public let previous: AutoMergeState?
    /// The verdict the re-evaluation published, if any. Nil means the watcher
    /// has nothing to say about the PR (it lost its `crow:merge` label, it is
    /// a draft, it is conflicting, it is closed).
    public let current: AutoMergeState?
    /// Which latches were cleared, as stable tokens.
    public let cleared: [String]
    /// The attempt the re-evaluation started: `none`, `updateBranch`,
    /// `fullSuite` or `directMerge`.
    public let dispatch: String
    /// Set when the retry ran but nothing will merge the PR: the watcher is
    /// off, or the re-evaluation hit the same permanent block.
    public let warning: String?

    public var json: [String: JSONValue] {
        var out: [String: JSONValue] = [
            "ok": .bool(true),
            "session_id": .string(sessionID.uuidString),
            "pr_url": .string(prURL),
            "cleared": .array(cleared.map { .string($0) }),
            "dispatch": .string(dispatch),
        ]
        if let previous { out["previous_state"] = Self.stateJSON(previous) }
        if let current { out["auto_merge_state"] = Self.stateJSON(current) }
        if let warning, !warning.isEmpty { out["warning"] = .string(warning) }
        return out
    }

    /// Same shape as `list-sessions-live`'s `auto_merge_state`.
    static func stateJSON(_ state: AutoMergeState) -> JSONValue {
        .object([
            "phase": .string(state.phase.rawValue),
            "reason": .string(state.reason),
            "message": .string(state.message),
            "permanent": .bool(state.permanent),
        ])
    }
}

extension AutoMergeController {
    /// Run one attempt as a `Task`, recording it in ``attemptsRunning`` while
    /// it runs. Every dispatch in `evaluateAutoMerge` goes through here.
    func runAttempt(prURL: String, _ attempt: @escaping @MainActor (AutoMergeController) async -> Void) {
        attemptsRunning.insert(prURL)
        owner.mergeIO.spawn { [weak self, weak tracker = owner] in
            guard let self, let tracker else { return }
            // `owner` is unowned, and an attempt can outlast the caller.
            defer { withExtendedLifetime(tracker) {} }
            await attempt(self)
            self.attemptsRunning.remove(prURL)
        }
    }

    /// Why the watcher's latches on `prURL` can't be cleared right now, or nil.
    func retryRefusal(prURL: String) -> String? {
        if attemptsRunning.contains(prURL) {
            return "Crow is mid-attempt on this PR's auto-merge right now. Try again in a few seconds."
        }
        if retriesRunning.contains(prURL) {
            return "A retry of this PR's auto-merge is already running. Try again in a few seconds."
        }
        return nil
    }

    /// Clear every latch the watcher holds for `prURL`, and the session's
    /// published verdict, so the next evaluation starts from scratch. Returns
    /// the latches it cleared. Callers check ``retryRefusal(prURL:)`` first.
    ///
    /// Leaves `Session.autoMergeEnabledAt` alone: that records a merge GitHub
    /// accepted or Crow made, which is not a latch on a stuck PR. A retry
    /// clears it only if GitHub says auto-merge is off
    /// (``noticeGitHubAutoMergeOff(sessionID:prURL:)``).
    @discardableResult
    func clearAutoMergeLatches(sessionID: UUID, prURL: String) -> [String] {
        var cleared: [String] = []
        if let reason = autoMergePermanentSkips.removeValue(forKey: prURL) {
            cleared.append("permanent-skip:\(reason)")
        }
        if autoMergeInFlight.remove(prURL) != nil {
            cleared.append("in-flight")
        }
        let headPrefix = "\(prURL)\n"
        let heads = autoUpdateBranchAttempted.filter { $0.hasPrefix(headPrefix) }
        if !heads.isEmpty {
            autoUpdateBranchAttempted.subtract(heads)
            cleared.append("update-branch-attempted")
        }
        let failed = autoUpdateBranchFailureCounts.keys.filter { $0.hasPrefix(headPrefix) }
        if !failed.isEmpty {
            for key in failed { autoUpdateBranchFailureCounts[key] = nil }
            cleared.append("update-branch-failures")
        }
        mergeFailureCounts = mergeFailureCounts.filter { !$0.key.hasPrefix(headPrefix) }
        if fullSuiteFailures.keys.contains(where: { $0.hasPrefix(headPrefix) }) { cleared.append("ci-full-failures") }
        fullSuiteFailures = fullSuiteFailures.filter { !$0.key.hasPrefix(headPrefix) }
        fullSuiteAttempted = fullSuiteAttempted.filter { !$0.hasPrefix(headPrefix) }
        if let (train, repo, number) = owner.actingTrain(forPR: prURL), train.retry(repo: repo, number: number) {
            cleared.append("merge-train-failures")
        }
        // A block the retry hits again is announced again: the operator asked.
        clearAutoMergeBlockNotifications(prURL: prURL)
        appState.autoMergeState.removeValue(forKey: sessionID)
        return cleared
    }

    /// Clear the latches on `session`'s PR and re-evaluate it now (CROW-1793).
    /// Fails with ``RetryRefused`` when an attempt or another retry is running
    /// on the PR, or the session is gone once the fetch returns.
    ///
    /// Order matters. The PR is held in `autoMergeInFlight` while the fresh
    /// state is fetched, so a board poll that runs during the fetch skips it
    /// rather than judging it (and maybe dispatching) from the poll's older
    /// snapshot. Only once the fetch is back are the latches cleared, and the
    /// evaluation runs straight after, with no suspension point between: the
    /// retry's fresh evaluation is the next to judge the PR.
    func retryAutoMerge(
        session: Session, prURL: String
    ) async -> Result<AutoMergeRetryResult, RetryRefused> {
        if let refusal = retryRefusal(prURL: prURL) { return .failure(RetryRefused(message: refusal)) }
        let previous = appState.autoMergeState[session.id]
        let wasInFlight = autoMergeInFlight.contains(prURL)
        retriesRunning.insert(prURL)
        autoMergeInFlight.insert(prURL)
        var fetched = await fetchTargeted(session: session, prURL: prURL, assumeLabel: false)
        // A setting Crow couldn't put in force on the PR is tried again now,
        // before the PR is judged, so a Ship PR can merge on this retry.
        let hadFailures = labelWriteFailures[prURL] != nil
        if hadFailures, let work = mergeSettingWork(sessionID: session.id, byURL: fetched.byURL, now: true) {
            await work(self)
            if labelWriteFailures[prURL] == nil, let pr = fetched.byURL[prURL], !Self.hasAutoMergeLabel(pr: pr),
               appState.sessions.first(where: { $0.id == session.id })?.mergeSetting?.mode == .ship {
                fetched.byURL[prURL] = IssueTracker.withLabels(
                    pr, labels: pr.labels + [LabelInfo(name: Self.autoMergeLabel)])
            }
        }
        if !wasInFlight { await noticeGitHubAutoMergeOff(sessionID: session.id, prURL: prURL) }
        retriesRunning.remove(prURL)

        // The session may have changed (or gone) while the fetch ran.
        guard let current = appState.sessions.first(where: { $0.id == session.id }) else {
            if !wasInFlight { autoMergeInFlight.remove(prURL) }
            return .failure(RetryRefused(message: "The session is gone."))
        }
        var cleared = clearAutoMergeLatches(sessionID: session.id, prURL: prURL)
        if !wasInFlight { cleared.removeAll { $0 == "in-flight" } }
        if hadFailures, labelWriteFailures[prURL] == nil { cleared.append("setting-not-applied") }
        CrowLog.automation(
            "auto-merge: retry requested for \(prURL) (session \(session.id.uuidString)) — cleared "
            + (cleared.isEmpty ? "nothing" : cleared.joined(separator: ",")))
        let outcome = evaluateTargeted(
            session: current, prURL: prURL, fetched: fetched, trigger: "retry-auto-merge")
        let state = appState.autoMergeState[session.id]
        return .success(AutoMergeRetryResult(
            sessionID: session.id, prURL: prURL, previous: previous, current: state,
            cleared: cleared, dispatch: outcome.dispatch.rawValue,
            warning: retryWarning(sessionID: session.id, current: state)))
    }

    /// The receipt's `warning`: the watcher is off, the PR isn't set to Ship,
    /// or the re-evaluation landed on a permanent block again.
    func retryWarning(sessionID: UUID, current: AutoMergeState?) -> String? {
        guard owner.autoMergeWatcherEnabledProvider() || isOnTrain(sessionID) else {
            return "Crow's auto-merge watcher is off, so nothing will merge this PR. Turn it on in "
                + "Settings → Automation, or run `crow automation set --auto-merge-watcher-enabled true`."
        }
        // A Ship PR the fetch found always leaves a verdict here, and one
        // crowd hasn't polled yet has no setting to name.
        if current == nil, let session = appState.sessions.first(where: { $0.id == sessionID }),
           session.mergeSetting != nil, let mode = owner.autonomy(for: session)?.mode, mode != .ship {
            return "This PR is set to \(mode.displayName), so Crow won't merge it. Set it to Ship first."
        }
        if let current, current.reason == AutoMergeSkipReason.settingNotApplied.rawValue { return current.message }
        guard let current, current.phase == .blocked else { return nil }
        return "Retried, and auto-merge is blocked again: \(current.message)"
    }

    struct RetryRefused: Error {
        let message: String
    }
}

extension IssueTracker {
    /// Clear the auto-merge watcher's latches on a session's PR and
    /// re-evaluate it now (CROW-1793). For a PR `list_stuck_sessions` reports
    /// as `auto_merge_stuck` once its blocker is fixed.
    ///
    /// Throws `SessionActionError` for a missing session, a Manager or review
    /// session (the watcher never merges for those), a session with no PR
    /// link, or an attempt already running on the PR.
    public func retryAutoMerge(sessionID: UUID) async throws -> AutoMergeRetryResult {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw SessionActionError.sessionNotFound
        }
        guard !session.isManager else {
            throw SessionActionError.managerSession("retry-auto-merge")
        }
        guard session.kind != .review else {
            throw SessionActionError.reviewSession("retry-auto-merge")
        }
        guard let prLink = appState.links(for: sessionID).first(where: { $0.linkType == .pr }) else {
            throw SessionActionError.noPRLink("retry-auto-merge")
        }
        switch await autoMerge.retryAutoMerge(session: session, prURL: prLink.url) {
        case .success(let result): return result
        case .failure(let refused): throw SessionActionError.busy(refused.message)
        }
    }
}
