import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// `get-merge-numbers` (`crow get-merge-numbers`, and the Pipeline and Evals
/// cards of the web's Scorecard): what each merge costs per repo and day, and
/// the last run of each eval suite on this machine (crow#1982,
/// `docs/merge-numbers.md`).
///
/// A read, and never more: the numbers are the ones ``MergeNumbersService``
/// last counted, and the evals are read from the files their runners left. An
/// eval is never started here, because it would use the operator's
/// subscription.
func makeMergeNumbersHandlers(
    service: MergeNumbersService?, evals: EvalResultsReader = EvalResultsReader(.live())
) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "get-merge-numbers": { params in
            let repo = params["repo"]?.stringValue
            // No service (a test router): no repo has been read.
            let pipeline = await MainActor.run { service?.pipelineJSON(repo: repo) }
            return [
                "pipeline": pipeline ?? .null,
                "evals": MergeNumbersService.evalsJSON(await evals.reports()),
            ]
        },
    ]
    return handlers
}

/// The eval results, read at most every 30 seconds: a machine that runs evals
/// a lot has thousands of result files, and every open Scorecard asks. An
/// actor, so reading them is off the main one.
actor EvalResultsReader {
    private let results: EvalResults
    private let now: @Sendable () -> Date
    private var cached: (at: Date, reports: [EvalResults.Report])?

    init(_ results: EvalResults, now: @escaping @Sendable () -> Date = { Date() }) {
        self.results = results
        self.now = now
    }

    func reports() -> [EvalResults.Report] {
        if let cached, now().timeIntervalSince(cached.at) < 30 { return cached.reports }
        let reports = results.reports()
        cached = (now(), reports)
        return reports
    }
}
