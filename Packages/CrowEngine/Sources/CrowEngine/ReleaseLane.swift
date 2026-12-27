import CrowCore
import Foundation

/// Which other releases a release has to let finish first (crow#2019, ADR
/// 0046): those of its repo, and those of every repo whose recipe names the
/// same lane, which is one production system.
///
/// Read from the records each time, never kept, so it holds after a restart.
/// Two approvals at one moment are taken one after the other, in the store's
/// lock: the second sees the first. What can't be read holds, too.
struct ReleaseLane {
    struct Lock: Equatable {
        /// The release that is waited for.
        var id: String
        var why: String
        var words: String { "Waits for \(id): \(why)" }
    }

    private let records: [ReleaseRecord]
    private let recipes: [String: ReleaseRecipeHistory]
    private let unreadableRecords: [String]
    private let unreadableRecipes: Set<String>
    private let now: Date

    init(_ store: ReleaseStore.Transaction, now: Date) {
        let (records, badRecords) = store.records()
        let (recipes, badRecipes) = store.recipes()
        self.records = records
        self.recipes = Dictionary(recipes.map { ($0.repo, $0) }, uniquingKeysWith: { first, _ in first })
        unreadableRecords = badRecords.map(\.name)
        unreadableRecipes = Set(badRecipes.map(\.name))
        self.now = now
    }

    /// The other repos whose recipe names this repo's lane.
    func sharing(with repo: String) -> [String] {
        guard let lane = recipes[repo]?.current?.recipe.lane else { return [] }
        return recipes.values.filter { $0.repo != repo && $0.current?.recipe.lane == lane }.map(\.repo).sorted()
    }

    /// The lanes a release may be deploying to: by its repo's recipe now, and
    /// by the versions it was planned, approved and followed with. A recipe
    /// that changes during a deploy frees nothing.
    private func lanes(of record: ReleaseRecord) -> Set<String> {
        guard let history = recipes[record.repo] else { return [] }
        let versions = [record.recipeVersion, record.watch?.recipeVersion] + record.approvals.map(\.recipeVersion)
        return Set(([history.current] + versions.map { $0.flatMap(history.version) }).compactMap { $0?.recipe.lane })
    }

    /// What `record` waits for, oldest first. Empty: the lane is free.
    func locks(for record: ReleaseRecord) -> [Lock] {
        let mine = Set([recipes[record.repo]?.current?.recipe.lane].compactMap { $0 })
        func shares(_ repo: String, _ lanes: Set<String>) -> Bool {
            repo == record.repo || !lanes.isDisjoint(with: mine) || (!mine.isEmpty && unreadableRecipes.contains(repo))
        }
        var locks: [Lock] = []
        for other in records.reversed() where other.id != record.id && shares(other.repo, lanes(of: other)) {
            let later = records.contains { $0.isInSeries(with: other) && $0.id != other.id && other.isOvertaken(by: $0) }
            if let why = other.occupies(at: now, overtaken: later) { locks.append(Lock(id: other.id, why: why)) }
        }
        for name in unreadableRecords {
            let repo = name.split(separator: "@").first.map(String.init) ?? name
            if shares(repo, Set([recipes[repo]?.current?.recipe.lane].compactMap { $0 })) {
                locks.append(Lock(id: name, why: "its record can't be read, so whether it is deploying isn't known"))
            }
        }
        return locks
    }
}

extension ReleaseRecord {
    /// Why no other release may be deployed beside this one now; nil when one may.
    /// - Parameter overtaken: a later version of it was tagged. That one is
    ///   what counts then, but for a deploy that still goes on.
    fileprivate func occupies(at now: Date, overtaken: Bool) -> String? {
        switch stage(at: now) {
        case .planned, .out, .rolledBack: return nil
        case .tagging: return "it is being tagged"
        case .deploying:
            if openRollback != nil { return "it is being rolled back" }
            if isRerunning(at: now) { return "its failed jobs are being run again" }
            return watch?.state == .cantTell ? "Crow can't tell whether it is still deploying" : "it is deploying"
        case .failed:
            return overtaken || closed != nil || choice(at: now) == .nextVersion ? nil : "it failed, and you haven't chosen how to go on"
        case .unclear:
            return overtaken || closed != nil ? nil : "Crow can't tell yet how it went. Wait, or close it"
        }
    }
}
