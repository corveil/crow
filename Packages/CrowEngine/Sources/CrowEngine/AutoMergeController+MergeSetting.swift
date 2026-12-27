import Foundation
import CrowCore
import CrowProvider

// MARK: - The merge setting and its label (crow#1977)
//
// Each session's PR has one stored merge setting: Ship, Ask me or Hold. The
// `crow:merge` label mirrors it, both ways. crowd puts the label on a Ship PR
// and takes it off any other, and a person who adds or removes the label on
// GitHub changes the setting: adding it is Ship, removing it is Ask me.
//
// The stored setting remembers whether the label was on the PR when crowd last
// looked. A poll that sees something else saw a person change it; a poll that
// sees the same, while the setting says otherwise, has a label to write.

extension AutoMergeController {
    /// Failed label writes, or failed attempts to turn off GitHub auto-merge,
    /// before crowd stops retrying a PR until its setting changes.
    nonisolated static let maxLabelWriteFailures = 3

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

    /// Bring every session's setting and its PR's label into step with what
    /// this poll saw, and turn off GitHub auto-merge an earlier Crow armed on a
    /// PR that isn't Ship. Runs whether or not the watcher is on: the setting
    /// is shown either way, and GitHub would merge an armed PR without it.
    func applyMergeSettings(byURL: [String: ViewerPR]) {
        for session in appState.sessions where Self.sessionEligibleForAutoMerge(session) {
            applyMergeSetting(sessionID: session.id, byURL: byURL)
        }
    }

    func applyMergeSetting(sessionID: UUID, byURL: [String: ViewerPR]) {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let link = appState.links(for: sessionID).first(where: { $0.linkType == .pr }),
              let pr = byURL[link.url], pr.state == "OPEN",
              // Only a host whose labels crowd can both write and take off
              // (GitHub): elsewhere the setting has no label to mirror.
              let backend = codeBackend(for: session), Self.canMirrorLabel(backend),
              !labelWriting.contains(sessionID) else { return }
        let settling = labelWrittenAt[link.url].map {
            owner.mergeIO.now().timeIntervalSince($0) < Self.labelWriteSettleTime
        } ?? false
        let sync = Self.syncLabel(
            stored: session.mergeSetting, start: owner.startingMergeSetting(for: session),
            prURL: link.url, labeled: Self.hasAutoMergeLabel(pr: pr), settling: settling)
        if let before = session.mergeSetting?.mode, before != sync.setting.mode {
            CrowLog.automation(
                "merge-setting: #\(pr.number) crow:merge was \(sync.setting.mode == .ship ? "added" : "removed") "
                + "on GitHub — \(before.displayName) → \(sync.setting.mode.displayName) (session \(sessionID.uuidString))")
            labelWriteFailures[link.url] = nil
        }
        owner.storeMergeSetting(sessionID: sessionID, sync.setting)

        let armed = sync.setting.mode != .ship && session.autoMergeEnabledAt != nil
        guard sync.write != nil || armed,
              (labelWriteFailures[link.url] ?? 0) < Self.maxLabelWriteFailures else { return }
        let url = link.url
        owner.mergeIO.spawn { [weak self, weak tracker = owner] in
            guard let self, let tracker else { return }
            // `owner` is unowned, and this can outlast the caller.
            defer { withExtendedLifetime(tracker) {} }
            var failures: [String] = []
            if let present = sync.write {
                do {
                    try await self.writeMergeLabel(sessionID: sessionID, prURL: url, present: present, backend: backend)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            if armed, let failure = await self.turnOffGitHubAutoMerge(sessionID: sessionID, prURL: url) {
                failures.append(failure)
            }
            guard let failure = failures.first else {
                self.labelWriteFailures[url] = nil
                return
            }
            let count = (self.labelWriteFailures[url] ?? 0) + 1
            self.labelWriteFailures[url] = count
            CrowLog.automation(
                "merge-setting: #\(pr.number) couldn't be brought in line with \(sync.setting.mode.displayName) "
                + "(attempt \(count)/\(Self.maxLabelWriteFailures)"
                + (count >= Self.maxLabelWriteFailures ? ", giving up until its setting changes" : "") + "): "
                + String(failure.prefix(200)))
        }
    }

    nonisolated static func canMirrorLabel(_ backend: CodeBackend) -> Bool {
        backend.capabilities.contains(.autoMergeLabel) && backend.capabilities.contains(.prModeMechanics)
    }

    /// Put `crow:merge` on the PR or take it off, and remember that crowd did,
    /// so the next polls don't read the change as a person's.
    func writeMergeLabel(sessionID: UUID, prURL: String, present: Bool, backend: CodeBackend) async throws {
        labelWriting.insert(sessionID)
        defer { labelWriting.remove(sessionID) }
        if present {
            try await ensureMergeLabelOnce(repo: IssueTracker.repoSlug(fromPRURL: prURL), backend: backend)
            try await backend.addMergeLabel(prURL: prURL)
            owner.pendingMergeLabelSessions.insert(sessionID)
        } else {
            try await backend.removeLabel(prURL: prURL, name: Self.autoMergeLabel)
            owner.pendingMergeLabelSessions.remove(sessionID)
        }
        labelWrittenAt[prURL] = owner.mergeIO.now()
        appState.prStatus[sessionID]?.hasMergeLabel = present
        if var setting = appState.sessions.first(where: { $0.id == sessionID })?.mergeSetting {
            setting.label = .init(prURL: prURL, present: present)
            owner.storeMergeSetting(sessionID: sessionID, setting)
        }
        CrowLog.automation(
            "merge-setting: \(present ? "added crow:merge to" : "took crow:merge off") \(prURL) "
            + "(session \(sessionID.uuidString))")
    }

    /// Turn off the GitHub auto-merge an earlier Crow armed on the PR, else
    /// GitHub would still merge it. Returns what went wrong, or nil. Crow
    /// itself hasn't armed any since crow#1977.
    func turnOffGitHubAutoMerge(sessionID: UUID, prURL: String) async -> String? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              session.autoMergeEnabledAt != nil, let backend = codeBackend(for: session) else { return nil }
        do {
            try await backend.disableAutoMerge(prURL: prURL)
        } catch {
            return "couldn't turn off GitHub auto-merge on \(prURL), so GitHub may still merge it: "
                + String(error.localizedDescription.prefix(200))
        }
        if let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) {
            appState.sessions[idx].autoMergeEnabledAt = nil
        }
        store.mutate { data in
            if let idx = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[idx].autoMergeEnabledAt = nil
            }
        }
        return nil
    }
}
