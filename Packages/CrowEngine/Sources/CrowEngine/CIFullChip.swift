import CrowCore
import CrowIPC
import Foundation

/// What the web's CI chip draws from, for one session (crow#2007, trial flag
/// `ci.fullChip`): `ci_full` on a `list-sessions-live` row, a sibling of `pr`.
/// It is on the row only while the flag is on, the PR is open, and its repo
/// follows the CI Gate convention. `pr-glyphs.js` turns it into the chip.
public struct CIFullSnapshot: Sendable, Equatable {
    /// Nil when the PR has no `ci:full`.
    public let suite: PRStatus.FullSuiteState?
    /// The missing label is the only reason the checks read as unknown.
    public let awaitsLabel: Bool
    /// The PR's place in the CI queue. Nil when it is labeled, the queue is
    /// off, or the queue doesn't have it.
    public let queue: CIQueuePlace?

    /// ```
    /// {"label": bool, "suite": "pending|running|passed|failed" | null,
    ///  "awaits_label": bool, "queue": {"phase", "reasons": []} | null}
    /// ```
    public var json: JSONValue {
        .object([
            "label": .bool(suite != nil),
            "suite": suite.map { .string($0.rawValue) } ?? .null,
            "awaits_label": .bool(awaitsLabel),
            "queue": queue.map {
                .object(["phase": .string($0.phase.rawValue), "reasons": .array($0.reasons.map { .string($0) })])
            } ?? .null,
        ])
    }
}

/// Which sessions get a CI chip, and from what: made once per
/// `list-sessions-live` call. Reads only what crowd holds in memory.
@MainActor
public struct CIFullChipSource {
    private let appState: AppState
    private let queue: CIQueueController?
    /// The repos where some session's PR shows the convention, so a sibling
    /// PR whose head has no checks yet still counts.
    private let repos: Set<String>

    /// Nil when the trial flag is off.
    public init?(appState: AppState, config: AppConfig?, queue: CIQueueController?) {
        let config = config ?? AppConfig()
        guard ExperimentFlags.isOn(.ciFullChip, in: config) else { return nil }
        self.appState = appState
        self.queue = config.ciQueue.enabled ? queue : nil
        repos = Set(appState.sessions.compactMap { session in
            guard let pr = appState.prStatus[session.id], Self.showsConvention(pr) else { return nil }
            return Self.pullRequest(of: session.id, in: appState)?.repo
        })
    }

    public func snapshot(for sessionID: UUID) -> CIFullSnapshot? {
        guard let pr = appState.prStatus[sessionID], pr.isOpen, !pr.isMerged else { return nil }
        let ref = Self.pullRequest(of: sessionID, in: appState)
        let place = pr.fullSuite == nil ? ref.flatMap { queue?.place(repo: $0.repo, number: $0.number) } : nil
        guard Self.showsConvention(pr) || place != nil || ref.map({ repos.contains($0.repo) }) == true else {
            return nil
        }
        return CIFullSnapshot(suite: pr.fullSuite, awaitsLabel: pr.awaitsFullSuite, queue: place)
    }

    private static func showsConvention(_ pr: PRStatus) -> Bool { pr.usesCIGate || pr.fullSuite != nil }

    private static func pullRequest(of id: UUID, in appState: AppState) -> (repo: String, number: Int)? {
        appState.links(for: id).first { $0.linkType == .pr }.flatMap { CIQueueTracked.parse(url: $0.url) }
    }
}
