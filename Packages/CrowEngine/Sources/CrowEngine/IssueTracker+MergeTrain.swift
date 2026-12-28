import CrowCore
import CrowProvider
import Foundation

// MARK: - Leaving a PR to the merge train (crow#1983, ADR 0047)
//
// In a repo where the train acts, it alone adds or removes `ci:full`, updates a
// branch for being behind, and merges. The auto-merge and auto-rebase watchers
// ask here before each of those, and once more right before the write, since
// the operator can turn the train on in between.

extension IssueTracker {
    /// The train, when it acts in the repo of the PR at `url`, with that repo
    /// and the PR's number.
    func actingTrain(forPR url: String) -> (train: MergeTrain, repo: String, number: Int)? {
        guard let mergeTrain, let (repo, number) = CIQueueTracked.parse(url: url), mergeTrain.acts(in: repo) else {
            return nil
        }
        return (mergeTrain, repo, number)
    }

    /// Take `ci:full` off a PR that was put on Hold, through the train where it
    /// acts.
    func takeFullSuiteLabelOff(prURL: String, backend: CodeBackend) async throws {
        guard let (train, repo, number) = actingTrain(forPR: prURL) else {
            return try await backend.removeLabel(prURL: prURL, name: CIGateConvention.fullSuiteLabel)
        }
        if let error = await train.takeLabelOff(repo: repo, number: number) {
            throw SessionActionError.providerFailed(error.message)
        }
    }
}

extension AutoMergeController {
    /// ``evaluateAutoMerge(session:byURL:)`` for a Ship PR the train merges:
    /// only says where the PR is. Nil when no train acts in its repo.
    func leaveToTrain(session: Session, prURL: String, pr: ViewerPR?) -> AutoMergeOutcome? {
        guard let (train, repo, number) = owner.actingTrain(forPR: prURL) else { return nil }
        let outcome = AutoMergeOutcome(skip: "#\(number):\(AutoMergeSkipReason.mergeTrain.rawValue)")
        // Its row already says why these don't merge, and a merged PR's says so.
        if let pr, let reason = Self.autoMergeSkipReason(pr: pr, session: session) {
            if reason == .noMergeLabel ? !publishSettingNotApplied(session: session, prURL: prURL) : reason != .alreadyEnabled {
                publishAutoMergeVerdict(reason, session: session, pr: pr)
            }
            return outcome
        }
        switch train.block(repo: repo, number: number) {
        case .notOurs: publishAutoMergeVerdict(.noCrowSessionTrailer, session: session, pr: pr)
        case .failed(let error):
            publishAutoMergeVerdict(.mergeTrainFailed, session: session, pr: pr, gateReasons: error)
        case nil:
            publishAutoMergeVerdict(
                .mergeTrain, session: session, pr: pr, gateReasons: train.waitingFor(repo: repo, number: number))
        }
        return outcome
    }

    /// The train merged `pr`: record it as this watcher records its own merges,
    /// so the session's row, its notification and the one-shot guard are the
    /// same whoever pressed the button on GitHub.
    func recordTrainMerge(sessionID: UUID, prURL: String, number: Int, head: String) {
        // Until the board poll sees the merge, nothing else may look at it.
        autoMergeInFlight.insert(prURL)
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else { return }
        recordAutoMergeSuccess(session: session, prURL: prURL, number: number, head: head)
    }
}

// MARK: - `ci:full` where no train acts (crow#1983)

extension AutoMergeController {
    /// Whether Crow adds `ci:full` to `pr` now: it is set to Ship, its review
    /// passes, and all it lacks is the suite `ci:full` starts. The reviewer's
    /// skill used to add it. The merge train does where it acts, and the CI
    /// queue while that is on, so then this doesn't.
    nonisolated static func needsFullSuiteLabel(pr: ViewerPR, verdict: MergeGateVerdict) -> Bool {
        !verdict.pass && verdict.reasons.allSatisfy { $0 == .checksNotPassing || $0 == .notClean }
            && PRStatusController.buildPRStatus(from: pr).awaitsFullSuite
    }

    /// Add `ci:full` to a Ship PR, once per head. A failure that passes by
    /// itself is tried again on the next poll, any other
    /// ``maxMergeFailures`` times.
    func attemptFullSuiteLabel(session: Session, pr: ViewerPR, headKey: String) async {
        defer { autoMergeInFlight.remove(pr.url) }
        guard let backend = codeBackend(for: session), Self.canMirrorLabel(backend) else { return }
        do {
            guard try await prHasCrowAuthoredCommit(pr: pr, backend: backend) else {
                fullSuiteFailures[headKey] = nil
                autoMergePermanentSkips[pr.url] = AutoMergeSkipReason.noCrowSessionTrailer.rawValue
                publishAutoMergeVerdict(.noCrowSessionTrailer, session: session, pr: pr)
                return
            }
            // Any of these may have changed while the commits were read.
            guard owner.actingTrain(forPR: pr.url) == nil, !owner.ciQueueEnabledProvider(),
                  let current = appState.sessions.first(where: { $0.id == session.id }),
                  owner.autonomy(for: current)?.mode == .ship else {
                fullSuiteAttempted.remove(headKey)
                return
            }
            try await backend.addFullSuiteLabel(prURL: pr.url)
            fullSuiteFailures[headKey] = nil
            autoMergePermanentSkips[pr.url] = nil
            CrowLog.automation(
                "auto-merge: added ci:full to #\(pr.number) \(pr.repoNameWithOwner), which is set to Ship and waits "
                + "only for its full suite (\(pr.headRefOid.prefix(7)))")
        } catch {
            let message = String(Self.failureText(error).prefix(200))
            let passing = Self.isPassingFailure(message)
            let count = (fullSuiteFailures[headKey]?.count ?? 0) + (passing ? 0 : 1)
            fullSuiteFailures[headKey] = (count, message)
            if count < Self.maxMergeFailures { fullSuiteAttempted.remove(headKey) }
            CrowLog.automation(
                "auto-merge: couldn't add ci:full to #\(pr.number) "
                + "(\(passing ? "passing" : "try \(count) of \(Self.maxMergeFailures)")): \(message)")
        }
    }
}

// MARK: - Merge PR where the train acts (crow#1983)

extension IssueTracker {
    /// Whether **Merge PR** on this session goes to the merge train.
    public func mergesOnTrain(sessionID: UUID) -> Bool { autoMerge.isOnTrain(sessionID) }

    /// The operator pressed **Merge PR** where the train acts: set the PR to
    /// Ship and put it at the front. Nil when no train acts in its repo.
    ///
    /// A PR the train could never take is refused at once, with the reason:
    /// closed, a draft, conflicting, changed since the operator looked, or not
    /// approved as an unattended merge needs. Red or missing checks don't
    /// refuse it: running them is what the train is for.
    public func putAtFrontOfTrain(
        sessionID: UUID, prURL: String, snapshot: PRMergeSnapshot, expectedHeadSha: String?, caller: UUID?
    ) async -> ManualMergeResult? {
        guard let (_, repo, number) = actingTrain(forPR: prURL) else { return nil }
        // The setting is the PR's: a review session's click counts for the
        // session that wrote it, when that is here.
        let target = workSession(linkingPR: prURL) ?? appState.sessions.first { $0.id == sessionID }
        guard let target else { return .failed(reason: "the session is gone") }

        let facts = MergeGateFacts(snapshot)
        var rules = mergeGateRules(sessionID: target.id, repoSlug: repo, approval: .decision)
        // As a Ship PR, which it is about to be.
        if AutoMergeController.sessionEligibleForAutoMerge(target) { rules.approval = .unattended }
        switch ManualMergePolicy.decide(
            snapshot, expectedHeadSha: expectedHeadSha, canUpdateBranch: true, rules: rules) {
        case .refuse(let gate, let reason) where [.notOpen, .draft, .headUnknown, .headChanged, .conflicting].contains(gate):
            return .refusedByTrain(gate: gate, reason: reason)
        default: break
        }
        let review = MergeGate.reviewReasons(facts, rules: rules).filter { $0 != .noChecksRan }
        guard review.isEmpty else {
            return .refusedByTrain(
                gate: .notApproved,
                reason: "PR #\(number) can't go on the merge train: " + review.map { $0.sentence(facts) }.joined(separator: "; "))
        }

        if AutoMergeController.sessionEligibleForAutoMerge(target), autonomy(for: target)?.mode != .ship {
            do {
                for warning in try await setMergeSetting(sessionID: target.id, to: .ship, caller: caller, verb: "Merge PR") {
                    CrowLog.automation("merge-train: \(repo)#\(number): \(warning)")
                }
            } catch {
                return .refusedByTrain(gate: .mergeSetting, reason: error.localizedDescription)
            }
        }
        // It may have been turned off while the setting was written. The PR is
        // on Ship by now, so the auto-merge watcher takes it.
        guard let (train, _, _) = actingTrain(forPR: prURL) else {
            return .onTrain(prNumber: number, next: "Crow merges it once the merge gate passes")
        }
        let behind = train.putFirst(repo: repo, number: number, sessionID: target.id)
        return .onTrain(
            prNumber: number,
            next: behind.map { "Crow merges it after #\($0), whose suite is already paid for" }
                ?? "Crow updates it, runs its suite and merges it")
    }
}

// MARK: - Joining the two

extension IssueTracker {
    /// Hand the train what it needs of this tracker, and this tracker the train.
    /// From here on the watchers and Merge PR leave the repos it acts in to it.
    public func attach(_ train: MergeTrain, autoRespond: AutoRespondCoordinator?) {
        mergeTrain = train
        train.mergeSettingProvider = { [weak self] in self?.autonomy(for: $0)?.mode }
        train.crowAuthoredProvider = { [weak self] pr, sessionID in
            await self?.isCrowAuthored(pr, sessionID: sessionID) ?? .failure(CIQueueIOError("crowd is stopping"))
        }
        train.onMerged = { [weak self, weak autoRespond] sessionID, pr, asked in
            guard let self, let session = appState.sessions.first(where: { $0.id == sessionID }) else { return }
            // As the session links it: that is what the watchers go by.
            let url = appState.links(for: sessionID).first {
                $0.linkType == .pr && CIQueueTracked.parse(url: $0.url)?.number == pr.number
            }?.url ?? pr.url
            if AutoMergeController.sessionEligibleForAutoMerge(session) {
                autoMerge.recordTrainMerge(sessionID: sessionID, prURL: url, number: pr.number, head: pr.head)
            }
            autoRespond?.markPRMerged(sessionID: sessionID, prURL: url, headSha: pr.head)
            if asked {
                _ = autoRespond?.notifyAgentOfMerge(
                    sessionID: sessionID, prNumber: pr.number, prURL: url, branch: pr.headRef)
            }
        }
        autoRespond?.mergeTrainHandoff = { [weak self] sessionID, prURL, snapshot, expectedHeadSha, caller in
            await self?.putAtFrontOfTrain(
                sessionID: sessionID, prURL: prURL, snapshot: snapshot, expectedHeadSha: expectedHeadSha, caller: caller)
        }
    }

    /// Whether a commit of `pr` carries the trailer of a session here. A PR has
    /// commits, so an answer without any is one that couldn't be read.
    private func isCrowAuthored(_ pr: CIQueuePR, sessionID: UUID) async -> Result<Bool, CIQueueIOError> {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let backend = codeBackend(for: session), let (repo, _) = CIQueueTracked.parse(url: pr.url) else {
            return .failure(CIQueueIOError("its session has no GitHub backend"))
        }
        do {
            let commits = try await backend.fetchCrowAuthoredCommits(prURL: pr.url, repoSlug: repo, prNumber: pr.number)
            guard !commits.isEmpty else { return .failure(CIQueueIOError("GitHub listed no commits for it")) }
            attribution.recordPRAttribution(
                pr: PRRecord(
                    number: pr.number, url: pr.url, state: pr.state, headRefName: pr.headRef, headRefOid: pr.head,
                    baseRefName: pr.base, repoNameWithOwner: Self.repoSlug(fromPRURL: pr.url)),
                commits: commits)
            return .success(AutoMergeController.crowAuthored(
                commitMessages: commits.map(\.message), knownSessionIDs: Set(appState.sessions.map(\.id))))
        } catch {
            return .failure(CIQueueIOError(
                "couldn't read its commits: \(AutoMergeController.failureText(error).prefix(300))"))
        }
    }
}
