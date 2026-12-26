import Foundation

/// How Crow says on GitHub that one of its review sessions is running on a PR
/// (CROW-1310).
///
/// The signal is a `crow/reviewing` commit status on the PR's head
/// (crow#1975). It was the `crow:reviewing` label, but GitHub sends `labeled`
/// and `unlabeled` for every label, so on a repo whose suite is gated on
/// `ci:full` each review restarted that suite twice. A commit status starts no
/// `pull_request` workflow. Crow still reads the label, because a reviewer's
/// older Crow writes it, and takes off the ones this account left behind.
///
/// One signal, not one per user: whoever set the status last is reviewing. The
/// status names its PR and the machine that set it (``Running``), and only that
/// machine's Crow ends it, so no Crow ends a review it can't see. The label
/// has only an account to go by.
///
/// The decisions here are pure. The daemon applies them; the review clone never
/// writes to the PR.
public enum ReviewingLabel {
    /// The label older builds write.
    public static let name = "crow:reviewing"

    // MARK: The commit status

    public static let statusContext = "crow/reviewing"

    /// The status is always `success`, and its description says which of the
    /// two it is. `pending` would turn the PR's rollup `PENDING` and its merge
    /// state `UNSTABLE`, so a Crow that quit mid-review would hold the PR.
    public static let inProgressDescription = "Review in progress"
    public static let finishedDescription = "Review finished"

    /// A review that a commit's `crow/reviewing` status says is running.
    ///
    /// The status sits on a commit, and the account that set it can run Crow on
    /// two machines, so neither says which review it is. Its link does: the PR,
    /// with the machine's tag after the `#`.
    public struct Running: Codable, Sendable, Equatable {
        public var reviewer: String
        public var prURL: String
        /// ``machineTag(machineID:)`` of the machine that set it.
        public var machine: String

        public init(reviewer: String, prURL: String, machine: String) {
            self.reviewer = reviewer
            self.prURL = prURL
            self.machine = machine
        }

        /// Nil for another context, a finished review, or a status without a
        /// creator or the link Crow writes.
        public init?(context: String?, description: String?, creator: String?, link: String?) {
            guard context == statusContext, description == inProgressDescription,
                  let creator, !creator.isEmpty,
                  let link, let mark = link.range(of: linkMark, options: .backwards) else { return nil }
            let prURL = String(link[..<mark.lowerBound]), machine = String(link[mark.upperBound...])
            guard !prURL.isEmpty, !machine.isEmpty else { return nil }
            self.init(reviewer: creator, prURL: prURL, machine: machine)
        }

        /// Who is reviewing `url`. Nil when the status is another PR's: two
        /// PRs can have the same head commit.
        public func reviewer(of url: String) -> String? {
            canonicalPRURL(url) == canonicalPRURL(prURL) ? reviewer : nil
        }
    }

    private static let linkMark = "#crow-reviewing-"

    /// The status's `target_url`, which ``Running`` reads back.
    public static func statusLink(prURL: String, machine: String) -> String {
        prURL + linkMark + machine
    }

    /// What names a machine in the status: a short hash of its id, because
    /// anyone who can see the PR can read it.
    public static func machineTag(machineID: String) -> String {
        String(SHA256Digest.hex(Array("\(statusContext):\(machineID.lowercased())".utf8)).prefix(12))
    }

    /// Whether GitHub's answer to setting the status will be the same next
    /// time: no write access (404, or 403), or a commit that can take no more
    /// (422). A rate limit is also a 403, and passes.
    public static func isRefusal(_ message: String) -> Bool {
        if message.localizedCaseInsensitiveContains("rate limit") { return false }
        return ["HTTP 403", "HTTP 404", "HTTP 422"].contains { message.contains($0) }
    }

    /// An open PR as the board poll read it.
    public struct PolledPR: Sendable, Equatable {
        public var url: String
        public var headSHA: String
        /// The review the head's status says is running, which can be another
        /// PR's. Never from the label.
        public var status: Running?

        public init(url: String, headSHA: String, status: Running?) {
            self.url = url
            self.headSHA = headSHA
            self.status = status
        }
    }

    /// Which polled PRs' statuses are wrong. `start`: this Crow is reviewing
    /// and the head says nobody is, because the author pushed (a status stays
    /// on its commit) or the first write failed. `end`: this machine set the
    /// status, and the review it names isn't live here (a crash, a failed
    /// write). Any other running review is left alone either way, so two Crows
    /// that share a head never undo each other.
    public static func statusCorrections(
        polled: [PolledPR], liveReviewPRURLs: Set<String>, machine: String
    ) -> (start: [PolledPR], end: [PolledPR]) {
        let live = Set(liveReviewPRURLs.map(canonicalPRURL))
        // The searches overlap: a PR can be in two lists.
        var byURL: [String: PolledPR] = [:]
        var order: [String] = []
        for pr in polled where !pr.headSHA.isEmpty {
            let key = canonicalPRURL(pr.url)
            if byURL[key] == nil { order.append(key) }
            if byURL[key]?.status == nil { byURL[key] = pr }
        }
        let prs = order.compactMap { byURL[$0] }
        return (
            start: prs.filter { $0.status == nil && live.contains(canonicalPRURL($0.url)) },
            end: prs.filter { pr in
                pr.status.map { $0.machine == machine && !live.contains(canonicalPRURL($0.prURL)) } ?? false
            }
        )
    }

    // MARK: The label

    /// One `LabeledEvent` from a PR timeline. `createdAt` nil means the host
    /// didn't send a timestamp; callers still order those by their position.
    public struct Event: Sendable, Equatable {
        public var label: String
        public var actor: String?
        public var createdAt: Date?

        public init(label: String, actor: String?, createdAt: Date? = nil) {
            self.label = label
            self.actor = actor
            self.createdAt = createdAt
        }
    }

    /// A PR that currently carries the label, plus whoever last added it.
    public struct Candidate: Sendable, Equatable {
        public var url: String
        public var latestActor: String?
        /// The PR also carries `ci:full`, so any label change restarts its suite.
        public var hasFullSuiteLabel: Bool

        public init(url: String, latestActor: String?, hasFullSuiteLabel: Bool = false) {
            self.url = url
            self.latestActor = latestActor
            self.hasFullSuiteLabel = hasFullSuiteLabel
        }
    }

    /// Why a review session is leaving the active set. `.reReviewHandoff` is
    /// the one end that keeps the signal: the next round starts immediately.
    public enum SessionEnd: Sendable, Equatable {
        case completed
        case deleted
        case reaped
        case reReviewHandoff
    }

    /// Login of the latest event that added `label`. Other labels are ignored.
    /// Equal timestamps keep the later event, which is the timeline order
    /// GitHub returns (`last:` is chronological).
    public static func latestActor(in events: [Event], label: String = name) -> String? {
        let matches = events.enumerated().filter {
            $0.element.label.caseInsensitiveCompare(label) == .orderedSame
        }
        guard let best = matches.max(by: { a, b in
            let ad = a.element.createdAt ?? .distantPast
            let bd = b.element.createdAt ?? .distantPast
            if ad != bd { return ad < bd }
            return a.offset < b.offset
        }) else { return nil }
        let actor = best.element.actor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return actor.isEmpty ? nil : actor
    }

    /// Take the label off only when the viewer is the latest actor who added it.
    /// An unknown actor or an unknown viewer keeps it: removing it would guess,
    /// and the guess can erase someone else's in-progress review.
    public static func shouldRemove(latestActor: String?, viewerLogin: String) -> Bool {
        let viewer = viewerLogin.trimmingCharacters(in: .whitespacesAndNewlines)
        let actor = latestActor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !viewer.isEmpty, !actor.isEmpty else { return false }
        return actor.caseInsensitiveCompare(viewer) == .orderedSame
    }

    /// Whether this end of a review session should end the signal, before the
    /// check of who set it. The toggle gates every end. A re-review handoff does not:
    /// the new round starts in the same call, and ending first would flash the
    /// signal off between rounds.
    public static func shouldClear(on end: SessionEnd, enabled: Bool) -> Bool {
        guard enabled else { return false }
        switch end {
        case .reReviewHandoff: return false
        case .completed, .deleted, .reaped: return true
        }
    }

    /// PRs whose `crow:reviewing` label the viewer added, that have no live
    /// review session and don't carry `ci:full`. With `ci:full` on, removing
    /// any label restarts the suite, so those keep it until `ci:full` comes off
    /// or the PR closes. The returned URLs are the originals (what `gh` was
    /// given); matching against live sessions is case-insensitive and ignores
    /// a trailing slash.
    public static func staleRemovals(
        candidates: [Candidate],
        liveReviewPRURLs: Set<String>,
        viewerLogin: String
    ) -> [String] {
        let live = Set(liveReviewPRURLs.map(canonicalPRURL))
        var seen = Set<String>()
        var out: [String] = []
        for candidate in candidates {
            let key = canonicalPRURL(candidate.url)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            guard !live.contains(key), !candidate.hasFullSuiteLabel else { continue }
            guard shouldRemove(latestActor: candidate.latestActor, viewerLogin: viewerLogin) else { continue }
            out.append(candidate.url)
        }
        return out
    }

    /// Comparison key for a PR URL. Not a canonical GitHub form — just stable
    /// enough that a trailing slash or a case difference doesn't look like a
    /// different PR to the sweep.
    public static func canonicalPRURL(_ url: String) -> String {
        var trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.lowercased()
    }
}
