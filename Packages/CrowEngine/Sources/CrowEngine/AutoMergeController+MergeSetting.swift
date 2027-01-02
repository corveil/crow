import Foundation
import CrowCore
import CrowProvider

// MARK: - The merge setting and its label (crow#1977)
//
// Each session's PR has one stored merge setting: Ship, Ask me or Hold. It is
// stored on the session, and sessions linking one PR hold the same one. The
// `crow:merge` label mirrors it, both ways. crowd puts the label on a Ship PR
// and takes it off any other, and a person who adds or removes the label on
// GitHub changes the setting: adding it is Ship, removing it is Ask me.
//
// The stored setting remembers whether the label was on the PR when crowd last
// looked. A poll that sees something else saw a person change it; a poll that
// sees the same, while the setting says otherwise, has a label to write.
//
// Except that crowd never adds `crow:merge` while the PR has `ci:full`. GitHub
// starts the label-gated suite for every label event, so the label would throw
// away a suite that passed or is running. The PR ships on its stored setting
// alone, and gets the label if `ci:full` comes off. Taking the label off isn't
// put off, though that starts a suite too: left on, it could have another Crow
// merge a PR nobody wants merged.

extension AutoMergeController {
    /// Failures in a row to bring a PR into line with its setting before crowd
    /// says so on the session and slows down to one try every
    /// ``labelWriteRetryInterval``. It never stops trying, so an outage or a
    /// rate limit passes by itself.
    nonisolated static let maxLabelWriteFailures = 3
    nonisolated static let labelWriteRetryInterval: TimeInterval = 600

    /// How long after crowd wrote a label a poll that disagrees is read as one
    /// that started before the write, or as GitHub lagging behind it. A person
    /// who changes the label inside it is seen once it is over.
    nonisolated static let labelWriteSettleTime: TimeInterval = 180

    /// What one look at a PR's label came to.
    struct LabelSync: Equatable {
        /// The setting to store.
        var setting: StoredMergeSetting
        /// What crowd has to make the label, or nil when it already agrees.
        var write: Bool?
    }

    /// Pure: what the label a poll saw on the PR means for its setting.
    ///
    /// - `stored`: the session's setting, nil when nobody chose one and crowd
    ///   hasn't seen its PR before.
    /// - `start`: what such a session starts with
    ///   (``SessionAutonomy/startingSetting(session:links:worktrees:config:)``).
    /// - `settling`: crowd wrote the label within ``labelWriteSettleTime``.
    nonisolated static func syncLabel(
        stored: StoredMergeSetting?, start: SessionAutonomy.Resolution, prURL: String, labeled: Bool, settling: Bool
    ) -> LabelSync {
        var setting: StoredMergeSetting
        if let stored {
            setting = stored
            if let known = stored.labelSeen(onPR: prURL), known != labeled {
                guard !settling else { return LabelSync(setting: stored, write: nil) }
                if labeled, stored.mode != .ship {
                    setting = StoredMergeSetting(mode: .ship, source: .label)
                } else if !labeled, stored.mode == .ship {
                    setting = StoredMergeSetting(mode: .ask, source: .label)
                }
            }
        } else if labeled {
            setting = StoredMergeSetting(mode: .ship, source: .label)
        } else {
            setting = StoredMergeSetting(mode: start.mode, source: start.source)
        }
        setting.label = .init(prURL: prURL, present: labeled)
        let wanted = setting.mode == .ship
        return LabelSync(setting: setting, write: wanted == labeled ? nil : wanted)
    }

    /// Pure: ``syncLabel(stored:start:prURL:labeled:settling:)`` for all the
    /// sessions that link one PR, as one setting for the PR
    /// (``StoredMergeSetting/shared(_:)``). A session with none yet, joining a
    /// PR crowd already follows, brings only what it starts with: the label it
    /// finds may be one crowd put there for another. A setting that came from
    /// another PR's label says nothing about this one, so a session that moved
    /// here from that PR starts again. Nil for no session.
    nonisolated static func syncLabel(
        sharing sessions: [(stored: StoredMergeSetting?, start: SessionAutonomy.Resolution)],
        prURL: String, labeled: Bool, settling: Bool
    ) -> LabelSync? {
        let sessions = sessions.map { session in
            let fromAnotherPR = session.stored?.source == .label && session.stored?.label.map {
                $0.prURL.caseInsensitiveCompare(prURL) != .orderedSame
            } == true
            return (stored: fromAnotherPR ? nil : session.stored, start: session.start)
        }
        let seen = sessions.compactMap { $0.stored?.labelSeen(onPR: prURL) }
        let settings = sessions.map { session in
            session.stored == nil && !seen.isEmpty
                ? StoredMergeSetting(mode: session.start.mode, source: session.start.source)
                : syncLabel(
                    stored: session.stored, start: session.start, prURL: prURL, labeled: labeled,
                    settling: settling).setting
        }
        guard var setting = StoredMergeSetting.shared(settings) else { return nil }
        // crowd just wrote the label and this poll doesn't show it yet.
        let unsettled = settling && seen.contains(!labeled)
        setting.label = .init(prURL: prURL, present: unsettled ? !labeled : labeled)
        let wanted = setting.mode == .ship
        return LabelSync(setting: setting, write: unsettled || wanted == labeled ? nil : wanted)
    }

    /// Bring every session's setting and its PR's label into step with what
    /// this poll saw, and turn off GitHub auto-merge an earlier Crow armed on a
    /// PR that isn't Ship. Runs whether or not the watcher is on: the setting
    /// is shown either way, and GitHub would merge an armed PR without it.
    func applyMergeSettings(byURL: [String: ViewerPR]) {
        // Once per PR: the sessions that share one are settled together.
        var settled: Set<UUID> = []
        for session in appState.sessions
        where Self.sessionEligibleForAutoMerge(session) && !settled.contains(session.id) {
            settled.formUnion(owner.sessionsSharingPR(of: session))
            applyMergeSetting(sessionID: session.id, byURL: byURL)
        }
    }

    func applyMergeSetting(sessionID: UUID, byURL: [String: ViewerPR]) {
        guard let work = mergeSettingWork(sessionID: sessionID, byURL: byURL) else { return }
        owner.mergeIO.spawn { [weak self, weak tracker = owner] in
            guard let self, let tracker else { return }
            // `owner` is unowned, and this can outlast the caller.
            defer { withExtendedLifetime(tracker) {} }
            await work(self)
        }
    }

    /// Store what this look at the PR says its setting is, and return what
    /// GitHub has to be told, or nil when nothing is due: the PR is in line,
    /// or crowd failed lately and `now` isn't set (a retry sets it). Covers
    /// every session that links the PR.
    func mergeSettingWork(
        sessionID: UUID, byURL: [String: ViewerPR], now: Bool = false
    ) -> (@MainActor (AutoMergeController) async -> Void)? {
        // The session last: most finished ones' PRs aren't in the poll, and
        // finding it walks them all.
        guard let link = appState.links(for: sessionID).first(where: { $0.linkType == .pr }),
              let pr = byURL[link.url],
              let session = appState.sessions.first(where: { $0.id == sessionID }) else { return nil }
        guard pr.state == "OPEN" else {
            settingInLine(sessionID: sessionID, prURL: link.url)
            return nil
        }
        // Only a host whose labels crowd can both write and take off (GitHub):
        // elsewhere the setting has no label to mirror.
        guard let backend = codeBackend(for: session), Self.canMirrorLabel(backend),
              !labelWriting.contains(link.url) else { return nil }
        let sharing = owner.sessionsSharingPR(of: session)
        let sessions = [session] + appState.sessions.filter { $0.id != sessionID && sharing.contains($0.id) }
        let settling = labelWrittenAt[link.url].map {
            owner.mergeIO.now().timeIntervalSince($0) < Self.labelWriteSettleTime
        } ?? false
        let labeled = Self.hasAutoMergeLabel(pr: pr)
        guard let sync = Self.syncLabel(
            sharing: sessions.map { (owner.storedMergeSetting(for: $0), owner.startingMergeSetting(for: $0)) },
            prURL: link.url, labeled: labeled, settling: settling) else { return nil }
        for other in sessions {
            let stored = owner.storedMergeSetting(for: other)
            if let before = stored?.mode, before != sync.setting.mode {
                let why = stored?.labelSeen(onPR: link.url) == !labeled
                    ? "crow:merge was \(sync.setting.mode == .ship ? "added" : "removed") on GitHub"
                    : "takes the setting its PR has in another session"
                CrowLog.automation(
                    "merge-setting: #\(pr.number) \(why) — \(before.displayName) → "
                    + "\(sync.setting.mode.displayName) (session \(other.id.uuidString))")
                labelWriteFailures[link.url] = nil
            }
            owner.storeMergeSetting(sessionID: other.id, sync.setting)
        }

        let wasArmed = sessions.contains { $0.autoMergeEnabledAt != nil }
        // Where the merge train acts, GitHub merges nothing on its own either.
        let onTrain = owner.actingTrain(forPR: link.url) != nil
        // In flight means Crow itself just merged it.
        let armed = wasArmed && (sync.setting.mode != .ship || onTrain && !autoMergeInFlight.contains(link.url))
        // A PR on Hold with `ci:full`: a person, or an older Crow's reviewer,
        // added it. Off again, so no later push runs the suite.
        let suite = sync.setting.mode == .hold && pr.labels.contains {
            $0.name.caseInsensitiveCompare(CIGateConvention.fullSuiteLabel) == .orderedSame
        }
        // On Ship an armed PR stays armed, and Crow leaves the merge to GitHub.
        // Once somebody (or GitHub) turned that off, nothing would merge it.
        // In flight means Crow itself just merged it.
        let maybeOff = sync.setting.mode == .ship && wasArmed && !onTrain
            && !autoMergeInFlight.contains(link.url)
        let write = sync.write == true && Self.labelWaits(on: pr) ? nil : sync.write
        guard write != nil || armed || suite || maybeOff else {
            settingInLine(sessionID: sessionID, prURL: link.url)
            return nil
        }
        guard now || labelWriteFailures[link.url]?.waits(at: owner.mergeIO.now()) != true else { return nil }
        let url = link.url
        return { controller in
            var failures: [String] = []
            // Before `crow:merge`, or taking that off starts a suite first.
            if suite {
                do {
                    try await controller.owner.takeFullSuiteLabelOff(prURL: url, backend: backend)
                    CrowLog.automation("merge-setting: took ci:full off \(url), which is on Hold")
                } catch {
                    failures.append("couldn't take ci:full off it, so a push may still start its full suite: "
                        + String(error.localizedDescription.prefix(200)))
                }
            }
            if let present = write {
                do {
                    try await controller.writeMergeLabel(
                        sessionID: sessionID, prURL: url, present: present, backend: backend, ifStillWanted: true)
                } catch {
                    failures.append("couldn't \(present ? "add crow:merge to" : "take crow:merge off") it: "
                        + String(error.localizedDescription.prefix(200)))
                }
            }
            if armed, let failure = await controller.turnOffGitHubAutoMerge(sessionID: sessionID, prURL: url) {
                failures.append(failure)
            }
            if maybeOff { await controller.noticeGitHubAutoMergeOff(sessionID: sessionID, prURL: url) }
            guard let failure = failures.first else {
                controller.settingInLine(sessionID: sessionID, prURL: url)
                return
            }
            let count = (controller.labelWriteFailures[url]?.count ?? 0) + 1
            controller.labelWriteFailures[url] = LabelWriteFailure(
                count: count, last: controller.owner.mergeIO.now(), message: failure)
            CrowLog.automation(
                "merge-setting: #\(pr.number) couldn't be brought in line with \(sync.setting.mode.displayName) "
                + "(failure \(count)"
                + (count >= Self.maxLabelWriteFailures
                    ? ", next try in \(Int(Self.labelWriteRetryInterval / 60)) minutes" : "") + "): "
                + failure)
            if let session = controller.appState.sessions.first(where: { $0.id == sessionID }) {
                controller.publishSettingNotApplied(session: session, prURL: url)
            }
        }
    }

    /// Failures in a row to bring one PR into line with its setting.
    struct LabelWriteFailure: Equatable {
        var count: Int
        var last: Date
        /// What failed, for the session's row.
        var message: String

        /// Whether the next try has to wait.
        func waits(at now: Date) -> Bool {
            count >= maxLabelWriteFailures && now.timeIntervalSince(last) < labelWriteRetryInterval
        }
    }

    /// The PR agrees with its setting: forget its failures, and what they put
    /// on the session's row.
    private func settingInLine(sessionID: UUID, prURL: String) {
        labelWriteFailures[prURL] = nil
        for id in sharing(sessionID)
        where appState.autoMergeState[id]?.reason == AutoMergeSkipReason.settingNotApplied.rawValue {
            appState.autoMergeState[id] = nil
        }
    }

    /// `sessionID` and the other sessions that link its PR.
    private func sharing(_ sessionID: UUID) -> [UUID] {
        appState.sessions.first { $0.id == sessionID }.map { owner.sessionsSharingPR(of: $0) } ?? [sessionID]
    }

    /// Say on the session's row that its setting isn't in force on the PR, once
    /// crowd has failed ``maxLabelWriteFailures`` times in a row. False, with
    /// nothing published, before that.
    @discardableResult
    func publishSettingNotApplied(session: Session, prURL: String) -> Bool {
        guard let failure = labelWriteFailures[prURL], failure.count >= Self.maxLabelWriteFailures,
              let mode = owner.autonomy(for: session)?.mode else { return false }
        appState.autoMergeState[session.id] = AutoMergeState(
            phase: .stalled, reason: AutoMergeSkipReason.settingNotApplied.rawValue,
            message: "This PR is set to \(mode.displayName), but that isn't in force on GitHub yet: Crow "
                + failure.message + ". Crow tries again every \(Int(Self.labelWriteRetryInterval / 60)) minutes. "
                + "To try now, run `crow retry-auto-merge --session \(session.id.uuidString)`.",
            permanent: false)
        return true
    }

    /// Whether `crow:merge` has to stay off `pr` for now: it has `ci:full`, so
    /// adding the label would run its full suite again.
    nonisolated static func labelWaits(on pr: ViewerPR) -> Bool {
        !hasAutoMergeLabel(pr: pr) && CIGateConvention.hasFullSuiteLabel(pr.labels)
    }

    /// The PR read fresh, when ``labelWaits(on:)`` says it gets no label now.
    /// Nil when it can have one, or couldn't be read.
    func readIfLabelWaits(session: Session, prURL: String) async -> TargetedFetch? {
        let fetched = await fetchTargeted(session: session, prURL: prURL, assumeLabel: false)
        guard let pr = fetched.byURL[prURL], Self.labelWaits(on: pr) else { return nil }
        CrowLog.automation(
            "merge-setting: \(prURL) ships without crow:merge while it has ci:full, so its suite doesn't run again "
            + "(session \(session.id.uuidString))")
        return fetched
    }

    nonisolated static func canMirrorLabel(_ backend: CodeBackend) -> Bool {
        backend.capabilities.contains(.autoMergeLabel) && backend.capabilities.contains(.prModeMechanics)
    }

    /// Put `crow:merge` on the PR or take it off, and remember that crowd did,
    /// so the next polls don't read the change as a person's, in any session
    /// that links the PR. One write at a time per PR, so the last one asked
    /// for is the last to land. With `ifStillWanted`, a write the setting no
    /// longer calls for by its turn is dropped.
    func writeMergeLabel(
        sessionID: UUID, prURL: String, present: Bool, backend: CodeBackend, ifStillWanted: Bool = false
    ) async throws {
        while labelWriting.contains(prURL) { try await Task.sleep(nanoseconds: 20_000_000) }
        if ifStillWanted, let session = appState.sessions.first(where: { $0.id == sessionID }),
           let mode = owner.knownMergeSetting(for: session)?.mode, (mode == .ship) != present { return }
        labelWriting.insert(prURL)
        defer { labelWriting.remove(prURL) }
        if present {
            try await ensureMergeLabelOnce(repo: IssueTracker.repoSlug(fromPRURL: prURL), backend: backend)
            try await backend.addMergeLabel(prURL: prURL)
        } else {
            try await backend.removeLabel(prURL: prURL, name: Self.autoMergeLabel)
        }
        labelWrittenAt[prURL] = owner.mergeIO.now()
        for id in sharing(sessionID) {
            if present {
                owner.pendingMergeLabelSessions.insert(id)
            } else {
                owner.pendingMergeLabelSessions.remove(id)
            }
            appState.prStatus[id]?.hasMergeLabel = present
            if var setting = appState.sessions.first(where: { $0.id == id })
                .flatMap({ owner.storedMergeSetting(for: $0) }) {
                setting.label = .init(prURL: prURL, present: present)
                owner.storeMergeSetting(sessionID: id, setting)
            }
        }
        CrowLog.automation(
            "merge-setting: \(present ? "added crow:merge to" : "took crow:merge off") \(prURL) "
            + "(session \(sessionID.uuidString))")
    }

    /// Turn off the GitHub auto-merge an earlier Crow armed on the PR, else
    /// GitHub would still merge it. Returns what went wrong, or nil, also when
    /// it was already off. Crow itself hasn't armed any since crow#1977.
    func turnOffGitHubAutoMerge(sessionID: UUID, prURL: String) async -> String? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              wasArmed(sharing(sessionID)), let backend = codeBackend(for: session) else { return nil }
        do {
            try await backend.disableAutoMerge(prURL: prURL)
        } catch {
            return "couldn't turn off GitHub auto-merge on \(prURL), so GitHub may still merge it: "
                + String(error.localizedDescription.prefix(200))
        }
        forgetGitHubAutoMerge(sessionID: sessionID)
        return nil
    }

    /// A Ship PR an earlier Crow armed, whose auto-merge is off on GitHub by
    /// now: forget that it was armed, so Crow merges it itself. A read that
    /// fails changes nothing, and the next poll asks again.
    func noticeGitHubAutoMergeOff(sessionID: UUID, prURL: String) async {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              wasArmed(sharing(sessionID)), let backend = codeBackend(for: session),
              (try? await backend.isAutoMergeOff(prURL: prURL)) == true else { return }
        CrowLog.automation(
            "merge-setting: GitHub auto-merge is off on \(prURL), so Crow merges it (session \(sessionID.uuidString))")
        forgetGitHubAutoMerge(sessionID: sessionID)
        for id in sharing(sessionID)
        where appState.autoMergeState[id]?.reason == AutoMergeSkipReason.alreadyEnabled.rawValue {
            appState.autoMergeState[id] = nil
        }
    }

    private func wasArmed(_ ids: [UUID]) -> Bool {
        appState.sessions.contains { ids.contains($0.id) && $0.autoMergeEnabledAt != nil }
    }

    private func forgetGitHubAutoMerge(sessionID: UUID) {
        let ids = sharing(sessionID)
        for idx in appState.sessions.indices where ids.contains(appState.sessions[idx].id) {
            appState.sessions[idx].autoMergeEnabledAt = nil
        }
        store.mutate { data in
            for idx in data.sessions.indices where ids.contains(data.sessions[idx].id) {
                data.sessions[idx].autoMergeEnabledAt = nil
            }
        }
    }
}
