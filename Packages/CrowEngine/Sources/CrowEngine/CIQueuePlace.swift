import Foundation

/// Where an unlabeled PR stands with whatever decides when it gets `ci:full`,
/// for the CI chip on its session (crow#2007). The merge train (crow#1978)
/// fills it in, or the CI queue controller while that is on.
public struct CIQueuePlace: Equatable, Sendable {
    public enum Phase: String, Sendable {
        /// Not its turn, or something holds it back.
        case waiting
        /// The queue picks it next.
        case next
        /// Picked: being updated from its base, or waiting for its run.
        case updating
    }

    public var phase: Phase
    /// Why, in words for a tooltip: "not approved yet", "held by the operator".
    public var reasons: [String]
    /// Its place on the merge train; nil from the CI queue.
    public var train: Train?

    public struct Train: Equatable, Sendable {
        /// From 1.
        public var place: Int
        public var of: Int
        public var state: MergeTrainState
        public var stop: MergeTrainStop?
        /// The train only plans.
        public var shadow: Bool

        public init(place: Int, of: Int, state: MergeTrainState, stop: MergeTrainStop? = nil, shadow: Bool) {
            self.place = place
            self.of = of
            self.state = state
            self.stop = stop
            self.shadow = shadow
        }
    }

    public init(phase: Phase, reasons: [String] = [], train: Train? = nil) {
        self.phase = phase
        self.reasons = reasons
        self.train = train
    }
}

extension CIQueueController {
    /// `number`'s place in `repo`'s queue as the last pass left it. Nil when
    /// the queue hasn't read the repo or doesn't have the PR (one the operator
    /// lets run included). Memory only: it reads neither GitHub nor the disk,
    /// so it doesn't check the queue's on/off switch either. The caller does.
    public func place(repo: String, number: Int) -> CIQueuePlace? {
        guard let rt = runtimes[repo.lowercased()], let state = rt.state else { return nil }
        // The queue labeled it, but the board hasn't read the label yet.
        if rt.labeled == number || state.holder?.number == number {
            return CIQueuePlace(phase: .updating, reasons: ["ci:full was just added"])
        }
        if let advancing = rt.advancing, advancing.pr == number {
            return CIQueuePlace(phase: .updating, reasons: [advancing.phase == .updating
                ? "updating it from its base" : "waiting for its head's own run to start"])
        }
        if let item = state.manualMerge.first(where: { $0.number == number }) {
            // On Hold it isn't waiting for anything: the queue leaves it alone.
            if item.session.mergeSetting == .hold { return nil }
            return CIQueuePlace(phase: .waiting, reasons: item.reasons.map {
                item.session.mergeSetting == .ask && $0 == CIQueuePolicy.noMergeLabelReason ? "set to Ask me" : $0
            })
        }
        guard let item = state.queue.first(where: { $0.number == number }) else { return nil }

        // What keeps the whole queue still, then what keeps this PR back.
        var reasons: [String] = []
        if rt.stopped { reasons.append("the queue is stopped for this repo") }
        if let asked = rt.decisions.values.first(where: { $0.kind == .labelRemoved }) {
            reasons.append("the queue waits for you to say what to do about ci:full removed from #\(asked.pr)")
        }
        if !state.unreadable.isEmpty {
            reasons.append("the queue could not read "
                + state.unreadable.map { "#\($0.tracked.number)" }.joined(separator: ", "))
        }
        reasons += item.reasons
        guard reasons.isEmpty else { return CIQueuePlace(phase: .waiting, reasons: reasons) }

        let running = rt.labeled ?? state.holder?.number ?? rt.advancing?.pr
        let line = state.queue.filter { $0.ready && $0.number != running }.map(\.number)
        guard let index = line.firstIndex(of: number), index > 0 else {
            return CIQueuePlace(phase: .next, reasons: running.map { ["after #\($0)"] } ?? [])
        }
        let ahead = index + (running == nil ? 0 : 1)
        return CIQueuePlace(phase: .waiting, reasons: ["\(ahead) PR\(ahead == 1 ? "" : "s") ahead of it in the queue"])
    }
}
