import CrowCore
import Foundation
@testable import CrowEngine

/// One PR in a scenario. Times are minutes from the start.
struct SimulatedPR {
    var number: Int
    /// Which Crow has its session.
    var crow = 0
    var opens = 0
    /// The PR's merge setting; nil is a ticketed session whose `crow:merge`
    /// label makes it Ship.
    var setting: SessionAutonomy?
    /// When the operator chooses Ship, for a PR that starts on another setting.
    var ships: Int?
    /// When the author pushes new content.
    var pushes: [Int] = []
    /// Content versions whose suite fails; the first is 1.
    var brokenContent: Set<Int> = []

    /// Crow may not merge it, so nobody asked for its suites to run again.
    var held: Bool { setting == .hold }
}

/// A made-up afternoon in one repo, and the most it may cost.
struct Scenario {
    var name: String
    var settings = SimulatedGitHub.Settings()
    /// The CI queue is on. It leaves the repo alone while the train acts.
    var queue = true
    /// The merge train acts (crow#1983).
    var train = true
    /// The reviewer adds `ci:full` with the approval: a person, or the review
    /// skill of an older Crow. This Crow's doesn't.
    var reviewerLabels = false
    /// `reviewInProgressLabelEnabled`.
    var showsReviewing = false
    var prs: [SimulatedPR]
    /// Minutes from opening a PR, or asking for a review again, to the review
    /// starting; and how long it takes.
    var reviewStarts = 5
    var reviewTakes = 10
    /// Minutes from a push after an approval to the reviewer noticing it
    /// unasked.
    var reReviewStarts = 20
    var limits: PipelineMetrics
}

/// What a scenario cost. The same shape holds its limits.
struct PipelineMetrics: Equatable {
    var merged: Int
    var suitesPerMergedPR: Double
    /// Suites on a held PR that a branch update or an unrelated label started.
    var unaskedSuitesOnHeldPRs: Int
    /// Suites an unrelated label started, on any PR.
    var unrelatedLabelSuites: Int
    var branchUpdatesPerMerge: Double
    /// Minutes from first approval to merge.
    var medianWait: Double
    /// Merges the merge gate would have refused.
    var refusedMerges: Int

    /// One line per number past its limit. `merged` is a floor, so a policy
    /// that merges nothing can't look cheap. Compared to two decimals, as the
    /// table prints them.
    func violations(of limits: PipelineMetrics) -> [String] {
        var lines: [String] = []
        func check(_ name: String, _ value: Double, _ limit: Double) {
            guard (Double(Self.text(value)) ?? value) > limit else { return }
            lines.append("\(name): \(Self.text(value)), limit \(Self.text(limit))")
        }
        if merged < limits.merged { lines.append("merged PRs: \(merged), expected \(limits.merged)") }
        check("suites per merged PR", suitesPerMergedPR, limits.suitesPerMergedPR)
        check("unasked suites on held PRs", Double(unaskedSuitesOnHeldPRs), Double(limits.unaskedSuitesOnHeldPRs))
        check("suites from unrelated labels", Double(unrelatedLabelSuites), Double(limits.unrelatedLabelSuites))
        check("branch updates per merge", branchUpdatesPerMerge, limits.branchUpdatesPerMerge)
        check("median wait", medianWait, limits.medianWait)
        check("merges the gate would refuse", Double(refusedMerges), Double(limits.refusedMerges))
        return lines
    }

    static func text(_ value: Double) -> String { String(format: "%.2f", value) }

    /// Each cell is the number and its limit.
    static func table(_ rows: [(name: String, metrics: PipelineMetrics, limits: PipelineMetrics)]) -> String {
        let header = ["scenario", "merged", "suites/PR", "unasked", "label", "updates/PR", "wait (min)", "refused"]
        func cells(_ m: PipelineMetrics) -> [String] {
            ["\(m.merged)", text(m.suitesPerMergedPR), "\(m.unaskedSuitesOnHeldPRs)", "\(m.unrelatedLabelSuites)",
             text(m.branchUpdatesPerMerge), text(m.medianWait), "\(m.refusedMerges)"]
        }
        let body = rows.map { row in
            [row.name] + zip(cells(row.metrics), cells(row.limits)).map { "\($0)/\($1)" }
        }
        let widths = header.indices.map { i in ([header] + body).map { $0[i].count }.max() ?? 0 }
        return ([header] + body).map { row in
            row.enumerated().map { i, cell in
                let pad = String(repeating: " ", count: widths[i] - cell.count)
                return i == 0 ? cell + pad : pad + cell
            }.joined(separator: "  ")
        }.joined(separator: "\n")
    }
}

/// Runs a scenario: GitHub, the authors, the reviewer, and each Crow, in
/// 15-second steps on one clock. The same scenario always gives the same run.
@MainActor
final class MergePipelineSimulation {
    let github: SimulatedGitHub
    private let scenario: Scenario
    private(set) var crows: [SimulatedCrow] = []
    private var agenda: [(at: Date, order: Int, act: @MainActor () async -> Void)] = []
    private var scheduled = 0
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("merge-pipeline-\(UUID().uuidString)")

    /// A run stops here if PRs are still open: a stalled PR is a result too.
    static let longestRun: TimeInterval = 12 * 3600

    init(_ scenario: Scenario) throws {
        self.scenario = scenario
        github = SimulatedGitHub(settings: scenario.settings)
        github.held = Set(scenario.prs.filter(\.held).map(\.number))
        for i in 0...(scenario.prs.map(\.crow).max() ?? 0) {
            let crow = try SimulatedCrow(
                github: github, prs: scenario.prs.filter { $0.crow == i }, queueEnabled: scenario.queue, trainActs: scenario.train,
                offset: TimeInterval(i * 15), directory: directory.appendingPathComponent("crow-\(i)"))
            crow.onChecksFailing = { [weak self] in self?.fixLater($0) }
            crows.append(crow)
        }
        for pr in scenario.prs {
            schedule(minutes: pr.opens) { [self] in
                // Only a Ship PR carries the label.
                github.open(
                    pr.number, labels: [nil, .ship].contains(pr.setting) ? [AutoMergeController.autoMergeLabel] : [],
                    brokenContent: pr.brokenContent)
                review(pr.number, after: scenario.reviewStarts)
            }
            if let ships = pr.ships {
                schedule(minutes: ships) { [self] in await crows[pr.crow].choose(.ship, for: pr.number) }
            }
            for push in pr.pushes { schedule(minutes: push) { [self] in pushContent(pr.number) } }
        }
    }

    func run() async -> PipelineMetrics {
        defer { try? FileManager.default.removeItem(at: directory) }
        var t = SimulatedGitHub.start
        while t < SimulatedGitHub.start + Self.longestRun, !finished {
            t += 15
            github.advance(to: t)
            while let next = agenda.indices.filter({ agenda[$0].at <= t })
                .min(by: { (agenda[$0].at, agenda[$0].order) < (agenda[$1].at, agenda[$1].order) }) {
                await agenda.remove(at: next).act()
            }
            for crow in crows { await crow.run(at: t) }
            for number in github.takeReviewRequests() { review(number, after: scenario.reviewStarts) }
        }
        return metrics
    }

    /// Every PR Crow may merge has merged.
    private var finished: Bool {
        scenario.prs.allSatisfy { $0.held || github.prs[$0.number]?.state == "MERGED" }
    }

    var metrics: PipelineMetrics {
        let merges = Double(max(github.merges.count, 1))
        let suites = github.suites
        let waits = github.prs.values
            .compactMap { pr in pr.mergedAt.flatMap { at in pr.approvedAt.map { at.timeIntervalSince($0) / 60 } } }
            .sorted()
        func fromLabel(_ s: SimulatedGitHub.Suite) -> Bool {
            if case .otherLabel = s.trigger { true } else { false }
        }
        return PipelineMetrics(
            merged: github.merges.count,
            suitesPerMergedPR: Double(suites.count) / merges,
            unaskedSuitesOnHeldPRs: suites.count { $0.held && ($0.trigger == .branchUpdate || fromLabel($0)) },
            unrelatedLabelSuites: suites.count(where: fromLabel),
            branchUpdatesPerMerge: Double(github.branchUpdates.count) / merges,
            medianWait: waits.isEmpty ? 0 : (waits[(waits.count - 1) / 2] + waits[waits.count / 2]) / 2,
            refusedMerges: github.merges.count { merge in
                crows.contains { $0.owns(merge.pr) && !$0.gate(merge.pr, merge.facts).pass }
            })
    }

    // MARK: People

    func schedule(minutes: Int, _ act: @escaping @MainActor () async -> Void) {
        schedule(at: SimulatedGitHub.start + TimeInterval(minutes * 60), act)
    }

    private func schedule(at date: Date, _ act: @escaping @MainActor () async -> Void) {
        agenda.append((date, scheduled, act))
        scheduled += 1
    }

    private func isOpen(_ number: Int) -> Bool { github.prs[number]?.state == "OPEN" }

    /// Open, with content nobody has approved.
    private func needsReview(_ number: Int) -> Bool {
        guard isOpen(number), let pr = github.prs[number] else { return false }
        return pr.approval?.content != pr.content
    }

    private func pushContent(_ number: Int) {
        guard isOpen(number) else { return }
        let wasApproved = github.prs[number]?.approval != nil
        github.pushContent(number)
        if wasApproved { review(number, after: scenario.reReviewStarts) }
    }

    /// The coder fixes a failed suite ten minutes after Crow asks.
    private func fixLater(_ number: Int) {
        let content = github.prs[number]?.content
        schedule(at: github.now + 600) { [self] in
            if github.prs[number]?.content == content { pushContent(number) }
        }
    }

    /// One review round, with the writes Crow and its review skill make:
    /// `crow/reviewing` set at the start, and ended once the review session
    /// has.
    private func review(_ number: Int, after minutes: Int) {
        guard let crow = crows.first(where: { $0.owns(number) }) else { return }
        let url = SimulatedGitHub.url(number)
        let shows = scenario.showsReviewing
        schedule(at: github.now + TimeInterval(minutes * 60)) { [self] in
            guard needsReview(number), let content = github.prs[number]?.content else { return }
            await ReviewingLabelService.markStarted(prURL: url, backend: crow.backend, enabled: shows)
            schedule(at: github.now + TimeInterval(scenario.reviewTakes * 60)) { [self] in
                guard isOpen(number) else { return }
                if github.prs[number]?.content == content {
                    github.approve(number)
                    if scenario.reviewerLabels { github.setLabel(number, CIGateConvention.fullSuiteLabel, on: true) }
                } else {
                    review(number, after: 0)
                }
                schedule(at: github.now + 60) {
                    await ReviewingLabelService.markEnded(prURL: url, backend: crow.backend, enabled: shows)
                }
            }
        }
    }
}
