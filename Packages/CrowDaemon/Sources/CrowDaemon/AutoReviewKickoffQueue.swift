import CrowCore
import CrowEngine
import Foundation

/// In-memory `(request id, head SHA)` dedupe for the auto-review watcher.
///
/// The fingerprint is inserted synchronously when a kickoff is accepted, so
/// a second poll during the clone cannot enqueue a duplicate. It is removed
/// if that kickoff returns nil — metadata failure, clone failure, or the
/// serializer's timeout — so the same head is retried on a later poll
/// (CROW-1323). A non-nil id (created, re-reviewed, or an already-live
/// session) keeps the fingerprint until the head changes or the daemon
/// restarts. `createReviewSession` still refuses to duplicate a live round,
/// so a restart's worst case is one redundant metadata fetch.
final class AutoReviewKickoffQueue: @unchecked Sendable {
    let serializer: ReviewKickoffSerializer
    private let lock = NSLock()
    private var fingerprints: Set<String> = []
    /// The fingerprint each PR URL was last enqueued with.
    private var lastByURL: [String: String] = [:]
    /// Fingerprints ``allowRetry(url:)`` already gave a second round.
    private var retried: Set<String> = []

    init(serializer: ReviewKickoffSerializer) {
        self.serializer = serializer
    }

    /// Filter `requests` to `patterns` and enqueue one kickoff per new head.
    /// Returns immediately; each kickoff runs on `serializer`.
    func schedule(
        requests: [ReviewRequest],
        patterns: [String],
        kickoff: @escaping @Sendable (String) async -> UUID?
    ) {
        for request in requests {
            guard repoMatchesPatterns(request.repo, patterns: patterns) else { continue }
            schedule(id: request.id, head: request.headRefOid, url: request.url, kickoff: kickoff)
        }
    }

    /// Enqueue one kickoff per new head of the viewer's own PRs that need a
    /// self-review (CROW-1767). The candidates are already filtered to
    /// opted-in repos (`SelfReviewKickoff`). A candidate's id is the one a
    /// `ReviewRequest` for the same PR carries, so a requested review and a
    /// self-review of one head share a fingerprint and start one session.
    func schedule(
        selfReviews candidates: [SelfReviewKickoff.Candidate],
        kickoff: @escaping @Sendable (String) async -> UUID?
    ) {
        for candidate in candidates {
            schedule(id: candidate.id, head: candidate.headRefOid, url: candidate.url, kickoff: kickoff)
        }
    }

    private func schedule(
        id: String, head: String?, url: String,
        kickoff: @escaping @Sendable (String) async -> UUID?
    ) {
        let fingerprint = Self.fingerprint(id: id, head: head)
        guard insert(fingerprint, url: url) else { return }
        let serializer = self.serializer
        Task {
            let task = await serializer.enqueue(url: url) { await kickoff(url) }
            if await task.value == nil {
                self.remove(fingerprint)
            }
        }
    }

    func contains(requestID: String, head: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return fingerprints.contains(Self.fingerprint(id: requestID, head: head))
    }

    private static func fingerprint(id: String, head: String?) -> String {
        "\(id)\n\(head ?? "")"
    }

    /// Let `url`'s head be enqueued again: its round died without a verdict
    /// because its clone was deleted (crow#1921). Once per head, so a clone
    /// that keeps vanishing doesn't start rounds forever.
    func allowRetry(url: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let fingerprint = lastByURL[url], retried.insert(fingerprint).inserted else { return }
        fingerprints.remove(fingerprint)
    }

    private func insert(_ fingerprint: String, url: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        lastByURL[url] = fingerprint
        return fingerprints.insert(fingerprint).inserted
    }

    private func remove(_ fingerprint: String) {
        lock.lock()
        fingerprints.remove(fingerprint)
        lock.unlock()
    }
}
