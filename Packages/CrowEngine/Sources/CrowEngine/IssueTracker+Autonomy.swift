import Foundation
import CrowCore
import CrowIPC
import CrowProvider

// MARK: - Session merge modes (crow#1817)
//
// Full-send / full-stop, behind the `session.autonomy` trial flag. crowd does
// the mechanics and the enforcement: `add-merge-label` refuses a full-stop
// session (`IssueTracker.addMergeLabel`), the watcher skips it and holds a
// full-send session's merge on the merge gate (`AutoMergeController`), and the
// verbs below report the gate and turn a PR into a draft on pushback. The
// agent only judges what counts as pushback.

extension IssueTracker {
    /// The merge mode in force for `session`, or nil when the `crow:merge`
    /// label decides (the flag is off for it, or it has a ticket and no mode
    /// of its own). See ``SessionAutonomy/resolve(session:links:worktrees:config:)``.
    public func autonomy(for session: Session) -> SessionAutonomy.Resolution? {
        SessionAutonomy.resolve(
            session: session,
            links: appState.links(for: session.id),
            worktrees: appState.worktrees(for: session.id),
            config: mergeWithoutReviewConfigProvider())
    }

    /// Whether the `session.autonomy` flag is on for `session` (or, with no
    /// session, globally).
    public func autonomyFlagOn(for session: Session?) -> Bool {
        guard let config = mergeWithoutReviewConfigProvider() else { return false }
        return ExperimentFlags.isOn(.sessionAutonomy, session: session, in: config)
    }

    /// The merge gate's review rules for a PR of `sessionID` in `repoSlug`:
    /// see ``MergeGateRules/forSession(_:repoSlug:approval:appState:config:)``.
    /// Merge PR passes `.board`, the CI queue `.decision`.
    public func mergeGateRules(sessionID: UUID?, repoSlug: String, approval: MergeGateApproval) -> MergeGateRules {
        .forSession(
            sessionID, repoSlug: repoSlug, approval: approval, appState: appState,
            config: mergeWithoutReviewConfigProvider())
    }

    /// The work session (not a Manager, not a review) that links `prURL`.
    func workSession(linkingPR prURL: String) -> Session? {
        let wanted = prURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return appState.sessions.first { session in
            !session.isManager && session.kind != .review
                && appState.links(for: session.id).contains {
                    $0.linkType == .pr && $0.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted
                }
        }
    }

    // MARK: Seed delivery

    /// Give each session's agent the contract of its merge mode, the mode's
    /// seed, when the mode first applies or no longer matches the one its
    /// agent last heard (``Session/autonomySeeded``). Runs on every poll, so
    /// the seed reaches the agent however the mode came about: a ticketless
    /// session's full-stop default, `set-autonomy`, the web menu. A session
    /// whose agent can't take it yet (no terminal, still launching) is asked
    /// again on the next poll.
    public func deliverAutonomySeeds() {
        guard onAutonomySeed != nil else { return }
        for session in appState.sessions where session.status != .completed && session.status != .archived {
            deliverAutonomySeed(sessionID: session.id)
        }
    }

    /// The seed for one session, when its agent hasn't had its mode's
    /// contract: what became of it, or nil when none was due (no mode, the
    /// flag off, a Manager or review session, the contract already given).
    /// `set-autonomy` calls it at once, so a mode changed from the menu
    /// reaches the agent without waiting for a poll.
    @discardableResult
    public func deliverAutonomySeed(sessionID: UUID) -> QuickActionDispatchResult? {
        guard let onAutonomySeed,
              let session = appState.sessions.first(where: { $0.id == sessionID }),
              let mode = autonomy(for: session)?.mode, session.autonomySeeded != mode else { return nil }
        let result = onAutonomySeed(sessionID, mode)
        if result.isSent { markAutonomySeeded(sessionID: sessionID, mode: mode) }
        return result
    }

    /// Record that the session's agent has `mode`'s contract: once its seed
    /// was sent, or, for a held seed, once it reached the agent.
    public func markAutonomySeeded(sessionID: UUID, mode: SessionAutonomy) {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }),
              appState.sessions[idx].autonomySeeded != mode else { return }
        appState.sessions[idx].autonomySeeded = mode
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[i].autonomySeeded = mode
            }
        }
        CrowLog.automation("autonomy: session \(sessionID.uuidString)'s agent has the full-\(mode.rawValue) contract")
    }

    // MARK: crow merge-gate

    /// `crow merge-gate --pr <url>`: whether Crow's automation may merge the
    /// PR now, and why not. Reads the PR fresh and writes nothing.
    ///
    /// The review rule always reads the repo's merge-without-review and
    /// self-review lists, whatever `session.autonomy` and GitHub's auto-merge
    /// setting say: the CI queue reads them on every repo (crow#1909), and
    /// `queue.sh` asks this verb, so both queues give one answer. The
    /// `crow:merge` label is required, and a full-stop session's PR never passes. A
    /// full-send session's PR counts an approving latest review as the
    /// watcher's hold does (``MergeGateApproval/forMode(_:otherwise:)``).
    public func mergeGate(prURL: String) async throws -> MergeGateReport {
        let url = prURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let repo = SessionAutonomy.prRepoSlug(fromURL: url) else {
            throw SessionActionError.unparseableRepo(url)
        }
        let session = workSession(linkingPR: url)
        let backend = session.flatMap { codeBackend(for: $0) }
            ?? providerManager.codeBackend(for: .github)
        guard let backend, backend.capabilities.contains(.directMerge) else {
            throw SessionActionError.unsupportedByProvider("the merge gate reads GitHub PRs only")
        }
        let snapshot: PRMergeSnapshot
        do {
            snapshot = try await backend.fetchMergeSnapshot(prURL: url)
        } catch {
            throw SessionActionError.providerFailed(String(error.localizedDescription.prefix(200)))
        }
        let config = mergeWithoutReviewConfigProvider()
        let flagOn = config.map { ExperimentFlags.isOn(.sessionAutonomy, session: session, in: $0) } ?? false
        // Named apart from `autonomy(for:)`: a local `autonomy` would shadow
        // the method inside its own initializer, which some compilers reject.
        let resolution: SessionAutonomy.Resolution? = session.flatMap { self.autonomy(for: $0) }
        let slug = snapshot.repoNameWithOwner.isEmpty ? repo : snapshot.repoNameWithOwner
        // A full-send session's merge is held on the unattended approval
        // rule, so the verb that session is told to read uses it too.
        let approval = MergeGateApproval.forMode(resolution?.mode, otherwise: .decision)
        let rules = MergeGateRules.forRepo(slug, config: config, approval: approval)
        let facts = MergeGateFacts(snapshot)
        let verdict = MergeGate.evaluate(
            facts, rules: rules, requireMergeLabel: true, fullStop: resolution?.mode == .stop)
        return MergeGateReport(
            prURL: snapshot.url.isEmpty ? url : snapshot.url, number: snapshot.number, repo: slug,
            facts: facts, rules: rules, verdict: verdict, sessionID: session?.id, sessionName: session?.name,
            autonomy: resolution, flagOn: flagOn, watcherEnabled: autoMergeWatcherEnabledProvider(),
            repoAutoMergeAllowed: snapshot.repoAutoMergeAllowed)
    }

    // MARK: crow mark-wip

    /// `crow mark-wip --session <uuid>`: full-stop's pushback mechanics. The
    /// session's PR becomes a draft, and its title gets `WIP: ` in front,
    /// once. A PR already a draft, or already titled `WIP:`, is left as it is,
    /// so a second run changes nothing. Needs `session.autonomy` on for the
    /// session.
    public func markWIP(sessionID: UUID) async throws -> MarkWIPResult {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw SessionActionError.sessionNotFound
        }
        guard !session.isManager else { throw SessionActionError.managerSession("mark-wip") }
        guard session.kind != .review else { throw SessionActionError.reviewSession("mark-wip") }
        guard autonomyFlagOn(for: session) else { throw SessionActionError.autonomyOff("mark-wip") }
        guard let prLink = appState.links(for: sessionID).first(where: { $0.linkType == .pr }) else {
            throw SessionActionError.noPRLink("mark-wip")
        }
        guard let backend = codeBackend(for: session) else { throw SessionActionError.noProvider("mark-wip") }
        guard backend.capabilities.contains(.prModeMechanics) else {
            throw SessionActionError.unsupportedByProvider("turning a PR back into a draft")
        }
        let snapshot: PRMergeSnapshot
        do {
            snapshot = try await backend.fetchMergeSnapshot(prURL: prLink.url)
        } catch {
            throw SessionActionError.providerFailed(String(error.localizedDescription.prefix(200)))
        }
        guard snapshot.state == "OPEN" else {
            throw SessionActionError.providerFailed(
                "PR #\(snapshot.number) is \(snapshot.state.lowercased()), so there is nothing to mark WIP")
        }
        var result = MarkWIPResult(prURL: prLink.url, number: snapshot.number, title: snapshot.title)
        do {
            if !snapshot.isDraft {
                try await backend.convertToDraft(prURL: prLink.url)
                result.madeDraft = true
            }
            if !Self.isWIPTitle(snapshot.title) {
                let title = Self.wipTitle(snapshot.title)
                try await backend.setPRTitle(prURL: prLink.url, title: title)
                result.title = title
                result.retitled = true
            }
        } catch {
            throw SessionActionError.providerFailed(String(error.localizedDescription.prefix(200)))
        }
        CrowLog.automation(
            "mark-wip: #\(snapshot.number) \(prLink.url) draft=\(result.madeDraft ? "made" : "already") "
            + "title=\(result.retitled ? "prefixed" : "already WIP") (session \(sessionID.uuidString))")
        return result
    }

    /// A title that already says WIP: `WIP:` in front, case ignored.
    public nonisolated static func isWIPTitle(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("wip:")
    }

    /// `WIP: ` plus the title.
    public nonisolated static func wipTitle(_ title: String) -> String {
        "WIP: " + title.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Turning full-stop

    /// Take a session's PR off every path to an automated merge, once it
    /// turns full-stop: remove `crow:merge`, and turn off the GitHub
    /// auto-merge Crow armed (else GitHub would still merge it). Returns a
    /// warning for each step that failed, and one when the session's provider
    /// can't do either; the mode is set either way.
    ///
    /// Two callers: `set-autonomy` when it sets full-stop, and the watcher
    /// (`applyFullStopDisarms`) for a session that reached full-stop any other
    /// way, or whose earlier disarm failed partway. `trigger` names the caller
    /// in the log.
    public func disarmForFullStop(sessionID: UUID, trigger: String = "set-autonomy") async -> [String] {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let prLink = appState.links(for: sessionID).first(where: { $0.linkType == .pr }) else { return [] }
        // Nothing to do is not the same as nothing done: say so.
        guard let backend = codeBackend(for: session), backend.capabilities.contains(.prModeMechanics) else {
            let warning = "couldn't take crow:merge off \(prLink.url) or turn off its auto-merge: this session's "
                + "provider doesn't let Crow change either, so check the PR by hand"
            CrowLog.automation("\(trigger): session \(sessionID.uuidString) is full-stop — \(warning)")
            return [warning]
        }
        // The label comes off, so a later switch back to full-send labels the
        // PR again instead of remembering this ready phase as done.
        autoMerge.fullSendLabeled.remove(prLink.url)
        autoMerge.fullSendLabelFailures[prLink.url] = nil
        var warnings: [String] = []
        do {
            try await backend.removeLabel(prURL: prLink.url, name: AutoMergeController.autoMergeLabel)
            pendingMergeLabelSessions.remove(sessionID)
            appState.prStatus[sessionID]?.hasMergeLabel = false
        } catch {
            warnings.append("couldn't remove crow:merge from \(prLink.url): "
                + String(error.localizedDescription.prefix(200)))
        }
        if session.autoMergeEnabledAt != nil {
            do {
                try await backend.disableAutoMerge(prURL: prLink.url)
                let now = mergeIO.now()
                if let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) {
                    appState.sessions[idx].autoMergeEnabledAt = nil
                    appState.sessions[idx].updatedAt = now
                }
                store.mutate { data in
                    if let idx = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                        data.sessions[idx].autoMergeEnabledAt = nil
                        data.sessions[idx].updatedAt = now
                    }
                }
            } catch {
                warnings.append("couldn't turn off GitHub auto-merge on \(prLink.url), so GitHub may still "
                    + "merge it: " + String(error.localizedDescription.prefix(200)))
            }
        }
        CrowLog.automation(
            "\(trigger): session \(sessionID.uuidString) is full-stop — disarmed \(prLink.url)"
            + (warnings.isEmpty ? "" : " with warnings: \(warnings.joined(separator: "; "))"))
        return warnings
    }
}

extension MergeGateRules {
    /// The review rules for a PR of `sessionID` in `repoSlug` (crow#1817).
    /// Merge PR passes `.board`, the CI queue `.decision`.
    ///
    /// The CI queue always follows the repo's merge-without-review and
    /// self-review lists (crow#1909): GitHub leaves the review decision empty
    /// on a self-reviewed PR, so without them the queue could never run one.
    /// Merge PR follows them only with `session.autonomy` on for the session
    /// (globally, when there is none); with it off it keeps `.board` alone.
    ///
    /// A full-send session's PR gets `.unattended`
    /// instead of `.decision`, the rule its merge is held on, while Merge PR
    /// keeps `.board`, since a person presses it
    /// (``MergeGateApproval/forMode(_:otherwise:)``).
    @MainActor
    public static func forSession(
        _ sessionID: UUID?, repoSlug: String, approval: MergeGateApproval, appState: AppState, config: AppConfig?
    ) -> MergeGateRules {
        let session = sessionID.flatMap { id in appState.sessions.first { $0.id == id } }
        guard let config,
              approval != .board || ExperimentFlags.isOn(.sessionAutonomy, session: session, in: config) else {
            return MergeGateRules(approval: approval)
        }
        // Nil with the flag off, so no merge mode applies then.
        let mode: SessionAutonomy? = session.flatMap { found in
            SessionAutonomy.resolve(
                session: found, links: appState.links(for: found.id),
                worktrees: appState.worktrees(for: found.id), config: config)?.mode
        }
        return .forRepo(repoSlug, config: config, approval: .forMode(mode, otherwise: approval))
    }
}

/// What `crow merge-gate` reports (crow#1817).
public struct MergeGateReport: Sendable {
    public var prURL: String
    public var number: Int
    public var repo: String
    public var facts: MergeGateFacts
    public var rules: MergeGateRules
    public var verdict: MergeGateVerdict
    public var sessionID: UUID?
    public var sessionName: String?
    public var autonomy: SessionAutonomy.Resolution?
    public var flagOn: Bool
    public var watcherEnabled: Bool
    public var repoAutoMergeAllowed: Bool?

    /// The review rule's name: `approved`, `merge-without-review`, or
    /// `merge-without-review+self-review`.
    public var reviewRule: String {
        guard rules.mergeWithoutReview else { return "approved" }
        return rules.selfReview ? "merge-without-review+self-review" : "merge-without-review"
    }

    public var json: [String: JSONValue] {
        // The review half on its own, unfiltered: exactly what crowd's CI
        // queue asks (`CIQueuePolicy` calls `MergeGate.reviewReasons`), so
        // `queue.sh` reading `review.pass` gives the same answer. The whole
        // verdict drops `no-checks-ran` beside `checks-not-passing` only to
        // say it once; here it must stay, or an unreviewed merge-without-review
        // PR no check reported on would read as review-ready.
        let review = MergeGate.reviewReasons(facts, rules: rules)
        return [
            "pr": .string(prURL),
            "number": .int(number),
            "repo": .string(repo),
            "pass": .bool(verdict.pass),
            "reasons": .array(verdict.reasons.map { .string($0.sentence(facts)) }),
            "codes": .array(verdict.reasons.map { .string($0.rawValue) }),
            "review": .object([
                "pass": .bool(review.isEmpty),
                "rule": .string(reviewRule),
                "approval": .string(rules.approval.rawValue),
                "reasons": .array(review.map { .string($0.sentence(facts)) }),
            ]),
            "session_id": sessionID.map { .string($0.uuidString) } ?? .null,
            "session_name": sessionName.map { .string($0) } ?? .null,
            "autonomy": autonomy.map { .string($0.mode.rawValue) } ?? .null,
            "autonomy_source": autonomy.map { .string($0.source.rawValue) } ?? .null,
            "autonomy_enabled": .bool(flagOn),
            "auto_merge_watcher": .bool(watcherEnabled),
            "repo_auto_merge_allowed": repoAutoMergeAllowed.map { .bool($0) } ?? .null,
        ]
    }
}

/// What `crow mark-wip` did (crow#1817).
public struct MarkWIPResult: Sendable, Equatable {
    public var prURL: String
    public var number: Int
    /// The PR's title after the run.
    public var title: String
    /// It was ready for review and is now a draft.
    public var madeDraft: Bool = false
    /// `WIP: ` was added to the title.
    public var retitled: Bool = false

    public init(prURL: String, number: Int, title: String, madeDraft: Bool = false, retitled: Bool = false) {
        self.prURL = prURL
        self.number = number
        self.title = title
        self.madeDraft = madeDraft
        self.retitled = retitled
    }

    public var json: [String: JSONValue] {
        [
            "pr": .string(prURL),
            "number": .int(number),
            "title": .string(title),
            "made_draft": .bool(madeDraft),
            "retitled": .bool(retitled),
            "changed": .bool(madeDraft || retitled),
        ]
    }
}
