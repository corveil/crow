import CrowCore
import Foundation

/// Which other releases a release has to let finish first (crow#2019, ADR
/// 0046): those of its repo, and those of every repo whose recipe names the
/// same lane, which is one production system.
///
/// Read from the records each time, never kept, so it holds after a restart.
/// Each release is looked at once, however many ask: most are over, and hold
/// nothing.
/// Two approvals at one moment are taken one after the other, in the store's
/// lock: the second sees the first. What can't be read holds, too.
struct ReleaseLane {
    struct Lock: Equatable {
        /// The release that is waited for.
        var id: String
        var why: String
        var words: String { "Waits for \(id): \(why)" }
    }

    /// A release that holds its lanes, oldest first.
    private struct Holder {
        var repo: String
        var lanes: Set<String>
        var lock: Lock
    }

    private let holders: [Holder]
    private let recipes: [String: ReleaseRecipeHistory]
    private let unreadableRecords: [String]
    private let unreadableRecipes: Set<String>

    /// - Parameter read: the store's records, when they were read already.
    init(
        _ store: ReleaseStore.Transaction, read: (records: [ReleaseRecord], unreadable: [ReleaseStore.Unreadable])? = nil, now: Date
    ) {
        let (records, badRecords) = read ?? store.records()
        let (recipes, badRecipes) = store.recipes()
        let byRepo = Dictionary(recipes.map { ($0.repo, $0) }, uniquingKeysWith: { first, _ in first })
        self.recipes = byRepo
        let latest = Latest(records)
        holders = records.reversed().compactMap { record in
            record.occupies(at: now, overtaken: record.replaced != nil || latest.isAfter(record)).map {
                Holder(repo: record.repo, lanes: Self.lanes(of: record, byRepo[record.repo]), lock: Lock(id: record.id, why: $0))
            }
        }
        unreadableRecords = badRecords.map(\.name)
        unreadableRecipes = Set(badRecipes.map(\.name))
    }

    /// The last release tagged of each series: whether a later one was tagged
    /// than some release, without comparing it with each.
    private struct Latest {
        private struct Series: Hashable {
            var repo: String
            var prefix: Substring
            init(_ record: ReleaseRecord) { (repo, prefix) = (record.repo, ReleaseID.series(of: record.version)) }
        }
        private var tagged: [Series: ReleaseRecord] = [:]
        private var created: [Series: ReleaseRecord] = [:]

        init(_ records: [ReleaseRecord]) {
            for record in records where record.isTagged {
                let series = Series(record)
                if tagged[series].map({ $0.isOvertaken(by: record) }) ?? true { tagged[series] = record }
                if created[series].map({ $0.createdAt < record.createdAt }) ?? true { created[series] = record }
            }
        }

        func isAfter(_ record: ReleaseRecord) -> Bool {
            (record.isTagged ? tagged : created)[Series(record)].map { record.isOvertaken(by: $0) } ?? false
        }
    }

    /// Whether other releases wait for this one.
    func isHeld(by id: String) -> Bool { holders.contains { $0.lock.id == id } }

    /// The other repos whose recipe names this repo's lane.
    func sharing(with repo: String) -> [String] {
        guard let lane = recipes[repo]?.current?.recipe.lane else { return [] }
        return recipes.values.filter { $0.repo != repo && $0.current?.recipe.lane == lane }.map(\.repo).sorted()
    }

    /// The lanes a release may deploy to: each one its repo's recipe named since
    /// it was planned. A run that goes on, or is run again, deploys where the
    /// workflow at its tag says, so a recipe that changes later frees nothing.
    private static func lanes(of record: ReleaseRecord, _ history: ReleaseRecipeHistory?) -> Set<String> {
        guard let history else { return [] }
        return Set(history.versions.filter { $0.version >= record.recipeVersion ?? 0 }.compactMap(\.recipe.lane))
    }

    /// What `record` waits for, oldest first. Empty: the lane is free.
    func locks(for record: ReleaseRecord) -> [Lock] {
        let history = recipes[record.repo]
        // A new tag goes where the recipe says now. One that was tagged is run
        // again, or rolled back, where it went.
        let mine = record.isTagged ? Self.lanes(of: record, history) : Set([history?.current?.recipe.lane].compactMap { $0 })
        // Where it goes isn't known, so it waits for all.
        let isLost = unreadableRecipes.contains(record.repo)
        func shares(_ repo: String, _ lanes: Set<String>) -> Bool {
            isLost || repo == record.repo || !lanes.isDisjoint(with: mine) || (!mine.isEmpty && unreadableRecipes.contains(repo))
        }
        var locks = holders.filter { $0.lock.id != record.id && shares($0.repo, $0.lanes) }.map(\.lock)
        for name in unreadableRecords {
            let repo = name.split(separator: "@").first.map(String.init) ?? name
            if shares(repo, Set((recipes[repo]?.versions ?? []).compactMap(\.recipe.lane))) {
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
        let choice = choice(at: now)
        let next = choice == .rollback ? "and it is to be rolled back" : "and you haven't chosen how to go on"
        switch stage(at: now) {
        case .planned, .out, .rolledBack: return nil
        case .tagging: return "it is being tagged"
        case .tagGone:
            return overtaken || stopped != nil ? nil : "its tag was pushed and isn't on GitHub any more. See that nothing deploys, then stop it"
        case .unread:
            return isClosed ? nil : "GitHub can't be read, so whether it is deploying isn't known"
        case .deploying:
            if openRollback != nil { return "it is being rolled back" }
            if isRerunning(at: now) { return "its failed jobs are being run again" }
            return watch?.state == .cantTell ? "Crow can't tell whether it is still deploying" : "it is deploying"
        case .failed:
            return overtaken || isClosed || choice == .nextVersion ? nil : "it failed, \(next)"
        case .halfRolledBack:
            return overtaken || isClosed || choice == .nextVersion
                ? nil : (lastRollback == .failed ? "rolling it back failed" : "how far its roll-back got isn't known") + ", \(next)"
        case .unclear:
            return overtaken || isClosed ? nil : "Crow can't tell yet how it went. Wait, or close it"
        }
    }
}
