import CrowCore
import CrowIPC
import Foundation

/// The merge train's log (crow#1978): each step the train planned, beside each
/// thing that happened to the PR. One JSON row a line, in one file beside
/// crowd's store, kept for ``keptFor``. ``MergeTrainComparison`` sets the two
/// side by side.
public final class MergeTrainLog: @unchecked Sendable {
    public struct Row: Codable, Equatable, Sendable {
        public enum Side: String, Codable, Sendable {
            case planned, happened
        }

        public enum Kind: String, Codable, Sendable {
            // Planned: the train's own steps.
            case update
            case addLabel = "add_ci_full"
            case relabel = "relabel_ci_full"
            case removeLabel = "remove_ci_full"
            case merge
            /// The train counts on a full suite for this head.
            case suite
            /// The car got the turn, or lost it.
            case turn
            case steppedAside = "stepped_aside"
            /// The merge gate passed, and refused on the read right before the
            /// merge. Not counted as a planned merge.
            case mergeRefused = "merge_refused"
            // Happened: read off GitHub.
            case newHead = "new_head"
            case labelAdded = "ci_full_added"
            case labelRemoved = "ci_full_removed"
            case suiteStarted = "suite_started"
            /// The one that had started skipped its jobs, so it was none.
            case suiteSkipped = "suite_skipped"
            case suitePassed = "suite_passed"
            case suiteFailed = "suite_failed"
            case merged
            case closed
            /// It is no longer a Ship PR of a live session.
            case left
            /// It is on the train again after `left` or `closed`.
            case returned
        }

        public var at: Date
        public var repo: String
        public var pr: Int
        public var side: Side
        public var kind: Kind
        public var head: String?
        /// Why, or who, in words.
        public var detail: String?
        /// A planned suite the train would not have needed: another car merged
        /// out of turn and put this one behind.
        public var forced: Bool?

        public init(
            at: Date, repo: String, pr: Int, side: Side, kind: Kind, head: String? = nil, detail: String? = nil,
            forced: Bool? = nil
        ) {
            self.at = at
            self.repo = repo
            self.pr = pr
            self.side = side
            self.kind = kind
            self.head = head
            self.detail = detail
            self.forced = forced
        }

        public var json: JSONValue {
            .object([
                "at": .string(CIQueueController.iso(at)),
                "pr": .int(pr),
                "side": .string(side.rawValue),
                "what": .string(kind.rawValue),
                "head": head.map { .string($0) } ?? .null,
                "detail": detail.map { .string($0) } ?? .null,
                "forced": .bool(forced ?? false),
            ])
        }
    }

    public static let fileName = "merge-train-log.jsonl"
    public static let keptFor: TimeInterval = 14 * 86_400

    private let url: URL
    private let lock = NSLock()
    /// Writes leave the main actor (ADR 0017), in order.
    private let writer = DispatchQueue(label: "crow.merge-train-log", qos: .utility)
    private var kept: [Row]

    /// Reads what is there, and drops what is past ``keptFor`` or damaged.
    public init(directory: URL, now: Date = Date()) {
        url = directory.appendingPathComponent(Self.fileName)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let lines = ((try? Data(contentsOf: url)) ?? Data()).split(separator: UInt8(ascii: "\n"))
        let oldest = now.addingTimeInterval(-Self.keptFor)
        kept = lines.compactMap { try? decoder.decode(Row.self, from: Data($0)) }.filter { $0.at >= oldest }
        guard kept.count != lines.count else { return }
        let (rows, url) = (kept, url)
        writer.async { try? Self.lines(rows).write(to: url, options: .atomic) }
    }

    /// Oldest first, as they were written.
    public var rows: [Row] {
        lock.lock()
        defer { lock.unlock() }
        return kept
    }

    /// The repos with a row from `since` on.
    func repos(since: Date) -> Set<String> {
        rows.reduce(into: []) { repos, row in if row.at >= since { repos.insert(row.repo) } }
    }

    func append(_ row: Row) {
        lock.lock()
        kept.append(row)
        // A daemon can run for weeks. Disk is trimmed at the next start.
        let oldest = row.at.addingTimeInterval(-Self.keptFor)
        if let first = kept.first, first.at < oldest { kept.removeAll { $0.at < oldest } }
        lock.unlock()
        let url = url
        writer.async {
            let data = Self.lines([row])
            let fm = FileManager.default
            guard fm.fileExists(atPath: url.path), let handle = try? FileHandle(forWritingTo: url) else {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
                return
            }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    /// Waits for the writes so far.
    func flush() { writer.sync {} }

    private static func lines(_ rows: [Row]) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return rows.reduce(into: Data()) { data, row in
            guard let line = try? encoder.encode(row) else { return }
            data.append(line)
            data.append(UInt8(ascii: "\n"))
        }
    }
}

/// The plan beside what happened, for one repo (`crow merge-train compare`).
/// Pure: log rows in.
public struct MergeTrainComparison: Sendable, Equatable {
    public enum Outcome: String, Sendable {
        /// It merged after the train planned to merge that head.
        case asPlanned = "merged_as_planned"
        /// It merged while the train was testing that head, or waiting for
        /// something else after that.
        case early = "merged_before_the_plan"
        /// It merged before the train got to it, or to its last commit.
        case outOfTurn = "merged_out_of_turn"
        case open
        case closed
        case left
    }

    public struct PR: Sendable, Equatable {
        public var number: Int
        public var outcome: Outcome
        /// Suites the train would have run: those another car's merge out of
        /// turn forced aren't in it.
        public var plannedSuites: Int
        public var forcedSuites: Int
        public var suites: Int
        public var plannedMergeAt: Date?
        public var mergedAt: Date?
        public var rows: [MergeTrainLog.Row]
    }

    public var repo: String
    public var prs: [PR]
    public var refusedMerges: Int

    /// The PRs that merged on a head the train had taken up: the ones both
    /// sides have numbers for.
    public var compared: [PR] { prs.filter { $0.outcome == .asPlanned || $0.outcome == .early } }
    public var merged: [PR] { prs.filter { $0.mergedAt != nil } }

    private func perPR(_ value: (PR) -> Int) -> Double? {
        let prs = compared
        return prs.isEmpty ? nil : Double(prs.reduce(0) { $0 + value($1) }) / Double(prs.count)
    }

    public var plannedSuitesPerPR: Double? { perPR(\.plannedSuites) }
    public var suitesPerPR: Double? { perPR(\.suites) }

    /// One per repo in `rows`, by name. `since` picks PRs that anything
    /// happened to from then on, and keeps all their rows, so no PR is judged
    /// on half its story.
    public static func all(_ rows: [MergeTrainLog.Row], repo: String? = nil, since: Date) -> [MergeTrainComparison] {
        Dictionary(grouping: rows.filter { repo == nil || $0.repo == repo }, by: \.repo)
            .map { repo, rows in
                let prs = Dictionary(grouping: rows, by: \.pr)
                    .filter { $0.value.contains { $0.at >= since } }
                    .map { pr($0.key, $0.value) }
                    .sorted { $0.number < $1.number }
                let shown = Set(prs.map(\.number))
                return MergeTrainComparison(
                    repo: repo, prs: prs,
                    refusedMerges: rows.count { $0.kind == .mergeRefused && shown.contains($0.pr) })
            }
            .filter { !$0.prs.isEmpty }
            .sorted { $0.repo < $1.repo }
    }

    private static func pr(_ number: Int, _ rows: [MergeTrainLog.Row]) -> PR {
        // One suite per head and per run, however often a PR that left and
        // came back, or a train that lost its memory, wrote it down.
        var heads = Set<String?>()
        let suites = rows.filter { $0.kind == .suite && heads.insert($0.head).inserted }
        var runs: [Date] = []
        for row in rows {
            if row.kind == .suiteStarted, !runs.contains(row.at) { runs.append(row.at) }
            if row.kind == .suiteSkipped { _ = runs.popLast() }
        }
        let merged = rows.last { $0.kind == .merged }
        // A plan for another commit isn't a plan for what merged.
        let merge = rows.last { $0.kind == .merge && (merged == nil || $0.head == merged?.head) }
        let outcome: Outcome
        if let merged {
            outcome = merge != nil ? .asPlanned : suites.contains { $0.head == merged.head } ? .early : .outOfTurn
        } else {
            switch rows.last(where: { $0.side == .happened })?.kind {
            case .closed: outcome = .closed
            case .left: outcome = .left
            default: outcome = .open
            }
        }
        return PR(
            number: number, outcome: outcome,
            plannedSuites: suites.count { $0.forced != true }, forcedSuites: suites.count { $0.forced == true },
            suites: runs.count,
            plannedMergeAt: merge?.at, mergedAt: merged?.at, rows: rows)
    }

    public var json: JSONValue {
        func number(_ value: Double?) -> JSONValue { value.map { .double(($0 * 100).rounded() / 100) } ?? .null }
        func date(_ value: Date?) -> JSONValue { value.map { .string(CIQueueController.iso($0)) } ?? .null }
        return .object([
            "repo": .string(repo),
            "merged": .int(merged.count),
            "compared": .int(compared.count),
            "target_suites_per_pr": .double(MergeNumbers.Metric.suites.target),
            "planned": .object([
                "suites_per_pr": number(plannedSuitesPerPR),
                "forced_suites": .int(compared.reduce(0) { $0 + $1.forcedSuites }),
                "merges": .int(prs.count { $0.plannedMergeAt != nil }),
                "merges_refused": .int(refusedMerges),
            ]),
            "happened": .object([
                "suites_per_pr": number(suitesPerPR),
                "merged_out_of_turn": .int(prs.count { $0.outcome == .outOfTurn }),
            ]),
            "prs": .array(prs.map { pr in
                .object([
                    "number": .int(pr.number),
                    "url": .string("https://github.com/\(repo)/pull/\(pr.number)"),
                    "outcome": .string(pr.outcome.rawValue),
                    "planned_suites": .int(pr.plannedSuites),
                    "forced_suites": .int(pr.forcedSuites),
                    "suites": .int(pr.suites),
                    "planned_merge_at": date(pr.plannedMergeAt),
                    "merged_at": date(pr.mergedAt),
                    "planned": .array(pr.rows.filter { $0.side == .planned }.map(\.json)),
                    "happened": .array(pr.rows.filter { $0.side == .happened }.map(\.json)),
                ])
            }),
        ])
    }
}
