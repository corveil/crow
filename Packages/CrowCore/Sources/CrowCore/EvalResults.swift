import Foundation

/// The last run of each eval suite on this machine (crow#1982), read from the
/// folders their runners keep results in. Reading is all this does: nothing
/// here starts an eval, because the field and skill evals use the operator's
/// subscription.
public struct EvalResults: Sendable {
    public enum Suite: String, Sendable, CaseIterable {
        case simulator = "merge-simulator"
        case field
        case skills

        public var title: String {
            switch self {
            case .simulator: "Merge simulator"
            case .field: "Field evals"
            case .skills: "Skill evals"
            }
        }

        /// What runs it, from a checkout of the crow repo.
        public var command: String {
            switch self {
            case .simulator: "bash evals/run-simulator.sh"
            case .field: "evals/field/run.py run"
            case .skills: "bash evals/run-skills.sh"
            }
        }

        /// The variable that moves its results, which its runner reads too.
        var variable: String {
            switch self {
            case .simulator: "CROW_SIMULATOR_EVALS_DIR"
            case .field: "CROW_FIELD_EVALS_DIR"
            case .skills: "CROW_SKILL_EVALS_DIR"
            }
        }

        var folder: String {
            switch self {
            case .simulator: "crow-simulator"
            case .field: "crow-field"
            case .skills: "crow-skill-evals"
            }
        }
    }

    public struct Tally: Sendable, Equatable {
        public var passed: Int
        public var total: Int
        public var at: Date

        public init(passed: Int, total: Int, at: Date) {
            self.passed = passed
            self.total = total
            self.at = at
        }

        var rate: Double { total > 0 ? Double(passed) / Double(total) : 0 }
    }

    public enum Change: String, Sendable { case better, worse, same }

    public struct Case: Sendable, Equatable {
        public var name: String
        public var passed: Int
        public var total: Int
        /// Every miss was one the case is marked to expect.
        public var expectedFailure = false
        /// Trials that broke before they could be scored.
        public var errors = 0
        /// The skill evals' score with the skill less the score without it.
        public var delta: Double?
        /// The newest earlier run of this case on the same model.
        public var before: Tally?

        public init(name: String, passed: Int, total: Int) {
            self.name = name
            self.passed = passed
            self.total = total
        }

        public var change: Change? {
            guard let before, before.total > 0, total > 0 else { return nil }
            let rate = Double(passed) / Double(total)
            return abs(rate - before.rate) < 0.0001 ? .same : rate > before.rate ? .better : .worse
        }
    }

    public struct Run: Sendable, Equatable {
        public var name: String
        public var at: Date
        /// Nil for the simulator, which has none.
        public var model: String?
        public var commit: String?
        /// The checkout had uncommitted edits, so the commit isn't all of it.
        public var uncommitted = false
        /// Not every trial has a result: it is still going, or was stopped.
        public var partial = false
        public var cases: [Case]
        /// Result files of this run that can't be read.
        public var unreadable = 0

        public init(name: String, at: Date, model: String? = nil, commit: String? = nil, cases: [Case]) {
            self.name = name
            self.at = at
            self.model = model
            self.commit = commit
            self.cases = cases
        }

        /// Over the cases not expected to fail.
        public var passed: Int { cases.filter { !$0.expectedFailure }.reduce(0) { $0 + $1.passed } }
        public var total: Int { cases.filter { !$0.expectedFailure }.reduce(0) { $0 + $1.total } }
    }

    public struct Report: Sendable, Equatable {
        public var suite: Suite
        /// Nil when it never ran on this machine, or no run can be read.
        public var last: Run?
        /// Newer runs than `last` with no result that can be read: one still
        /// going, stopped at once, or damaged.
        public var unreadableRuns: Int
        public var folder: String
    }

    private let folders: [Suite: URL]

    public init(folders: [Suite: URL]) { self.folders = folders }

    /// Where the runners keep results: `~/.cache/<folder>`, or the suite's
    /// variable when crowd's environment has it.
    public static func live(environment: [String: String] = ProcessInfo.processInfo.environment) -> EvalResults {
        let cache = TestProcess.isRunning
            ? TestProcess.scratchDirectory("evals")
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache")
        return EvalResults(folders: Dictionary(uniqueKeysWithValues: Suite.allCases.map { suite in
            let moved = environment[suite.variable].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            return (suite, moved ?? cache.appendingPathComponent(suite.folder))
        }))
    }

    /// Runs read per suite while looking for each case's run before.
    static let runsRead = 25

    /// Reads files, thousands for a machine that runs evals a lot: call it off
    /// the main actor.
    public func reports() -> [Report] {
        Suite.allCases.map { suite in
            let folder = folders[suite] ?? URL(fileURLWithPath: "/nonexistent")
            var last: Run?
            var unreadable = 0
            for candidate in runFolders(in: folder).prefix(Self.runsRead) {
                if let known = last, known.cases.allSatisfy({ $0.before != nil }) { break }
                guard let run = read(suite, candidate), !run.cases.isEmpty else {
                    if last == nil { unreadable += 1 }
                    continue
                }
                guard var newest = last else {
                    last = run
                    continue
                }
                guard run.model == newest.model else { continue }
                for i in newest.cases.indices where newest.cases[i].before == nil {
                    guard let earlier = run.cases.first(where: { $0.name == newest.cases[i].name }), earlier.total > 0
                    else { continue }
                    newest.cases[i].before = Tally(passed: earlier.passed, total: earlier.total, at: run.at)
                }
                last = newest
            }
            return Report(suite: suite, last: last, unreadableRuns: unreadable, folder: folder.path)
        }
    }

    // MARK: Files

    private typealias Object = [String: Any]

    private struct Candidate {
        var url: URL
        var at: Date
        var meta: Object
    }

    private static func object(_ url: URL) -> Object? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    /// The runs in a suite's folder, newest first. A run is a folder with a
    /// `meta.json`, dated by its `at`, or by the file for a run from before
    /// the runners wrote one.
    private func runFolders(in folder: URL) -> [Candidate] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.compactMap { name -> Candidate? in
            let url = folder.appendingPathComponent(name)
            let file = url.appendingPathComponent("meta.json")
            guard let written = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            else { return nil }
            let meta = Self.object(file) ?? [:]
            return Candidate(url: url, at: Self.date(meta["at"]) ?? written, meta: meta)
        }.sorted { ($0.at, $0.url.path) > ($1.at, $1.url.path) }
    }

    private func read(_ suite: Suite, _ candidate: Candidate) -> Run? {
        // Without its meta a run has no model or commit to compare by.
        guard !candidate.meta.isEmpty else { return nil }
        var run: Run?
        switch suite {
        case .simulator: run = readSimulator(candidate)
        case .field: run = readField(candidate)
        case .skills: run = readSkills(candidate)
        }
        run?.cases.sort { $0.name < $1.name }
        return run
    }

    private func start(_ candidate: Candidate, model: String?, commit: String?) -> Run {
        var run = Run(
            name: candidate.url.lastPathComponent, at: candidate.at, model: model, commit: commit, cases: [])
        run.uncommitted = candidate.meta["uncommitted"] as? Bool ?? false
        return run
    }

    /// `result.json`: `{"cases": [{"name", "passed"}]}`.
    private func readSimulator(_ candidate: Candidate) -> Run? {
        guard let cases = Self.object(candidate.url.appendingPathComponent("result.json"))?["cases"] as? [Object]
        else { return nil }
        var run = start(candidate, model: nil, commit: candidate.meta["commit"] as? String)
        run.cases = cases.compactMap { item in
            guard let name = item["name"] as? String, let passed = item["passed"] as? Bool else { return nil }
            return Case(name: name, passed: passed ? 1 : 0, total: 1)
        }
        run.unreadable = cases.count - run.cases.count
        return run
    }

    /// `<arm>/<case>/<trial>/result.json`, as `evals/field/run.py` writes
    /// them. Only the last arm counts: it is the text being tried, the ones
    /// before it are what it is compared with.
    private func readField(_ candidate: Candidate) -> Run? {
        let meta = candidate.meta
        guard let arm = (meta["arms"] as? [String])?.last else { return nil }
        let commits = meta["commits"] as? [String: String]
        let base = arm.split(separator: "+", omittingEmptySubsequences: false).first.map(String.init) ?? arm
        var run = start(
            candidate, model: meta["model"] as? String,
            commit: commits?[arm] ?? (base == "." || base.isEmpty ? meta["head"] as? String : base))
        if !(base == "." || base.isEmpty) { run.uncommitted = false }
        let files = FileManager.default
        var cases: [String: (case: Case, unexpected: Int)] = [:]
        // Trials with a result, readable or not, by case.
        var results: [String: Int] = [:]
        for folder in (try? files.contentsOfDirectory(atPath: candidate.url.path)) ?? []
        where folder != "suite" {
            let armURL = candidate.url.appendingPathComponent(folder)
            for name in (try? files.contentsOfDirectory(atPath: armURL.path)) ?? [] where name != "context" {
                let caseURL = armURL.appendingPathComponent(name)
                for trial in (try? files.contentsOfDirectory(atPath: caseURL.path)) ?? [] {
                    let file = caseURL.appendingPathComponent(trial).appendingPathComponent("result.json")
                    // A trial still running has none yet.
                    guard files.fileExists(atPath: file.path) else { continue }
                    guard let row = Self.object(file), let rowArm = row["arm"] as? String else {
                        run.unreadable += 1
                        results[name, default: 0] += 1
                        continue
                    }
                    // A folder holds one arm.
                    guard rowArm == arm else { break }
                    results[name, default: 0] += 1
                    var tally = cases[name] ?? (Case(name: name, passed: 0, total: 0), 0)
                    if let ok = row["ok"] as? Bool {
                        tally.case.total += 1
                        if ok { tally.case.passed += 1 } else if row["xfail"] as? Bool != true { tally.unexpected += 1 }
                        if row["xfail"] as? Bool == true { tally.case.expectedFailure = true }
                    } else {
                        tally.case.errors += 1
                    }
                    cases[name] = tally
                }
            }
        }
        run.cases = cases.values.map { tally in
            var item = tally.case
            if tally.unexpected > 0 { item.expectedFailure = false }
            return item
        }
        // The runner writes the cases it will run, and the report once they
        // have run. Runs from before it wrote the cases have only the report.
        if let planned = meta["cases"] as? [String], let trials = meta["trials"] as? Int {
            run.partial = planned.contains { (results[$0] ?? 0) < trials }
        } else {
            run.partial = !files.fileExists(atPath: candidate.url.appendingPathComponent("report.md").path)
        }
        return run
    }

    /// `aggregate-result.json`, as `claude plugin eval` writes it. The runs
    /// with the plugin are the ones that count.
    private func readSkills(_ candidate: Candidate) -> Run? {
        guard let result = Self.object(candidate.url.appendingPathComponent("aggregate-result.json")),
              let cases = result["cases"] as? [Object] else { return nil }
        let suite = result["suite"] as? Object
        var run = start(
            candidate, model: suite?["modelOverride"] as? String ?? candidate.meta["model"] as? String,
            commit: candidate.meta["commit"] as? String)
        run.partial = result["partial"] as? Bool ?? false
        run.cases = cases.compactMap { item in
            guard let name = item["name"] as? String,
                  let runs = (item["arms"] as? Object)?["with"] as? [Object] else { return nil }
            var tally = Case(name: name, passed: 0, total: runs.count)
            tally.passed = runs.count { $0["passed"] as? Bool == true }
            tally.delta = ((item["aggregates"] as? Object)?["delta"] as? NSNumber)?.doubleValue
            return tally
        }
        run.unreadable = cases.count - run.cases.count
        return run
    }
}
