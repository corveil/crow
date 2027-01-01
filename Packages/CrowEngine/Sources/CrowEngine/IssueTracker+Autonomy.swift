import Foundation
import CrowCore
import CrowIPC
import CrowProvider

// MARK: - The merge setting: Ship, Ask me or Hold (crow#1817, crow#1977)
//
// crowd does the mechanics and the enforcement: it stores the setting, mirrors
// it in `crow:merge` (`AutoMergeController+MergeSetting`), merges only a Ship
// PR (`AutoMergeController`), and the verbs below report the gate and turn a
// PR into a draft on pushback. The agent only judges what counts as pushback.

extension AppState {
    /// Every session, Managers after the others, each group in its own order.
    /// For a loop where the first session that links a PR acts for it.
    var sessionsManagersLast: [Session] {
        sessions.filter { !$0.isManager } + sessions.filter(\.isManager)
    }
}

/// The sessions that count for each PR's merge setting, by the PR they link.
struct PRSharingIndex {
    private var byURL: [String: [UUID]] = [:]

    @MainActor
    init(appState: AppState) {
        for session in appState.sessions where AutoMergeController.sessionEligibleForAutoMerge(session) {
            guard let url = appState.links(for: session.id).first(where: { $0.linkType == .pr })?.url else { continue }
            byURL[url.lowercased(), default: []].append(session.id)
        }
    }

    /// In `AppState.sessions`' order. PR URLs match whatever their case.
    func sessions(on prURL: String) -> [UUID] { byURL[prURL.lowercased()] ?? [] }
}

extension IssueTracker {
    /// The merge setting in force for `session`, or nil for a review session and
    /// for a Manager with no PR linked. See ``SessionAutonomy/resolve(session:links:worktrees:config:)``.
    /// Sessions that link one PR share its setting.
    public func autonomy(for session: Session) -> SessionAutonomy.Resolution? {
        if let shared = knownMergeSetting(for: session) {
            return .init(mode: shared.mode, source: shared.source)
        }
        return SessionAutonomy.resolve(
            session: session,
            links: appState.links(for: session.id),
            worktrees: appState.worktrees(for: session.id),
            config: mergeWithoutReviewConfigProvider())
    }

    /// The setting `session` starts with, before anyone chose one.
    func startingMergeSetting(for session: Session) -> SessionAutonomy.Resolution {
        SessionAutonomy.startingSetting(
            session: session,
            links: appState.links(for: session.id),
            worktrees: appState.worktrees(for: session.id),
            config: mergeWithoutReviewConfigProvider())
    }

    /// Every session whose merge setting is that of `session`'s PR: itself, and
    /// any other work or job session or Manager linking the same PR (two
    /// sessions on one branch, say). The setting is the PR's, so they keep one
    /// between them.
    func sessionsSharingPR(of session: Session) -> [UUID] {
        guard let url = appState.links(for: session.id).first(where: { $0.linkType == .pr })?.url else {
            return [session.id]
        }
        if let prSharingIndex { return [session.id] + prSharingIndex.sessions(on: url).filter { $0 != session.id } }
        let others = appState.sessions.filter { other in
            other.id != session.id && AutoMergeController.sessionEligibleForAutoMerge(other)
                && appState.links(for: other.id).first { $0.linkType == .pr }?.url
                    .caseInsensitiveCompare(url) == .orderedSame
        }
        return [session.id] + others.map(\.id)
    }

    /// Run `pass`, which asks about many sessions, with ``sessionsSharingPR(of:)``
    /// reading one index instead of walking every session for each. It can't go
    /// stale: it lives for one main-actor turn, and `pass` must not add, remove
    /// or relink a session.
    func withPRSharingIndex(_ pass: () -> Void) {
        guard prSharingIndex == nil else { return pass() }
        prSharingIndex = PRSharingIndex(appState: appState)
        defer { prSharingIndex = nil }
        pass()
    }

    /// The setting `session`'s PR is known to have, or nil when none of the
    /// sessions linking it has one stored. One that joined since the last poll
    /// counts with the setting it would start with.
    func knownMergeSetting(for session: Session) -> StoredMergeSetting? {
        guard SessionAutonomy.applies(to: session, links: appState.links(for: session.id)) else { return nil }
        let sharing = sessionsSharingPR(of: session)
        guard sharing.count > 1 else { return storedMergeSetting(for: session) }
        let sessions = appState.sessions.filter { sharing.contains($0.id) }
        guard sessions.contains(where: { storedMergeSetting(for: $0) != nil }) else { return nil }
        return .shared(sessions.map { other in
            storedMergeSetting(for: other) ?? {
                let start = startingMergeSetting(for: other)
                return StoredMergeSetting(mode: start.mode, source: start.source)
            }()
        })
    }

    /// What is stored for `session`, when it counts for the PR it links now
    /// (``SessionAutonomy/stored(for:links:)``).
    func storedMergeSetting(for session: Session) -> StoredMergeSetting? {
        SessionAutonomy.stored(for: session, links: appState.links(for: session.id))
    }

    /// A Manager answers for a PR only while one is linked to it (crow#2089).
    func requirePRIfManager(_ session: Session, verb: String) throws {
        guard session.isManager, !appState.links(for: session.id).contains(where: { $0.linkType == .pr })
        else { return }
        throw SessionActionError.managerHasNoPR(verb)
    }

    /// Who a change to `target`'s setting comes from, for
    /// ``SessionAutonomy/refusesSelfChange(caller:target:from:to:)``: a session
    /// that shares the PR changes its own setting too.
    static func selfChangeCaller(_ caller: UUID?, target: UUID, sharing: [UUID]) -> UUID? {
        caller.map { sharing.contains($0) ? target : $0 }
    }

    /// Store a session's setting, if it changed. Doesn't touch `updatedAt`:
    /// recording what a PR's label says isn't activity.
    func storeMergeSetting(sessionID: UUID, _ setting: StoredMergeSetting?) {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }),
              appState.sessions[idx].mergeSetting != setting else { return }
        appState.sessions[idx].mergeSetting = setting
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[i].mergeSetting = setting
            }
        }
    }

    /// Set the merge setting of a work or job session, or of a Manager with a PR
    /// linked, or nil for the one it would start with, and bring its PR into
    /// line at once: `crow:merge` goes on for Ship and off otherwise, GitHub
    /// auto-merge an earlier Crow armed is turned off, and a PR put on Hold loses `ci:full`, so its next push starts no
    /// suite. Returns a warning for each part that failed; the setting holds
    /// either way, and the watcher tries the label again.
    ///
    /// `caller` is the session the request came from. A session may only
    /// tighten its own setting (``SessionAutonomy/refusesSelfChange(caller:target:from:to:)``).
    public func setMergeSetting(
        sessionID: UUID, to mode: SessionAutonomy?, caller: UUID? = nil, verb: String = "set-autonomy"
    ) async throws -> [String] {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw SessionActionError.sessionNotFound
        }
        try requirePRIfManager(session, verb: verb)
        guard session.kind != .review else { throw SessionActionError.reviewSession(verb) }
        let before = autonomy(for: session)?.mode
        let sharing = sessionsSharingPR(of: session)
        if SessionAutonomy.refusesSelfChange(
            caller: Self.selfChangeCaller(caller, target: sessionID, sharing: sharing),
            target: sessionID, from: before, to: mode) {
            throw SessionActionError.loosensOwnSetting(verb: verb, current: before ?? .ask)
        }
        let sessions = [session] + appState.sessions.filter { $0.id != sessionID && sharing.contains($0.id) }
        let prURL = appState.links(for: sessionID).first { $0.linkType == .pr }?.url
        var setting: StoredMergeSetting?
        if let mode {
            setting = .init(mode: mode, source: .set)
        } else if prURL != nil {
            // Store the default: left unset, the next poll would read the
            // `crow:merge` this setting put there as a person's.
            setting = .shared(sessions.map {
                let start = startingMergeSetting(for: $0)
                return StoredMergeSetting(mode: start.mode, source: start.source)
            })
        }
        // This choice is newer than any label on the PR, and crowd may not have
        // seen the last change to it. Until the write below lands, take the
        // label to say the opposite: a poll that finds it so has it to correct,
        // and one that doesn't has nothing to read as a person's change.
        if let prURL, let mode = setting?.mode { setting?.label = .init(prURL: prURL, present: mode != .ship) }
        for id in sharing { storeMergeSetting(sessionID: id, setting) }
        onMergeSettingChosen?()
        touch(sessionID: sessionID)
        let after = appState.sessions.first(where: { $0.id == sessionID }).flatMap { autonomy(for: $0) }?.mode ?? .ask
        CrowLog.automation(
            "merge-setting: \(verb) set session \(sessionID.uuidString) to \(after.displayName)"
            + (before.map { " (was \($0.displayName))" } ?? ""))
        if after != .ask { for id in sharing { appState.mergeAsks[id] = nil } }
        return await applyMergeSettingToPR(sessionID: sessionID, mode: after, changed: before != after)
    }

    /// The operator touched the session: its retention clock starts again.
    private func touch(sessionID: UUID) {
        let now = mergeIO.now()
        if let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) {
            appState.sessions[idx].updatedAt = now
        }
        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[idx].updatedAt = now
            }
        }
    }

    /// The PR half of ``setMergeSetting(sessionID:to:caller:verb:)``.
    private func applyMergeSettingToPR(sessionID: UUID, mode: SessionAutonomy, changed: Bool) async -> [String] {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let prLink = appState.links(for: sessionID).first(where: { $0.linkType == .pr }) else { return [] }
        autoMerge.labelWriteFailures[prLink.url] = nil
        // A merged or closed PR has nothing left to bring into line.
        if let status = appState.prStatus[sessionID], !status.isOpen { return [] }
        guard let backend = codeBackend(for: session), AutoMergeController.canMirrorLabel(backend) else {
            return mode == .ship
                ? ["Crow can't merge \(prLink.url): this session's provider has no crow:merge label for it to set."]
                : []
        }
        var warnings: [String] = []
        let ship = mode == .ship
        // Before `crow:merge`, or taking that off starts a suite first.
        if mode == .hold, changed {
            do {
                try await takeFullSuiteLabelOff(prURL: prLink.url, backend: backend)
            } catch {
                warnings.append("Couldn't take ci:full off \(prLink.url), so a push may still start its full suite: "
                    + String(error.localizedDescription.prefix(200)))
            }
        }
        // Unlabeled while it has `ci:full`: the setting alone ships it.
        let unlabeled = ship ? await autoMerge.readIfLabelWaits(session: session, prURL: prLink.url) : nil
        // Written even when the last poll saw it as it should be: it may have
        // changed on GitHub since. gh takes a label that is already so.
        if unlabeled == nil {
            appState.isAddingMergeLabel[sessionID] = true
            do {
                try await autoMerge.writeMergeLabel(
                    sessionID: sessionID, prURL: prLink.url, present: ship, backend: backend, ifStillWanted: true)
            } catch {
                warnings.append("Couldn't \(ship ? "add crow:merge to" : "take crow:merge off") \(prLink.url): "
                    + String(error.localizedDescription.prefix(200)))
            }
            appState.isAddingMergeLabel[sessionID] = false
        }
        if !ship, let failure = await autoMerge.turnOffGitHubAutoMerge(sessionID: sessionID, prURL: prLink.url) {
            warnings.append(failure.prefix(1).uppercased() + failure.dropFirst())
        }
        if ship, !autoMerge.autoMergeInFlight.contains(prLink.url) {
            await autoMerge.noticeGitHubAutoMergeOff(sessionID: sessionID, prURL: prLink.url)
        }
        if ship, warnings.isEmpty {
            // Judge the PR now, on a fresh read, not on the next poll. For the
            // session the PR belongs to, which its merge is credited to.
            let owning = owningSession(linkingPR: prLink.url) ?? session
            if let unlabeled {
                autoMerge.evaluateTargeted(session: owning, prURL: prLink.url, fetched: unlabeled, trigger: "Ship")
            } else {
                await autoMerge.reevaluateAutoMergeAfterLabel(session: owning, prURL: prLink.url)
            }
            if let warning = autoMergeWarning(sessionID: owning.id) { warnings.append(warning) }
        }
        return warnings
    }

    /// Move crow#1817's modes to the merge setting, once per store
    /// (``MergeSettingMigration``). crowd calls it at start, before the first
    /// poll looks at a PR's label.
    public func migrateMergeSettings(config: AppConfig?) {
        guard store.data.mergeSettingsMigratedAt == nil else { return }
        // The config says which sessions had a default mode. Without it, leave
        // the move for the next start.
        guard let config else {
            CrowLog.automation("merge-setting: not migrated yet, since config.json couldn't be read")
            return
        }
        var migrated: [UUID: Session] = [:]
        // Not a `where` clause: Swift 6.1 crashes on one that takes `&session`.
        for original in appState.sessions {
            var session = original
            let changed = MergeSettingMigration.migrate(
                &session, links: appState.links(for: session.id), worktrees: appState.worktrees(for: session.id),
                config: config)
            if changed { migrated[session.id] = session }
        }
        for idx in appState.sessions.indices {
            guard let session = migrated[appState.sessions[idx].id] else { continue }
            appState.sessions[idx].mergeSetting = session.mergeSetting
            appState.sessions[idx].mergeSettingSeeded = session.mergeSettingSeeded
        }
        let now = mergeIO.now()
        store.mutate { data in
            for idx in data.sessions.indices {
                guard let session = migrated[data.sessions[idx].id] else { continue }
                data.sessions[idx].mergeSetting = session.mergeSetting
                data.sessions[idx].mergeSettingSeeded = session.mergeSettingSeeded
            }
            data.mergeSettingsMigratedAt = now
        }
        CrowLog.automation("merge-setting: migrated \(migrated.count) session(s) with a default merge mode")
    }

    /// The merge gate's review rules for a PR of `sessionID` in `repoSlug`:
    /// see ``MergeGateRules/forSession(_:repoSlug:approval:appState:config:)``.
    /// Merge PR passes `.board`, the CI queue `.decision`.
    public func mergeGateRules(sessionID: UUID?, repoSlug: String, approval: MergeGateApproval) -> MergeGateRules {
        .forSession(
            sessionID, repoSlug: repoSlug, approval: approval, appState: appState,
            config: mergeWithoutReviewConfigProvider())
    }

    /// The session `prURL` belongs to: one that links it and isn't a review. A
    /// work or job session goes before a Manager that links the same PR.
    func owningSession(linkingPR prURL: String) -> Session? {
        let wanted = prURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let owners = appState.sessions.filter { session in
            session.kind != .review
                && appState.links(for: session.id).contains {
                    $0.linkType == .pr && $0.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted
                }
        }
        return owners.first { !$0.isManager } ?? owners.first
    }

    // MARK: Seed delivery

    /// Give each session's agent the contract of its merge setting, its seed,
    /// when the setting first applies or no longer matches the one its agent
    /// last heard (``Session/mergeSettingSeeded``). Runs on every poll, so the
    /// seed reaches the agent however the setting came about. A session whose
    /// agent can't take it yet (no terminal, still launching) is asked again
    /// on the next poll.
    public func deliverAutonomySeeds() {
        guard onAutonomySeed != nil else { return }
        withPRSharingIndex {
            for session in appState.sessions where session.status != .completed && session.status != .archived {
                deliverAutonomySeed(sessionID: session.id)
            }
        }
    }

    /// The seed for one session, when its agent hasn't had its setting's
    /// contract: what became of it, or nil when none was due. `set-autonomy`
    /// calls it at once, so a setting changed in the UI reaches the agent
    /// without waiting for a poll.
    ///
    /// A ticketed session nobody chose a setting for gets none: its own prompt
    /// covers its PR, and a turn in every session to say "Ask me" isn't worth
    /// what it costs. A Manager never gets one: Crow sends it no prompts about
    /// its PR (crow#2089).
    @discardableResult
    public func deliverAutonomySeed(sessionID: UUID) -> QuickActionDispatchResult? {
        guard let onAutonomySeed,
              let session = appState.sessions.first(where: { $0.id == sessionID }), !session.isManager,
              let resolution = autonomy(for: session), session.mergeSettingSeeded != resolution.mode,
              session.mergeSettingSeeded != nil || resolution.source == .set
                || session.effectiveTicketURL(from: appState.links(for: sessionID)) == nil else { return nil }
        let result = onAutonomySeed(sessionID, resolution.mode)
        if result.isSent { markAutonomySeeded(sessionID: sessionID, mode: resolution.mode) }
        return result
    }

    /// Record that the session's agent has `mode`'s contract: once its seed
    /// was sent, or, for a held seed, once it reached the agent.
    public func markAutonomySeeded(sessionID: UUID, mode: SessionAutonomy) {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }),
              appState.sessions[idx].mergeSettingSeeded != mode else { return }
        appState.sessions[idx].mergeSettingSeeded = mode
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[i].mergeSettingSeeded = mode
            }
        }
        CrowLog.automation(
            "merge-setting: session \(sessionID.uuidString)'s agent has the \(mode.displayName) contract")
    }

    // MARK: Asking the operator

    /// Pure: whether an Ask me PR waits on the operator, and what it says. It
    /// does once it is approved, whatever its checks say: they are what Ship
    /// waits for. In a repo that merges without review nobody approves it, so
    /// there it waits once its checks pass and nothing in the review holds it.
    nonisolated static func mergeAsk(for facts: MergeGateFacts, rules: MergeGateRules) -> String? {
        guard facts.state == "OPEN", !facts.isDraft else { return nil }
        let approved = PRStatus.ReviewStatus.from(
            reviewDecision: facts.reviewDecision, latestReviewStates: facts.latestReviewStates) == .approved
        guard approved || (facts.checksState == "SUCCESS" && MergeGate.reviewPasses(facts, rules: rules)) else {
            return nil
        }
        let why = approved ? "is approved" : "is green, and its repo merges without a review"
        return "PR #\(facts.number) \(why). Ship lets Crow merge it once its checks pass. Hold leaves it alone."
    }

    /// Show each Ask me session whose PR is approved as waiting on the
    /// operator, or take that back. Runs after a poll has settled the setting.
    func applyMergeAsks(byURL: [String: PRRecord]) {
        for session in appState.sessions { applyMergeAsk(for: session, byURL: byURL) }
    }

    func applyMergeAsk(sessionID: UUID, byURL: [String: PRRecord]) {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else { return }
        applyMergeAsk(for: session, byURL: byURL)
    }

    private func applyMergeAsk(for session: Session, byURL: [String: PRRecord]) {
        let sessionID = session.id
        let link = appState.links(for: sessionID).first { $0.linkType == .pr }
        guard autonomy(for: session)?.mode == .ask, let link else {
            if appState.mergeAsks[sessionID] != nil { appState.mergeAsks[sessionID] = nil }
            return
        }
        guard let pr = byURL[link.url] else { return }
        // Approved or not isn't known yet: keep what the row says meanwhile.
        if AutoMergeController.needsReviewRead(pr), pr.reviewDecision.isEmpty {
            autoMerge.readReviewsForAsk(session: session, pr: pr, prURL: link.url)
            return
        }
        mergeAsksDecided.insert(link.url)
        let message = Self.mergeAsk(
            for: MergeGateFacts(pr),
            rules: mergeGateRules(sessionID: sessionID, repoSlug: pr.repoNameWithOwner, approval: .board))
        guard let message else {
            if appState.mergeAsks[sessionID] != nil { appState.mergeAsks[sessionID] = nil }
            return
        }
        let since = appState.mergeAsks[sessionID].flatMap { $0.prURL == link.url ? $0.since : nil }
        let ask = MergeAsk(message: message, prURL: link.url, prNumber: pr.number, since: since ?? mergeIO.now())
        if appState.mergeAsks[sessionID] != ask { appState.mergeAsks[sessionID] = ask }
    }

    // MARK: crow merge-gate

    /// `crow merge-gate --pr <url>`: whether Crow's automation may merge the
    /// PR now, and why not. Reads the PR fresh and writes nothing.
    ///
    /// The review rule reads the repo's merge-without-review and self-review
    /// lists, as the CI queue and the merge train do (crow#1909). The `crow:merge` label is required. A
    /// session's Ask me or Hold PR never passes, and its Ship PR counts an
    /// approving latest review as the watcher does
    /// (``MergeGateApproval/forMode(_:otherwise:)``).
    public func mergeGate(prURL: String) async throws -> MergeGateReport {
        let url = prURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let repo = SessionAutonomy.prRepoSlug(fromURL: url) else {
            throw SessionActionError.unparseableRepo(url)
        }
        let session = owningSession(linkingPR: url)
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
        // Named apart from `autonomy(for:)`: a local `autonomy` would shadow
        // the method inside its own initializer, which some compilers reject.
        let resolution: SessionAutonomy.Resolution? = session.flatMap { self.autonomy(for: $0) }
        let slug = snapshot.repoNameWithOwner.isEmpty ? repo : snapshot.repoNameWithOwner
        // A Ship PR is held on the unattended approval rule, so the verb its
        // agent is told to read uses it too.
        let approval = MergeGateApproval.forMode(resolution?.mode, otherwise: .decision)
        var rules = MergeGateRules.forRepo(slug, config: config, approval: approval)
        rules.shipsUnlabeled = session.map { MergeGateRules.shipsUnlabeled($0, appState: appState) } ?? false
        let facts = MergeGateFacts(snapshot)
        let verdict = MergeGate.evaluate(
            facts, rules: rules, requireMergeLabel: true, setting: resolution?.mode)
        return MergeGateReport(
            prURL: snapshot.url.isEmpty ? url : snapshot.url, number: snapshot.number, repo: slug,
            facts: facts, rules: rules, verdict: verdict, sessionID: session?.id, sessionName: session?.name,
            autonomy: resolution, watcherEnabled: autoMergeWatcherEnabledProvider(),
            repoAutoMergeAllowed: snapshot.repoAutoMergeAllowed)
    }

    // MARK: crow mark-wip

    /// `crow mark-wip --session <uuid>`: what an agent does on pushback. The
    /// session's PR becomes a draft, and its title gets `WIP: ` in front,
    /// once. A PR already a draft, or already titled `WIP:`, is left as it is,
    /// so a second run changes nothing.
    public func markWIP(sessionID: UUID) async throws -> MarkWIPResult {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw SessionActionError.sessionNotFound
        }
        try requirePRIfManager(session, verb: "mark-wip")
        guard session.kind != .review else { throw SessionActionError.reviewSession("mark-wip") }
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

}

extension MergeGateRules {
    /// The review rules for a PR of `sessionID` in `repoSlug` (crow#1817): the
    /// repo's merge-without-review and self-review lists, and what counts as
    /// an approval. Merge PR passes `.board`, the CI queue `.decision`.
    ///
    /// A Ship PR gets `.unattended` instead of `.decision`, the rule its merge
    /// is held on, while Merge PR keeps `.board`, since a person presses it
    /// (``MergeGateApproval/forMode(_:otherwise:)``).
    @MainActor
    public static func forSession(
        _ sessionID: UUID?, repoSlug: String, approval: MergeGateApproval, appState: AppState, config: AppConfig?
    ) -> MergeGateRules {
        let session = sessionID.flatMap { id in appState.sessions.first { $0.id == id } }
        let mode = session.flatMap { found in
            SessionAutonomy.resolve(
                session: found, links: appState.links(for: found.id),
                worktrees: appState.worktrees(for: found.id), config: config)?.mode
        }
        var rules = MergeGateRules.forRepo(repoSlug, config: config, approval: .forMode(mode, otherwise: approval))
        rules.shipsUnlabeled = session.map { shipsUnlabeled($0, appState: appState) } ?? false
        return rules
    }

    /// ``shipsUnlabeled`` for a session's own PR.
    @MainActor
    static func shipsUnlabeled(_ session: Session, appState: AppState) -> Bool {
        appState.links(for: session.id).first { $0.linkType == .pr }
            .map { session.mergeSetting?.shipsUnlabeled(onPR: $0.url) == true } ?? false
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
        // queue asks (`CIQueuePolicy` calls `MergeGate.reviewReasons`). The whole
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
