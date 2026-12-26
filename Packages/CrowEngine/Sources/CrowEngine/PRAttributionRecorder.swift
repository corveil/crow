import Foundation
import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider

/// PR→session attribution and the #694 rework/merge-rate signals, extracted
/// from `IssueTracker` (CROW-1094). Records the Crow-Session trailer mapping
/// and stamps reverts and named regression fixes. Persists through the shared, injected `JSONStore` (ADR 0012 / #728)
/// and refreshes the read-only `appState.prAttributions` mirror after every
/// write. Pure decision helpers stay `nonisolated static` for unit testing.
@MainActor
final class PRAttributionRecorder {
    private unowned let owner: IssueTracker
    private var appState: AppState { owner.appState }
    private var providerManager: ProviderManager { owner.providerManager }
    private var store: JSONStore { owner.store }

    /// Local alias mirroring `IssueTracker.ViewerPR` (both are `PRRecord`).
    typealias ViewerPR = PRRecord

    /// Last time the default-branch rework scan ran (#694). In-memory: a
    /// restart re-scans, which the per-target dedupe makes harmless.
    var lastReworkScanAt: Date?

    init(owner: IssueTracker) { self.owner = owner }

    /// Merge freshly parsed trailer UUIDs into the PR's attribution record
    /// (#693). Returns the record to persist, or nil when no write is
    /// needed: no trailers and no existing record, or nothing material
    /// changed since the last capture. `sessionIDs` is a monotonic ordered
    /// union — IDs observed once are never dropped, even if a rebase removes
    /// the commit that carried them. All parsed UUIDs are kept, known
    /// session or not; the auto-merge gate's known-session filter is a
    /// separate concern (`crowAuthored`). Pure so unit tests can exercise
    /// the merge without spinning up an `IssueTracker`.
    ///
    /// #694 additions: `parsedCommitSHAs` (branch commit SHAs from the same
    /// fetch that produced the trailers) union into `commitSHAs` — same
    /// monotonic semantics as `sessionIDs`, capped at `maxStoredCommitSHAs`;
    /// `mergeCommitSHA` and `closedAt` are stamped once, at the first
    /// MERGED/CLOSED observation, mirroring `mergedAt`.
    nonisolated static func capturedAttribution(
        existing: PRSessionAttribution?,
        pr: ViewerPR,
        parsedSessionIDs: [UUID],
        parsedCommitSHAs: [String] = [],
        now: Date
    ) -> PRSessionAttribution? {
        guard var attribution = existing else {
            guard !parsedSessionIDs.isEmpty else { return nil }
            var deduped: [UUID] = []
            for id in parsedSessionIDs where !deduped.contains(id) { deduped.append(id) }
            var dedupedSHAs: [String] = []
            for sha in parsedCommitSHAs where !sha.isEmpty && !dedupedSHAs.contains(sha) {
                guard dedupedSHAs.count < maxStoredCommitSHAs else { break }
                dedupedSHAs.append(sha)
            }
            return PRSessionAttribution(
                prURL: pr.url,
                repoNameWithOwner: pr.repoNameWithOwner,
                prNumber: pr.number,
                sessionIDs: deduped,
                state: pr.state,
                mergedAt: pr.state == "MERGED" ? now : nil,
                firstSeenAt: now,
                updatedAt: now,
                commitSHAs: dedupedSHAs.isEmpty ? nil : dedupedSHAs,
                mergeCommitSHA: pr.state == "MERGED" ? pr.mergeCommitOid : nil,
                closedAt: pr.state == "CLOSED" ? now : nil
            )
        }
        for id in parsedSessionIDs where !attribution.sessionIDs.contains(id) {
            attribution.sessionIDs.append(id)
        }
        var shas = attribution.commitSHAs ?? []
        for sha in parsedCommitSHAs where !sha.isEmpty && !shas.contains(sha) {
            guard shas.count < maxStoredCommitSHAs else { break }
            shas.append(sha)
        }
        attribution.commitSHAs = shas.isEmpty ? nil : shas
        attribution.state = pr.state
        if pr.state == "MERGED" && attribution.mergedAt == nil {
            attribution.mergedAt = now
        }
        if pr.state == "MERGED" && attribution.mergeCommitSHA == nil {
            attribution.mergeCommitSHA = pr.mergeCommitOid
        }
        if pr.state == "CLOSED" && attribution.closedAt == nil {
            attribution.closedAt = now
        }
        guard attribution.sessionIDs != existing?.sessionIDs
            || attribution.state != existing?.state
            || attribution.mergedAt != existing?.mergedAt
            || attribution.commitSHAs != existing?.commitSHAs
            || attribution.mergeCommitSHA != existing?.mergeCommitSHA
            || attribution.closedAt != existing?.closedAt else { return nil }
        attribution.updatedAt = now
        return attribution
    }

    /// Refresh the state of already-attributed PRs from a polled PR list
    /// (#693). Returns only the entries that changed; `mergedAt` is stamped
    /// once, at the first MERGED observation, and never moved. Never creates
    /// entries — attribution requires a trailer parse, which happens in
    /// `recordPRAttribution`. Pure for testability.
    nonisolated static func attributionStateUpdates(
        existing: [String: PRSessionAttribution],
        prs: [ViewerPR],
        now: Date
    ) -> [String: PRSessionAttribution] {
        var updates: [String: PRSessionAttribution] = [:]
        for pr in prs {
            guard let updated = capturedAttribution(
                existing: existing[pr.url], pr: pr, parsedSessionIDs: [], now: now
            ) else { continue }
            updates[pr.url] = updated
        }
        return updates
    }

    /// Resync the read-only AppState mirror after a `prAttributions`
    /// mutation, so the scorecard's merged and rework counts see the write.
    private func syncPRAttributionMirror() {
        appState.prAttributions = store.data.prAttributions ?? [:]
        owner.onPRAttributionsChanged?()
    }

    /// Persist the PR→session mapping parsed from the PR's commits (#693).
    /// Called from `prHasCrowAuthoredCommit` so attribution rides along with
    /// the existing trailer parse; the gate's boolean result is unaffected.
    /// #694: also unions the commit SHAs into the record (revert-detection
    /// targets) and scans the same commit messages for reverts of *other*
    /// attributed PRs in the same repo — a revert PR entering the auto-merge
    /// flow is the cheapest place to observe one.
    func recordPRAttribution(pr: ViewerPR, commits: [CommitInfo], now: Date = Date()) {
        let parsed = commits.flatMap { Self.extractCrowSessionUUIDs(from: $0.message) }
        let existingAll = store.data.prAttributions ?? [:]
        let attribution = Self.capturedAttribution(
            existing: existingAll[pr.url],
            pr: pr,
            parsedSessionIDs: parsed,
            parsedCommitSHAs: commits.map(\.sha),
            now: now
        )
        let revertUpdates = Self.revertDetections(
            commits: commits,
            attributions: existingAll,
            repo: pr.repoNameWithOwner,
            excludingPRURL: pr.url,
            sourcePRURL: pr.url,
            now: now
        )
        guard attribution != nil || !revertUpdates.isEmpty else { return }
        store.mutate { data in
            var attributions = data.prAttributions ?? [:]
            if let attribution { attributions[pr.url] = attribution }
            for (url, records) in revertUpdates {
                guard var target = attributions[url] else { continue }
                target.reverts = (target.reverts ?? []) + records
                target.updatedAt = now
                attributions[url] = target
            }
            data.prAttributions = attributions
        }
        syncPRAttributionMirror()
    }

    /// Update stored attribution state from a refresh cycle's PR list
    /// (#693). Once merged, a PR leaves the auto-merge/rebase flow (the
    /// only place commits are fetched), so state transitions — and the
    /// observed merge timestamp — are recorded here instead.
    func updatePRAttributions(viewerPRs: [ViewerPR], now: Date = Date()) {
        let existing = store.data.prAttributions ?? [:]
        guard !existing.isEmpty else { return }
        let updates = Self.attributionStateUpdates(existing: existing, prs: viewerPRs, now: now)
        guard !updates.isEmpty else { return }
        store.mutate { data in
            var attributions = data.prAttributions ?? [:]
            for (url, attribution) in updates { attributions[url] = attribution }
            data.prAttributions = attributions
        }
        syncPRAttributionMirror()
    }

    // MARK: - Rework / merge-rate metrics (#694, ADR 0008 follow-up 6)

    /// Minimum gap between default-branch rework scans. The scan is one
    /// REST call per repo with recent attributed merges; 30 min keeps that
    /// negligible next to the 60s poll while still surfacing reverts the
    /// same half-hour they land.
    nonisolated static let reworkScanInterval: TimeInterval = 30 * 60

    /// How far back a merged attribution keeps its repo in the rework scan,
    /// and the `since` horizon of each scan. Reverts of two-week-old merges
    /// are vanishingly rare, and the scan is single-page — a longer horizon
    /// would silently truncate on busy repos rather than see more.
    nonisolated static let reworkScanLookback: TimeInterval = 14 * 24 * 3600

    /// Cap on stored branch commit SHAs per attribution (`commitSHAs`).
    nonisolated static let maxStoredCommitSHAs = 100

    /// Shortest SHA prefix accepted by `shaMatches` — git's abbreviated-SHA
    /// convention. Anything shorter is too collision-prone to stamp rework on.
    nonisolated static let revertSHAMinPrefixLength = 7

    /// Pattern matching a Crow-Session commit trailer line. Anchored to
    /// line start (multiline) so trailing footers are required, not just
    /// anywhere in the body. The captured group is the UUID string.
    /// `nonisolated` because it's consumed from the `nonisolated static`
    /// extraction helper (which is in turn called by unit tests).
    nonisolated private static let crowSessionTrailerPattern = #"^Crow-Session:\s*([0-9A-Fa-f-]{36})\s*$"#

    /// Pattern matching git's conventional revert body line. Anchored to
    /// line start (multiline) like the Crow-Session trailer pattern; the
    /// captured group is the reverted commit's (possibly abbreviated) SHA.
    /// GitHub's Revert button and `git revert` both emit this line; the
    /// trailing `\b` tolerates GitHub's closing period.
    nonisolated private static let revertLinePattern = #"^This reverts commit ([0-9A-Fa-f]{7,40})\b"#

    /// Pattern matching a sentence that blames a PR for a regression:
    /// `Regression from #12`, `Regression from ABC-9 (#12)`, `broken by #12`,
    /// `caused by owner/repo#12`, `Fixes #12` or a PR URL in place of `#12`.
    /// Group 1 is the `owner/repo` when written, group 2 the PR number. Not
    /// anchored: these sit mid-paragraph, and `\s+` crosses wrapped lines.
    ///
    /// Deliberately narrow. "Follow-up to #12", "after #12" and "introduced in
    /// #12" describe stacked work as often as a repair, so none of them match,
    /// and neither does a denial ("no regression from #12").
    nonisolated private static let regressionCausePattern =
        #"(?<!\b(?:no|not|not a|without|without a)\s)(?<!n't\s)(?<!n't a\s)"#
        + #"\b(?:(?:regression|bug)\s+(?:from|in|introduced\s+(?:by|in)|caused\s+by)|(?:broken|caused)\s+by|fixes)"#
        + #"\s+(?:PR\s+)?(?:[A-Z][A-Z0-9]*-\d+\s+\()?(?:https://github\.com/)?([\w.-]+/[\w.-]+)?(?:#|/pull/)(\d+)\b"#

    /// Extract every Crow-Session UUID from a commit message. Returns an
    /// empty array when no trailers match. Pure for testability. Compiles
    /// the regex per call — NSRegularExpression isn't trivially Sendable
    /// across `nonisolated` boundaries in Swift 6, and the cost is
    /// negligible (only called on PRs entering the auto-merge flow).
    nonisolated static func extractCrowSessionUUIDs(from message: String) -> [UUID] {
        guard let regex = try? NSRegularExpression(
            pattern: crowSessionTrailerPattern,
            options: [.anchorsMatchLines]
        ) else { return [] }
        let range = NSRange(message.startIndex..., in: message)
        var result: [UUID] = []
        regex.enumerateMatches(in: message, range: range) { match, _, _ in
            guard let m = match,
                  let uuidRange = Range(m.range(at: 1), in: message),
                  let uuid = UUID(uuidString: String(message[uuidRange])) else { return }
            result.append(uuid)
        }
        return result
    }

    /// Extract every reverted-commit SHA from a commit message. Returns an
    /// empty array when no revert lines match. Pure for testability;
    /// compiles per call for the same Sendable reason as
    /// `extractCrowSessionUUIDs`.
    nonisolated static func extractRevertedCommitSHAs(from message: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: revertLinePattern,
            options: [.anchorsMatchLines]
        ) else { return [] }
        let range = NSRange(message.startIndex..., in: message)
        var result: [String] = []
        regex.enumerateMatches(in: message, range: range) { match, _, _ in
            guard let m = match,
                  let shaRange = Range(m.range(at: 1), in: message) else { return }
            result.append(String(message[shaRange]))
        }
        return result
    }

    /// The numbers of the PRs in `repo` that a commit message blames for a
    /// regression. A reference to another repo's PR is skipped. Pure;
    /// compiles per call for the same Sendable reason as
    /// `extractCrowSessionUUIDs`.
    nonisolated static func extractRegressionCausePRs(from message: String, repo: String) -> Set<Int> {
        guard let regex = try? NSRegularExpression(
            pattern: regressionCausePattern,
            options: [.caseInsensitive]
        ) else { return [] }
        let range = NSRange(message.startIndex..., in: message)
        var result: Set<Int> = []
        regex.enumerateMatches(in: message, range: range) { match, _, _ in
            guard let m = match,
                  let numberRange = Range(m.range(at: 2), in: message),
                  let number = Int(message[numberRange]) else { return }
            if let slugRange = Range(m.range(at: 1), in: message),
               message[slugRange].lowercased() != repo.lowercased() { return }
            result.insert(number)
        }
        return result
    }

    /// Case-insensitive abbreviated-SHA comparison: true when either value
    /// is a prefix of the other and the shorter is at least
    /// `revertSHAMinPrefixLength` chars. Revert messages may carry either
    /// the full or an abbreviated SHA depending on how they were authored.
    nonisolated static func shaMatches(_ a: String, _ b: String) -> Bool {
        guard min(a.count, b.count) >= revertSHAMinPrefixLength else { return false }
        let la = a.lowercased(), lb = b.lowercased()
        return la.hasPrefix(lb) || lb.hasPrefix(la)
    }

    /// All SHAs a revert of `attribution` could name: the merge/squash
    /// commit (Crow's own merges are squashes, so this is the primary
    /// target) plus the branch commits (merge-commit/rebase strategies).
    nonisolated private static func revertTargets(of attribution: PRSessionAttribution) -> [String] {
        var targets = attribution.commitSHAs ?? []
        if let mergeSHA = attribution.mergeCommitSHA { targets.append(mergeSHA) }
        return targets
    }

    /// Scan `commits` for conventional revert lines naming a stored SHA of
    /// a same-repo attribution, and return the new `PRRevertRecord`s to
    /// append, keyed by the reverted attribution's PR URL. Pure; callers
    /// persist. Dedupe: a target attribution gains at most one record per
    /// `revertedCommitSHA` (prefix-tolerant), across both its existing
    /// records and this batch — so a revert observed first via its PR's
    /// commit fetch and again via the default-branch scan stamps once.
    /// Skips:
    /// - `excludingPRURL` (a PR's own commit fetch never reverts itself);
    /// - self-reverts: the reverting commit is one of the target's own SHAs
    ///   (an in-PR revert of an in-PR commit is internal churn, not rework).
    nonisolated static func revertDetections(
        commits: [CommitInfo],
        attributions: [String: PRSessionAttribution],
        repo: String,
        excludingPRURL: String?,
        sourcePRURL: String?,
        now: Date
    ) -> [String: [PRRevertRecord]] {
        var updates: [String: [PRRevertRecord]] = [:]
        for commit in commits {
            let targets = extractRevertedCommitSHAs(from: commit.message)
            guard !targets.isEmpty else { continue }
            for (url, attribution) in attributions {
                guard attribution.repoNameWithOwner == repo, url != excludingPRURL else { continue }
                let ownSHAs = revertTargets(of: attribution)
                // Self-revert guard: the reverting commit belongs to the
                // attribution it would be stamped on.
                guard !commit.sha.isEmpty,
                      !ownSHAs.contains(where: { shaMatches($0, commit.sha) }) else { continue }
                for target in targets {
                    guard ownSHAs.contains(where: { shaMatches($0, target) }) else { continue }
                    let already = (attribution.reverts ?? []) + (updates[url] ?? [])
                    guard !already.contains(where: { shaMatches($0.revertedCommitSHA, target) }) else { continue }
                    updates[url, default: []].append(PRRevertRecord(
                        revertedCommitSHA: target,
                        revertCommitSHA: commit.sha,
                        sourcePRURL: sourcePRURL,
                        detectedAt: now
                    ))
                }
            }
        }
        return updates
    }

    /// Scan `commits`, landed on `repo`'s default branch, for messages that
    /// blame a merged attribution for a regression, and return the new
    /// `RegressionFixRecord`s to append, keyed by the blamed PR's URL. Pure;
    /// callers persist. Dedupes by commit. Skips:
    /// - the blamed PR's own commits, which can't fix it after the merge;
    /// - a revert of that PR, which counts once, as a revert.
    ///
    /// Only what the author wrote counts. Which files or lines two PRs share is
    /// never looked at, so a changelog every PR touches can't link them
    /// (crow#1981).
    nonisolated static func regressionFixDetections(
        commits: [CommitInfo],
        attributions: [String: PRSessionAttribution],
        repo: String,
        now: Date
    ) -> [String: [RegressionFixRecord]] {
        var updates: [String: [RegressionFixRecord]] = [:]
        for commit in commits where !commit.sha.isEmpty {
            let blamed = extractRegressionCausePRs(from: commit.message, repo: repo)
            guard !blamed.isEmpty else { continue }
            let reverted = extractRevertedCommitSHAs(from: commit.message)
            for (url, attribution) in attributions {
                guard attribution.repoNameWithOwner == repo, attribution.state == "MERGED",
                      blamed.contains(attribution.prNumber) else { continue }
                let ownSHAs = revertTargets(of: attribution)
                guard !ownSHAs.contains(where: { own in
                    shaMatches(own, commit.sha) || reverted.contains { shaMatches(own, $0) }
                }) else { continue }
                let already = (attribution.regressionFixes ?? []) + (updates[url] ?? [])
                guard !already.contains(where: { $0.fixCommitSHA == commit.sha }) else { continue }
                updates[url, default: []].append(RegressionFixRecord(fixCommitSHA: commit.sha, detectedAt: now))
            }
        }
        return updates
    }

    /// Scan the default branch of every repo with a recently merged
    /// attribution for reverts (#694) and named regression fixes (crow#1981).
    /// Catches the ones that never pass through Crow's PR flow — direct pushes
    /// and PRs merged by others. Throttled to `reworkScanInterval`; single page
    /// of recent commits per repo, idempotent via the detections' dedupe.
    func scanDefaultBranchesForRework(now: Date = Date()) async {
        if let last = lastReworkScanAt, now.timeIntervalSince(last) < Self.reworkScanInterval { return }
        lastReworkScanAt = now
        let attributions = store.data.prAttributions ?? [:]
        let since = now.addingTimeInterval(-Self.reworkScanLookback)
        let repos = Set(attributions.values
            .filter { attribution in
                guard let mergedAt = attribution.mergedAt, mergedAt >= since else { return false }
                return URL(string: attribution.prURL)?.host == "github.com"
            }
            .map(\.repoNameWithOwner))
        guard !repos.isEmpty,
              let backend = providerManager.codeBackend(for: .github) else { return }
        for repo in repos.sorted() {
            let commits: [CommitInfo]
            do {
                commits = try await Task.detached {
                    try await backend.fetchRecentDefaultBranchCommits(repoSlug: repo, since: since)
                }.value
            } catch {
                CrowLog.info("[Crow] fetchRecentDefaultBranchCommits failed for \(repo): \(error.localizedDescription)")
                continue
            }
            // Re-read inside the loop so a prior repo's writes are visible.
            let current = store.data.prAttributions ?? [:]
            let reverts = Self.revertDetections(
                commits: commits,
                attributions: current,
                repo: repo,
                excludingPRURL: nil,
                sourcePRURL: nil,
                now: now
            )
            let fixes = Self.regressionFixDetections(
                commits: commits, attributions: current, repo: repo, now: now)
            guard !reverts.isEmpty || !fixes.isEmpty else { continue }
            store.mutate { data in
                var attributions = data.prAttributions ?? [:]
                for url in Set(reverts.keys).union(fixes.keys) {
                    guard var target = attributions[url] else { continue }
                    if let records = reverts[url] { target.reverts = (target.reverts ?? []) + records }
                    if let records = fixes[url] {
                        target.regressionFixes = (target.regressionFixes ?? []) + records
                    }
                    target.updatedAt = now
                    attributions[url] = target
                }
                data.prAttributions = attributions
            }
            syncPRAttributionMirror()
        }
    }
}

// MARK: - IssueTracker compatibility surface (CROW-1251)
//
// Preserves the `IssueTracker.extractCrowSessionUUIDs` spelling used by
// `IssueTrackerAutoMergeTests`. The helper lives here with the rest of the
// trailer parse; production callers use `PRAttributionRecorder` directly.
extension IssueTracker {
    nonisolated static func extractCrowSessionUUIDs(from message: String) -> [UUID] {
        PRAttributionRecorder.extractCrowSessionUUIDs(from: message)
    }
}
