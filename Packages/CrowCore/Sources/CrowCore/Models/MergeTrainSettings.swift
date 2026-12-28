import Foundation

/// Where the merge train acts (crow#1983, ADR 0047).
///
/// In a repo listed here, `crowd`'s `MergeTrain` is the only part of crowd that
/// adds or removes `ci:full`, updates a branch because it is behind, or merges.
/// Everywhere else the train at most plans (the `merge.trainShadow` trial), and
/// the auto-merge watcher, auto-rebase and the CI queue work as they did. No
/// repo is listed until the operator puts it there. Read fresh on every pass,
/// so a change needs no restart.
public struct MergeTrainSettings: Codable, Sendable, Equatable {
    /// `owner/name`, in lower case, sorted.
    public private(set) var actingRepos: [String]

    public init(actingRepos: [String] = []) {
        self.actingRepos = Self.normalized(actingRepos)
    }

    public func acts(in repo: String) -> Bool { actingRepos.contains(repo.lowercased()) }

    public mutating func setActs(_ acts: Bool, in repo: String) {
        let others = actingRepos.filter { $0 != repo.lowercased() }
        actingRepos = Self.normalized(acts ? others + [repo] : others)
    }

    private static func normalized(_ repos: [String]) -> [String] {
        Set(repos.map { $0.lowercased() }).sorted()
    }

    /// Tolerant like `CIQueueSettings`: a damaged block reads as "acts
    /// nowhere", and must not fail the whole config decode.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(actingRepos: (try? c.decodeIfPresent([String].self, forKey: .actingRepos)) ?? [])
    }

    enum CodingKeys: String, CodingKey { case actingRepos }
}
