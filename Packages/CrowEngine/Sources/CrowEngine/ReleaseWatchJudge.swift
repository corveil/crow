import CrowCore
import Foundation

/// Decides where a release is from what was read (crow#2016). Pure: the same
/// facts at the same time give the same answer.
///
/// The recipe's deploy job decides, never the run's color, and not knowing is
/// never a failure.
struct ReleaseWatchJudge {
    struct Timing: Equatable, Sendable {
        /// How long after the tag its run may take to show up.
        var runStart: TimeInterval = 10 * 60
        /// A run is overdue at twice the longest recent one, but not before this.
        var overdueFloor: TimeInterval = 30 * 60
        /// When the workflow has no earlier run to go by.
        var overdueUnknown: TimeInterval = 3 * 3600
    }

    struct Verdict: Equatable, Sendable {
        var state: ReleaseWatch.State
        var reason: ReleaseWatch.Reason?
        var detail: String
        /// What showed that this version is live, or published.
        var evidence: String?
        /// Nothing more will happen by itself.
        var ended = false

        static func cantTell(_ reason: ReleaseWatch.Reason, _ detail: String, ended: Bool = false) -> Verdict {
            Verdict(state: .cantTell, reason: reason, detail: detail, ended: ended)
        }
    }

    let record: ReleaseRecord
    let recipe: ReleaseRecipe?
    let facts: ReleaseFacts
    /// When Crow first saw the tag where it is now.
    let tagSeen: Date
    let now: Date
    var timing = Timing()

    static let red: Set<String> = ["failure", "timed_out", "cancelled", "startup_failure", "action_required"]

    /// The workflow the release is judged by.
    static func mainWorkflow(_ recipe: ReleaseRecipe) -> String? {
        if case .githubJob(let workflow, _)? = recipe.deploy { return workflow }
        return recipe.tagStarts.first?.workflow
    }

    func verdict() -> Verdict {
        guard let tag = facts.tag else {
            return Verdict(state: .planned, detail: "Waiting for the tag \(record.version) on GitHub")
        }
        guard tag == record.commit else {
            return Verdict(
                state: .taggedElsewhere,
                detail: "\(record.version) is on GitHub at \(tag.prefix(12)), not at the planned "
                    + "\(record.commit.prefix(12)), so it isn't this release")
        }
        guard let recipe else {
            return .cantTell(.noRecipe, "Tagged. \(record.repo) has no recipe, so Crow doesn't know what the tag starts", ended: true)
        }
        if case .githubJob(let workflow, let job)? = recipe.deploy {
            return deploy(workflow: workflow, job: job, recipe)
        }
        if case .releaseFiles(let files)? = recipe.publish { return publish(files, recipe) }
        if !recipe.live.isEmpty {
            // Deployed by hand, or by a service that watches the tags: the
            // recipe's checks are all there is to go by.
            return passed(
                "\(record.version) is on GitHub, and it starts nothing there", recipe, red: [], good: .live,
                failedCheck: .liveWithFailedCheck)
        }
        return Verdict(
            state: .nothingToDeploy, detail: "Nothing to deploy: the tag starts nothing",
            evidence: "\(record.version) is on GitHub, and it starts nothing", ended: true)
    }

    // MARK: Deploy

    private enum DeployJob {
        case missing
        case going
        case passed
        /// It never got to run.
        case neverRan
        case failed(String)
    }

    private static func deployJob(_ name: String, in run: ReleaseFacts.Run) -> DeployJob {
        guard let job = run.jobs.last(where: { $0.name == name }) else {
            // A skipped call of a reusable workflow is listed as `Deploy`, and
            // not as the `Deploy / run` it would have started.
            let caller = name.components(separatedBy: " / ").first ?? name
            let skipped = run.jobs.contains { $0.name == caller && $0.conclusion == "skipped" }
            return skipped ? .neverRan : .missing
        }
        guard job.status == "completed" else { return .going }
        switch job.conclusion {
        case "success": return .passed
        case "skipped": return .neverRan
        case let conclusion where !job.ran && conclusion.map(red.contains) == true: return .neverRan
        case let conclusion: return .failed(conclusion ?? "unknown")
        }
    }

    /// Whether production may have changed, so its version is worth reading:
    /// the deploy job ran to its end, or the GitHub release is there. When the
    /// tag starts nothing on GitHub, it may have from the tag on.
    static func mayHaveChanged(_ recipe: ReleaseRecipe, _ facts: ReleaseFacts) -> Bool {
        guard case .githubJob(let workflow, let name)? = recipe.deploy else {
            return recipe.publish == nil || facts.published != nil
        }
        guard let run = facts.runs[workflow] else { return false }
        switch deployJob(name, in: run) {
        case .passed, .failed: return true
        case .missing, .going, .neverRan: return false
        }
    }

    private func deploy(workflow: String, job: String, _ recipe: ReleaseRecipe) -> Verdict {
        guard let run = facts.runs[workflow] else { return notStarted(workflow) }
        let red = redJobs.filter { $0.known == nil }
        let runIsRed = endedRed(run, workflow)
        switch Self.deployJob(job, in: run) {
        case .failed(let conclusion):
            return Verdict(
                state: .deployFailed,
                detail: Self.sentences(["The deploy job '\(job)' \(Self.ended(conclusion))", serving(recipe)]))
        case .neverRan where !red.isEmpty || runIsRed:
            return Verdict(
                state: .failedBeforeDeploy,
                detail: "'\(job)' didn't run, so production is unchanged. " + (Self.list(red) ?? "The run ended red"))
        case .missing where run.isDone && run.jobs.isEmpty && runIsRed:
            return Verdict(
                state: .failedBeforeDeploy,
                detail: "The run of \(workflow) ended before any job started, so production is unchanged")
        case .neverRan where run.isDone:
            return .cantTell(.deploySkipped, "The run ended and skipped '\(job)', although nothing unexpected failed", ended: true)
        case .missing where run.isDone:
            // Not "failed before the deploy": the recipe may have the name wrong.
            let names = run.jobs.map(\.name).joined(separator: ", ")
            return .cantTell(
                .noDeployJob, "The run ended, and has no job named '\(job)'. Its jobs: \(names)", ended: true)
        case .neverRan, .missing, .going:
            return going(run, workflow: workflow, until: "'\(job)'")
        case .passed:
            return passed("'\(job)' passed", recipe, red: red, good: .live, failedCheck: .liveWithFailedCheck)
        }
    }

    // MARK: Publish

    private func publish(_ files: [String], _ recipe: ReleaseRecipe) -> Verdict {
        let missing = missing(files)
        let red = redJobs.filter { $0.known == nil }
        if missing.isEmpty {
            return passed(
                "The GitHub release has \(Self.count(files.count, "expected file"))", recipe, red: red,
                good: .published, failedCheck: .publishedWithFailedCheck)
        }
        let have = facts.published == nil
            ? "There is no GitHub release \(record.version)"
            : "The GitHub release lacks \(missing.joined(separator: ", "))"
        if recipe.tagStarts.isEmpty {
            // Someone makes the release by hand.
            return isLate
                ? .cantTell(.notPublished, "\(have) yet")
                : Verdict(state: .tagged, detail: "Tagged. \(have) yet")
        }
        if let absent = recipe.tagStarts.map(\.workflow).first(where: { facts.runs[$0] == nil }) { return notStarted(absent) }
        let runs = recipe.tagStarts.compactMap { start in facts.runs[start.workflow].map { (start.workflow, $0) } }
        if let (workflow, run) = runs.first(where: { !$0.1.isDone }) {
            return going(run, workflow: workflow, until: "the GitHub release")
        }
        if red.isEmpty, !runs.contains(where: { endedRed($0.1, $0.0) }) {
            // A workflow can leave a draft for a person to publish.
            return .cantTell(.notPublished, "Nothing unexpected failed, but there is more to do: \(Self.lowercasedFirst(have))")
        }
        return Verdict(state: .publishFailed, detail: Self.sentences([have, Self.list(red) ?? "The run ended red"]))
    }

    /// The files of `names` the GitHub release doesn't have.
    private func missing(_ names: [String]) -> [String] {
        let bare = record.version.first == "v" ? String(record.version.dropFirst()) : record.version
        return names.map {
            $0.replacingOccurrences(of: "{version}", with: bare).replacingOccurrences(of: "{tag}", with: record.version)
        }.filter { facts.published?.files.contains($0) != true }
    }

    // MARK: Live

    /// The deploy or the publish is done: whether this version is live, and
    /// whether another check failed.
    private func passed(
        _ what: String, _ recipe: ReleaseRecipe, red: [ReleaseWatch.RedJob], good: ReleaseWatch.State,
        failedCheck: ReleaseWatch.State
    ) -> Verdict {
        let runsDone = recipe.tagStarts.allSatisfy { facts.runs[$0.workflow]?.isDone ?? isLate }
        var evidence = record.live?.evidence
        // Once it was seen live it was live: what the address answers later
        // may be the next version.
        if evidence == nil {
            if recipe.live.isEmpty, recipe.deploy != nil {
                return .cantTell(
                    .noLiveCheck,
                    "\(what). The recipe has no check for what is live, so the session's agent has to look", ended: runsDone)
            }
            var shown = recipe.live.isEmpty ? [what] : []
            for check in recipe.live {
                switch live(check) {
                case .success(let text): shown.append(text)
                case .failure(let open): return .cantTell(open.reason, "\(what). \(open.detail)", ended: open.waitsForAPerson && runsDone)
                }
            }
            evidence = shown.joined(separator: "; ")
        }
        guard red.isEmpty else {
            return Verdict(
                state: failedCheck, detail: Self.sentences([what, evidence == what ? nil : evidence, Self.list(red)]),
                evidence: evidence)
        }
        return Verdict(
            state: good, detail: Self.sentences([what, evidence == what ? nil : evidence]), evidence: evidence, ended: runsDone)
    }

    private struct Open: Error {
        var reason: ReleaseWatch.Reason
        var detail: String
        var waitsForAPerson = false
    }

    private func live(_ check: ReleaseCheck) -> Result<String, Open> {
        switch check {
        case .githubJob(let workflow, let name):
            let job = facts.runs[workflow]?.jobs.last { $0.name == name }
            guard job?.conclusion == "success" else {
                let how = job.map { $0.status == "completed" ? Self.ended($0.conclusion ?? "unknown") : "isn't done" }
                return .failure(Open(reason: .notSeenLive, detail: "'\(name)', which shows it is live, \(how ?? "hasn't started")"))
            }
            return .success("'\(name)' passed")
        case .releaseFiles(let files):
            let missing = missing(files)
            guard missing.isEmpty else {
                return .failure(Open(
                    reason: .notPublished, detail: "The GitHub release lacks \(missing.joined(separator: ", "))"))
            }
            return .success("The GitHub release has \(Self.count(files.count, "expected file"))")
        case .versionURL(let url, let field, let reports):
            switch facts.readings[url] {
            case .notAllowed, nil:
                return .failure(Open(
                    reason: .urlNotAllowed,
                    detail: "Crow may not read \(url) yet: allow it in Crow's web UI, under Settings → Integrations → Releases",
                    waitsForAPerson: true))
            case .failed(let why):
                return .failure(Open(reason: .notSeenLive, detail: "\(url) can't be read: \(why)"))
            case .answered(let text):
                switch ReleaseVersionURL.says(text, field: field, reports: reports, record: record) {
                case .this: return .success("\(url) answers with this \(reports.rawValue)")
                case .other(let other): return .failure(Open(reason: .notSeenLive, detail: Self.answers(url, other, field)))
                }
            }
        }
    }

    private static func answers(_ url: String, _ other: String?, _ field: String?) -> String {
        if let other { return "\(url) still answers \(other)" }
        return "\(url) doesn't show it" + (field.map { ": its answer has no \($0)" } ?? "")
    }

    /// What production answers while this version isn't seen live, when that
    /// can be read.
    var serving: String? { recipe.flatMap { serving($0) } }

    private func serving(_ recipe: ReleaseRecipe) -> String? {
        for case .versionURL(let url, let field, let reports) in recipe.live {
            guard case .answered(let text)? = facts.readings[url] else { continue }
            switch ReleaseVersionURL.says(text, field: field, reports: reports, record: record) {
            case .this: return "\(url) answers with this \(reports.rawValue)"
            case .other(let other): return Self.answers(url, other, field)
            }
        }
        return nil
    }

    // MARK: Runs

    private var isLate: Bool { now.timeIntervalSince(tagSeen) >= timing.runStart }

    private func notStarted(_ workflow: String) -> Verdict {
        isLate
            ? .cantTell(.runNotStarted, "\(workflow) hasn't started, although the tag is there since \(Self.time(tagSeen))")
            : Verdict(state: .tagged, detail: "Tagged. Waiting for \(workflow) to start")
    }

    /// Whether a run ended red for a reason the recipe doesn't know. A job it
    /// knows to be red makes the whole run red, and that says nothing.
    private func endedRed(_ run: ReleaseFacts.Run, _ workflow: String) -> Bool {
        guard run.isDone, let conclusion = run.conclusion, Self.red.contains(conclusion) else { return false }
        let deployIsRed = run.jobs.contains {
            recipe?.deploy == .githubJob(workflow: workflow, job: $0.name) && $0.conclusion.map(Self.red.contains) == true
        }
        return deployIsRed || !redJobs.contains { $0.workflow == workflow && $0.known != nil }
    }

    private func going(_ run: ReleaseFacts.Run, workflow: String, until what: String) -> Verdict {
        let longest = facts.longestRecent[workflow] ?? 0
        let limit = longest > 0 ? max(TimeInterval(longest * 2), timing.overdueFloor) : timing.overdueUnknown
        let started = run.startedAt ?? tagSeen
        guard now.timeIntervalSince(started) <= limit else {
            let usual = longest > 0 ? "its longest recent run took \(Self.duration(longest))" : "it has no earlier run to go by"
            return .cantTell(
                .runOverdue,
                "\(workflow) has been going for \(Self.duration(Int(now.timeIntervalSince(started)))), and \(usual)")
        }
        return Verdict(
            state: .running, detail: "\(workflow) is \(Self.words(run.status)). Waiting for \(what)")
    }

    /// Every job that ended red but the deploy, and a run that ended red
    /// before it had a job.
    var redJobs: [ReleaseWatch.RedJob] {
        guard let recipe else { return [] }
        var found: [ReleaseWatch.RedJob] = []
        for workflow in recipe.tagStarts.map(\.workflow) {
            guard let run = facts.runs[workflow] else { continue }
            for job in run.jobs where job.status == "completed" {
                guard let conclusion = job.conclusion, Self.red.contains(conclusion),
                      recipe.deploy != .githubJob(workflow: workflow, job: job.name) else { continue }
                found.append(.init(
                    workflow: workflow, job: job.name, conclusion: conclusion, url: job.url,
                    known: recipe.knownRed.first { $0.workflow == workflow && $0.job == job.name }?.why))
            }
            if run.isDone, run.jobs.isEmpty, let conclusion = run.conclusion, Self.red.contains(conclusion) {
                found.append(.init(workflow: workflow, job: "the whole run", conclusion: conclusion, url: run.url, known: nil))
            }
        }
        return found
    }

    /// The run as the record keeps it.
    var run: ReleaseRun? {
        guard let recipe, let workflow = Self.mainWorkflow(recipe), let run = facts.runs[workflow] else { return nil }
        var kept = ReleaseRun(id: run.id, url: run.url, status: run.status, readAt: now)
        kept.workflow = workflow
        kept.attempt = run.attempt
        kept.startedAt = run.startedAt
        kept.conclusion = run.conclusion
        kept.longestRecent = facts.longestRecent[workflow]
        if case .githubJob(_, let name)? = recipe.deploy, let job = run.jobs.last(where: { $0.name == name }) {
            kept.deployStatus = job.status
            kept.deployConclusion = job.conclusion
        }
        return kept
    }

    // MARK: Words

    private static func words(_ value: String) -> String { value.replacingOccurrences(of: "_", with: " ") }

    private static func ended(_ conclusion: String) -> String {
        switch conclusion {
        case "failure": "failed"
        case "cancelled": "was cancelled"
        case "timed_out": "timed out"
        default: "ended as \(words(conclusion))"
        }
    }

    private static func list(_ red: [ReleaseWatch.RedJob]) -> String? {
        guard !red.isEmpty else { return nil }
        return "Failed: " + red.map { "'\($0.job)' in \($0.workflow) (\(words($0.conclusion)))" }.joined(separator: ", ")
    }

    private static func sentences(_ parts: [String?]) -> String { parts.compactMap { $0 }.joined(separator: ". ") }
    private static func count(_ number: Int, _ what: String) -> String {
        number == 1 ? "its one \(what)" : "all \(number) \(what)s"
    }
    private static func lowercasedFirst(_ text: String) -> String { text.prefix(1).lowercased() + text.dropFirst() }
    private static func time(_ date: Date) -> String { SharedISO8601.plain.string(from: date) }
    private static func duration(_ seconds: Int) -> String {
        let minutes = max(1, seconds / 60)
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
}
