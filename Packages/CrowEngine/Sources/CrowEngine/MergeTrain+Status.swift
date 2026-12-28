import CrowCore
import CrowIPC
import Foundation

extension MergeTrain {
    /// What keeps `car` from being merged right now, in words: its own
    /// reasons, or the cars it waits behind.
    private func reasons(_ car: Car, in repo: Repo) -> [String] {
        guard car.need.state == .ready, car.need.reasons.isEmpty, car.strict, !car.hasTurn else { return car.need.reasons }
        // A car that needs somebody is passed over, so it isn't waited for.
        let ahead = repo.cars.prefix { $0.pr.number != car.pr.number }
            .filter { $0.strict && ($0.hasTurn || $0.need.state == .ready) }.count
        return ahead == 0 ? ["it is next"] : ["\(ahead) PR\(ahead == 1 ? "" : "s") ahead of it"]
    }

    /// Where a PR stands, for the CI chip on its session (crow#2007). Memory
    /// only. Nil when the train is off or doesn't have it.
    public func place(repo: String, number: Int) -> CIQueuePlace? {
        guard let state = repos[repo.lowercased()], let car = state.cars.first(where: { $0.pr.number == number })
        else { return nil }
        let phase: CIQueuePlace.Phase
        switch car.need.state {
        case .updating, .testing, .merging: phase = .updating
        case .ready where car.hasTurn: phase = .next
        default: phase = .waiting
        }
        return CIQueuePlace(
            phase: phase, reasons: reasons(car, in: state),
            train: .init(place: car.place, of: state.cars.count, state: car.need.state, stop: car.need.stop,
                         shadow: !state.acts))
    }

    /// The operator's word for the car's place, and why it isn't merged yet:
    /// what the rest of crowd says where it leaves a PR to the train.
    func waitingFor(repo: String, number: Int) -> String {
        guard let place = place(repo: repo, number: number), let train = place.train else {
            if let error = repos[repo.lowercased()]?.unreadable[number] {
                return "The merge train couldn't read it from GitHub, and tries again: \(error)"
            }
            return "The merge train has it"
        }
        let why = place.reasons.joined(separator: "; ")
        return "Merge train, place \(train.place) of \(train.of)" + (why.isEmpty ? "" : ": \(why)")
    }

    /// `get-merge-train` / `crow merge-train status`.
    public func statusJSON(repo filter: String? = nil) -> JSONValue {
        let filter = filter?.lowercased()
        let acting = actingRepos
        return .object([
            // It acts somewhere, or the trial has it plan.
            "enabled": .bool(enabledProvider() || !acting.isEmpty),
            "shadow": .bool(acting.isEmpty),
            "acting_repos": .array(acting.map { .string($0) }),
            "repos": .array(repos.keys.sorted().filter { filter == nil || filter == $0 }.compactMap { name in
                repos[name].map { json(name, $0) }
            }),
        ])
    }

    private func json(_ name: String, _ repo: Repo) -> JSONValue {
        let rows = log.rows.filter { $0.repo == name }
        let since = io.now().addingTimeInterval(-86_400)
        return .object([
            "repo": .string(name),
            "acting": .bool(acts(in: name)),
            "checked_at": .string(CIQueueController.iso(repo.checkedAt)),
            "uses_ci_full": .bool(repo.gated),
            "turn": repo.cars.first(where: \.hasTurn).map { .int($0.pr.number) } ?? .null,
            "cars": .array(repo.cars.map { car in
                .object([
                    "place": .int(car.place),
                    "number": .int(car.pr.number),
                    "title": .string(car.pr.title),
                    "url": .string(car.pr.url),
                    "head": .string(car.pr.head),
                    "state": .string(car.need.state.rawValue),
                    "stop": car.need.stop.map { .string($0.rawValue) } ?? .null,
                    "has_turn": .bool(car.hasTurn),
                    "takes_turns": .bool(car.strict),
                    "next_step": car.need.step.map { .string($0.rawValue) } ?? .null,
                    "reasons": .array(reasons(car, in: repo).map { .string($0) }),
                    "session": .object([
                        "id": .string(car.session.id.uuidString), "name": .string(car.session.name),
                    ]),
                ])
            }),
            "merged": .array(rows.filter { $0.kind == .merged && $0.at >= since }.reversed().map {
                .object([
                    "number": .int($0.pr), "url": .string("https://github.com/\(name)/pull/\($0.pr)"),
                    "state": .string(MergeTrainState.merged.rawValue), "merged_at": .string(CIQueueController.iso($0.at)),
                ])
            }),
            "unreadable": .array(repo.unreadable.sorted { $0.key < $1.key }.map {
                .object(["number": .int($0.key), "error": .string($0.value)])
            }),
            "log": .array(rows.suffix(20).reversed().map(\.json)),
        ])
    }

    /// `get-merge-train-comparison` / `crow merge-train compare`: the plan beside
    /// what happened, over the last `days`.
    public func comparisonJSON(repo: String?, days: Int) -> JSONValue {
        let since = io.now().addingTimeInterval(TimeInterval(-86_400 * days))
        return .object([
            "enabled": .bool(enabledProvider() || !actingRepos.isEmpty),
            "shadow": .bool(actingRepos.isEmpty),
            "acting_repos": .array(actingRepos.map { .string($0) }),
            "since": .string(CIQueueController.iso(since)),
            "repos": .array(MergeTrainComparison.all(log.rows, repo: repo?.lowercased(), since: since).map(\.json)),
        ])
    }
}
