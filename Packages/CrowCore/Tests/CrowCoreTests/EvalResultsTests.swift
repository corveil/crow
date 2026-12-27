import Foundation
import Testing
@testable import CrowCore

/// The Scorecard's eval results (crow#1982), read from invented run folders.
@Suite("Eval results (crow#1982)")
struct EvalResultsTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("evals-\(UUID().uuidString)")

    func write(_ path: String, _ json: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    func report(_ suite: EvalResults.Suite) throws -> EvalResults.Report {
        let results = EvalResults(folders: Dictionary(uniqueKeysWithValues: EvalResults.Suite.allCases.map {
            ($0, root.appendingPathComponent($0.rawValue))
        }))
        return try #require(results.reports().first { $0.suite == suite })
    }

    func field(_ run: String, day: Int, model: String = "opus", arms: String = #"[".."]"#, commits: String = "{}") throws {
        try write("field/\(run)/meta.json", """
        {"arms": \(arms), "model": "\(model)", "head": "abc123", "at": "2026-03-\(day)T10:00:00Z", "commits": \(commits)}
        """)
    }

    func trial(_ run: String, _ folder: String, arm: String, _ name: String, _ n: Int, ok: Bool, xfail: Bool = false) throws {
        try write("field/\(run)/\(folder)/\(name)/\(n)/result.json",
                  #"{"case": "\#(name)", "arm": "\#(arm)", "trial": \#(n), "checks": [], "ok": \#(ok), "xfail": \#(xfail)}"#)
    }

    @Test func aSuiteThatNeverRanSaysSo() throws {
        for suite in EvalResults.Suite.allCases {
            let report = try report(suite)
            #expect(report.last == nil)
            #expect(report.unreadableRuns == 0)
            #expect(!suite.command.isEmpty)
        }
    }

    @Test func fieldEvalsShowTheLastArmAgainstTheRunBefore() throws {
        try field("old", day: 1, arms: #"["."]"#)
        try trial("old", "work", arm: ".", "waits", 1, ok: true)
        try trial("old", "work", arm: ".", "waits", 2, ok: false)
        try field("other-model", day: 2, model: "haiku", arms: #"["."]"#)
        try trial("other-model", "work", arm: ".", "waits", 1, ok: false)
        try field("new", day: 3, arms: #"["origin/main", "."]"#)
        try trial("new", "origin_main", arm: "origin/main", "waits", 1, ok: false)
        try trial("new", "work", arm: ".", "waits", 1, ok: true)
        try trial("new", "work", arm: ".", "waits", 2, ok: true)
        try trial("new", "work", arm: ".", "known-gap", 1, ok: false, xfail: true)
        try write("field/new/suite/cases/waits/result.json", "{}")
        try write("field/notes.log", "not a run")

        let run = try #require(try report(.field).last)
        #expect(run.name == "new")
        #expect(run.model == "opus")
        #expect(run.commit == "abc123")
        #expect(run.cases.map(\.name) == ["known-gap", "waits"])
        let waits = run.cases[1]
        #expect(waits.passed == 2 && waits.total == 2)
        #expect(waits.before?.passed == 1 && waits.before?.total == 2)
        #expect(waits.change == .better)
        #expect(run.cases[0].expectedFailure)
        #expect(run.cases[0].change == nil, "its first run on this model")
        #expect(run.passed == 2 && run.total == 2, "expected failures aren't in the score")
    }

    @Test func aRunOfAnotherCommitNamesThatCommit() throws {
        try field("ref", day: 1, arms: #"["v1"]"#, commits: #"{"v1": "fedcba"}"#)
        try trial("ref", "v1", arm: "v1", "waits", 1, ok: true)
        #expect(try report(.field).last?.commit == "fedcba")
        try field("older-runner", day: 2, arms: #"["03a30d88"]"#)
        try trial("older-runner", "03a30d88", arm: "03a30d88", "waits", 1, ok: true)
        #expect(try report(.field).last?.commit == "03a30d88")
    }

    @Test func aFieldRunWithoutEveryTrialIsNotFinished() throws {
        try write("field/going/meta.json", #"""
        {"arms": ["origin/main", "."], "cases": ["waits", "reads"], "trials": 2, "model": "opus", "at": "2026-03-05T10:00:00Z"}
        """#)
        for n in 1...2 {
            for name in ["waits", "reads"] { try trial("going", "origin_main", arm: "origin/main", name, n, ok: true) }
            try trial("going", "work", arm: ".", "waits", n, ok: true)
        }
        try trial("going", "work", arm: ".", "reads", 1, ok: true)
        #expect(try report(.field).last?.partial == true, "the other arm's trials don't fill in")
        try write("field/going/work/reads/2/result.json", #"{"case": "reads", "arm": ".", "error": "no network"}"#)
        #expect(try report(.field).last?.partial == false, "a trial that broke has run")

        // From before the runner wrote its cases: the report comes last.
        try field("older", day: 6, arms: #"["."]"#)
        try trial("older", "work", arm: ".", "waits", 1, ok: true)
        #expect(try report(.field).last?.partial == true)
        try write("field/older/report.md", "done")
        #expect(try report(.field).last?.partial == false)
    }

    @Test func damagedFilesAreCountedAndTheRestIsRead() throws {
        try field("good", day: 1, arms: #"["."]"#)
        try trial("good", "work", arm: ".", "waits", 1, ok: true)
        try write("field/good/work/waits/2/result.json", #"{"case": "wai"#)
        try write("field/good/work/waits/3/result.json", #"{"case": "waits", "arm": ".", "error": "no network"}"#)
        // Newer runs: a damaged meta, and one with no trial finished yet.
        try write("field/broken/meta.json", "{")
        try field("running", day: 9, arms: #"["."]"#)

        let report = try report(.field)
        let run = try #require(report.last)
        #expect(run.name == "good")
        #expect(run.unreadable == 1)
        #expect(run.cases[0].errors == 1)
        #expect(run.cases[0].total == 1)
        #expect(report.unreadableRuns == 2)
    }

    @Test func skillEvalsReadThePluginArm() throws {
        func result(_ passed: [Bool], delta: Double) -> String {
            let runs = passed.map { #"{"score": 1, "passed": \#($0), "error": null}"# }.joined(separator: ",")
            return """
            {"schemaVersion": 1, "partial": false, "suite": {"modelOverride": "haiku"}, "cases": [
              {"name": "crow-diagnose", "arms": {"with": [\(runs)], "without": [{"passed": true}]},
               "aggregates": {"score": 1, "delta": \(delta)}}]}
            """
        }
        try write("skills/one/aggregate-result.json", result([true, true, true], delta: 0.5))
        try write("skills/one/meta.json", #"{"at": "2026-03-01T10:00:00Z", "commit": "aaa"}"#)
        try write("skills/two/aggregate-result.json", result([true, false, true], delta: -0.25))
        try write("skills/two/meta.json", #"{"at": "2026-03-02T10:00:00Z", "commit": "bbb"}"#)
        let run = try #require(try report(.skills).last)
        #expect(run.model == "haiku")
        #expect(run.commit == "bbb")
        #expect(run.cases[0].passed == 2 && run.cases[0].total == 3)
        #expect(run.cases[0].delta == -0.25)
        #expect(run.cases[0].change == .worse)
    }

    @Test func theSimulatorHasNoModel() throws {
        try write("merge-simulator/one/result.json",
                  #"{"cases": [{"name": "label fight", "passed": true}, {"name": "eight PRs", "passed": false}]}"#)
        try write("merge-simulator/one/meta.json", #"{"at": "2026-03-01T10:00:00Z", "commit": "aaa", "uncommitted": true}"#)
        let run = try #require(try report(.simulator).last)
        #expect(run.model == nil)
        #expect(run.uncommitted)
        #expect(run.passed == 1 && run.total == 2)
    }

    @Test func testsNeverReadTheRealFolders() {
        for report in EvalResults.live(environment: [:]).reports() {
            #expect(!report.folder.contains("/.cache/"))
        }
        #expect(EvalResults.live(environment: ["CROW_FIELD_EVALS_DIR": "/moved"]).reports()
            .first { $0.suite == .field }?.folder == "/moved")
    }
}
