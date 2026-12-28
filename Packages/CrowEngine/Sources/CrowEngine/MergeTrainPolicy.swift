import CrowCore
import Foundation

// The merge train's rules (crow#1978, ADR 0047). Pure: what GitHub says about
// a PR in, what it needs next out. `MergeTrain` does the reading, remembers
// whose turn it is, and either takes the step or, in shadow, only logs it.
//
// - One train per repo. Its cars are the repo's Ship PRs, approved ones first.
// - Where the base requires up-to-date branches, one car at a time has the
//   turn: only it is updated, given `ci:full` and tested. Elsewhere there is
//   no turn, because no merge makes another PR's suite worthless.
// - A merge needs the whole merge gate (`MergeGate`), on the head it checked.
// - The operator's Merge PR puts a car at the front (crow#1983).

public enum MergeTrainState: String, Sendable, Codable, CaseIterable {
    /// On the train, waiting for a person or its agent: a draft, no review yet.
    case queued
    /// Nothing but the cars ahead keeps it from going.
    case ready
    /// Its turn: being brought up to date, or about to get `ci:full`.
    case updating
    /// Its suite is running.
    case testing
    /// The merge gate passes.
    case merging
    case merged
    /// See ``MergeTrainStop``.
    case needsYou = "needs_you"
}

/// What a car that needs somebody is stopped by. Its agent fixes the first two.
public enum MergeTrainStop: String, Sendable, Codable {
    case conflict
    case redChecks = "red_checks"
    case staleApproval = "stale_approval"
}

/// Everything the train ever does to a PR.
public enum MergeTrainStep: String, Sendable, Codable, CaseIterable {
    case update
    case addLabel = "add_ci_full"
    /// The suite skipped on this head, because a push raced the label.
    case relabel = "relabel_ci_full"
    /// Take `ci:full` off a car that doesn't have the turn.
    case removeLabel = "remove_ci_full"
    case merge
}

/// What one car needs, at one moment.
public struct MergeTrainNeed: Sendable, Equatable {
    /// Whether the car, if it has the turn, is getting anywhere.
    public enum Progress: Sendable, Equatable {
        /// A step is due, or a suite is running.
        case moving
        /// It waits on something that may pass: a review, GitHub's answer.
        case stuck
        /// Only a push can help, so it gives up its turn at once.
        case stopped
    }

    public var state: MergeTrainState
    public var stop: MergeTrainStop?
    public var step: MergeTrainStep?
    /// Why it isn't merged yet, in words.
    public var reasons: [String]
    public var progress: Progress

    public init(
        _ state: MergeTrainState, stop: MergeTrainStop? = nil, step: MergeTrainStep? = nil,
        reasons: [String] = [], progress: Progress = .moving
    ) {
        self.state = state
        self.stop = stop
        self.step = step
        self.reasons = reasons
        self.progress = progress
    }
}

public enum MergeTrainPolicy {
    public struct Timing: Sendable, Equatable {
        /// How long a new head's own run may take to start before `ci:full`
        /// is added anyway. Labeled earlier, that run could count as the
        /// suite and skip.
        public var runStart: TimeInterval = 90
        /// How long a finished run that skipped is given before it is relabeled.
        public var skipGrace: TimeInterval = 120
        /// How long a stuck car keeps its turn while another could go. A
        /// running suite doesn't count: it is paid for.
        public var patience: TimeInterval = 600
        /// The same, once its suite passed and only a review is missing: long
        /// enough for a second review, because the next merge would make the
        /// suite worthless.
        public var paidPatience: TimeInterval = 1800
        /// How long the train waits for a suite that isn't its own, on another
        /// person's Crow or by hand.
        public var yield: TimeInterval = 2700
        /// How long a passed suite that isn't its own counts as about to merge.
        public var foreignMerge: TimeInterval = 900
        /// GitHub's reads can lag a write, so a step isn't taken again on the
        /// same head within this.
        public var settle: TimeInterval = 120
        /// Tries at one step on one head. A failure that passes by itself
        /// (``AutoMergeController/isPassingFailure(_:)``) isn't one.
        public var attempts = 3
        /// How long after a failure of either kind the step is tried again.
        public var retry: TimeInterval = 60

        public init() {}
    }

    /// The car with the turn, as the rules need it.
    public struct Turn: Sendable, Equatable {
        /// Commits its head is behind the base; nil when that wasn't read.
        public var behind: Int?
        /// When the train first saw this head.
        public var headSince: Date
        /// The workflows that hold the `CI Gate` job.
        public var gatedWorkflows: [String]
        /// Its state at the last pass, kept while GitHub can't say.
        public var last: MergeTrainState

        public init(
            behind: Int? = 0, headSince: Date, gatedWorkflows: [String] = [], last: MergeTrainState = .ready
        ) {
            self.behind = behind
            self.headSince = headSince
            self.gatedWorkflows = gatedWorkflows
            self.last = last
        }
    }

    /// What `pr` needs next.
    ///
    /// - Parameters:
    ///   - strict: its base requires up-to-date branches.
    ///   - gated: its repo runs the suite only with `ci:full`.
    ///   - turn: nil for a car on a strict base that waits behind another.
    ///     Every car on a base that isn't strict has one.
    ///   - last: the state at the last pass of a car without a turn.
    public static func need(
        _ pr: CIQueuePR, strict: Bool, gated: Bool, turn: Turn?, last: MergeTrainState? = nil, now: Date,
        timing: Timing = Timing()
    ) -> MergeTrainNeed {
        if pr.mergeable == "CONFLICTING" {
            return MergeTrainNeed(
                .needsYou, stop: .conflict, reasons: ["it conflicts with \(pr.base)"], progress: .stopped)
        }
        if pr.draft { return MergeTrainNeed(.queued, reasons: ["it is a draft"], progress: .stopped) }

        let labeled = gated && pr.labelConfirmed
        let run = labeled ? pr.run : nil
        // A red suite, or without a gated one a red check. Without `ci:full`
        // the gate is red by design, so it says nothing.
        if run?.state == .failure || (!gated || run?.state == .success) && ["FAILURE", "ERROR"].contains(pr.checksState) {
            let names = run?.failedChecks ?? []
            return MergeTrainNeed(
                .needsYou, stop: .redChecks,
                reasons: ["its checks failed" + (names.isEmpty ? "" : " (\(names.joined(separator: ", ")))")],
                progress: .stopped)
        }

        let suiteOn = run?.state == .running || run?.state == .pending
        let review = pr.reviewReasons
        if !review.isEmpty {
            let stale = isStaleApproval(pr)
            return MergeTrainNeed(
                stale ? .needsYou : .queued, stop: stale ? .staleApproval : nil,
                reasons: stale ? ["its approval is for an earlier commit"] : review,
                progress: turn != nil && suiteOn ? .moving : .stuck)
        }
        if isUnknown(pr) {
            return MergeTrainNeed(
                turn?.last ?? waiting(last), reasons: ["GitHub hasn't worked out yet whether it can merge"], progress: .stuck)
        }

        guard let turn else {
            // Passed, up to date, and still refused: a turn wouldn't help it.
            if run?.state == .success, pr.mergeState == "BLOCKED" {
                return MergeTrainNeed(.queued, reasons: gateReasons(pr), progress: .stuck)
            }
            return MergeTrainNeed(.ready)
        }

        if strict {
            guard let behind = turn.behind else {
                return MergeTrainNeed(
                    turn.last, reasons: ["GitHub couldn't compare it with \(pr.base)"], progress: .stuck)
            }
            if behind > 0 {
                return MergeTrainNeed(
                    .updating, step: .update,
                    reasons: ["it is \(behind) commit\(behind == 1 ? "" : "s") behind \(pr.base)"])
            }
        }
        if gated {
            guard labeled else {
                guard CIQueuePolicy.headRunStarted(pr, gated: turn.gatedWorkflows)
                        || now.timeIntervalSince(turn.headSince) >= timing.runStart else {
                    return MergeTrainNeed(.updating, reasons: ["its head's own run hasn't started yet"])
                }
                return MergeTrainNeed(.testing, step: .addLabel, reasons: ["it needs its full suite"])
            }
            switch run?.state {
            case .success: break
            case .skipped where run?.completedAt.map({ now.timeIntervalSince($0) >= timing.skipGrace }) ?? false:
                return MergeTrainNeed(.testing, step: .relabel, reasons: ["its suite didn't run on this commit"])
            default: return MergeTrainNeed(.testing, reasons: ["its full suite is running"])
            }
        }
        if pr.checksState == "PENDING" || pr.checksState == "EXPECTED" {
            return MergeTrainNeed(.testing, reasons: ["its checks are running"])
        }
        let refused = gateReasons(pr)
        guard refused.isEmpty else { return MergeTrainNeed(.ready, reasons: refused, progress: .stuck) }
        return MergeTrainNeed(.merging, step: .merge)
    }

    /// The state of a car without a turn, from its last one: what it had with
    /// the turn went with it.
    private static func waiting(_ last: MergeTrainState?) -> MergeTrainState {
        switch last {
        case .updating, .testing, .merging: return .ready
        default: return last ?? .queued
        }
    }

    /// The merge gate, whole, as a Ship PR. One the operator pressed Merge PR
    /// for needs no `crow:merge`: the click is the ask.
    public static func gate(_ pr: CIQueuePR) -> MergeGateVerdict {
        MergeGate.evaluate(pr.gateFacts, rules: pr.gate, requireMergeLabel: !pr.mergeAsked, setting: .ship)
    }

    static func gateReasons(_ pr: CIQueuePR) -> [String] {
        gate(pr).reasons.map { $0.sentence(pr.gateFacts) }
    }

    /// An approval was given, and not on this head. A repo that dismisses
    /// stale approvals shows it as a dismissed review.
    static func isStaleApproval(_ pr: CIQueuePR) -> Bool {
        if pr.review == "CHANGES_REQUESTED" { return false }
        return MergeGate.reviewReasons(pr.gateFacts, rules: pr.gate).contains(.approvalStale)
            || pr.latestReviewStates.contains("DISMISSED") && !pr.latestReviewStates.contains("APPROVED")
    }

    static func isUnknown(_ pr: CIQueuePR) -> Bool {
        (pr.mergeable ?? "UNKNOWN") == "UNKNOWN" || (pr.mergeState ?? "UNKNOWN") == "UNKNOWN"
    }

    /// Approved cars first, and among them the oldest.
    public static func inOrder(_ a: CIQueuePR, _ b: CIQueuePR) -> Bool {
        let (x, y) = (a.reviewReasons.isEmpty, b.reviewReasons.isEmpty)
        if x != y { return x }
        return (a.createdAt ?? .distantPast, a.number) < (b.createdAt ?? .distantPast, b.number)
    }

    /// Whether a suite is running or passed on `pr`'s head that its merge
    /// would use, or it can merge as it is. Passing it over would waste that.
    static func isPaidFor(_ pr: CIQueuePR, gated: Bool) -> Bool {
        gate(pr).pass || gated && pr.labelConfirmed && pr.mergeState != "BEHIND"
            && [.pending, .running, .success].contains(pr.run?.state)
    }

    /// Who gets the turn, of the cars on a strict base: first one that can
    /// merge as it is, then one whose suite is already under way or passed on
    /// this head, then the ones the operator put at the front, then the first
    /// in order. Nil when none could use it.
    ///
    /// - Parameter asked: the cars at the front, the first one first.
    public static func next(
        _ cars: [CIQueuePR], gated: Bool, asked: [Int] = [], now: Date, timing: Timing = Timing()
    ) -> CIQueuePR? {
        func rank(_ pr: CIQueuePR, _ offset: Int) -> (Int, Int, Int) {
            let front = asked.firstIndex(of: pr.number)
            let group = gate(pr).pass ? 0 : isPaidFor(pr, gated: gated) ? 1 : front != nil ? 2 : 3
            return (group, front ?? .max, offset)
        }
        return cars.sorted(by: inOrder)
            .filter { need($0, strict: true, gated: gated, turn: nil, now: now, timing: timing).state == .ready }
            .enumerated().min { rank($0.element, $0.offset) < rank($1.element, $1.offset) }?.element
    }

    /// Whether a PR outside the train is about to merge: starting a suite
    /// beside it would waste one of the two.
    public static func isUnderWay(_ pr: CIQueuePR, now: Date, timing: Timing = Timing()) -> Bool {
        guard pr.isOpen, pr.labelConfirmed, let run = pr.run else { return false }
        switch run.state {
        case .pending, .running: return true
        case .success:
            return pr.mergeState != "BEHIND"
                && run.completedAt.map { now.timeIntervalSince($0) < timing.foreignMerge } ?? false
        case .failure, .skipped: return false
        }
    }
}
