import Testing
@testable import CrowCLILib

/// `crow merge-train` (crow#1978).
@Suite("MergeTrain commands (crow#1978)")
struct MergeTrainCommandParsingTests {
    @Test func bothVerbsTakeOneRepo() throws {
        #expect(try MergeTrainStatus.parse([]).repo == nil)
        #expect(try MergeTrainStatus.parse(["--repo", "acme/api"]).repo == "acme/api")
        #expect(try MergeTrainCompare.parse(["--repo", "acme/api"]).repo == "acme/api")
        for bad in ["acme", "acme/", "https://github.com/acme/api"] {
            #expect(throws: (any Error).self) { _ = try MergeTrainStatus.parse(["--repo", bad]) }
            #expect(throws: (any Error).self) { _ = try MergeTrainCompare.parse(["--repo", bad]) }
        }
    }

    @Test func compareLooksBackAWeekUnlessToldOtherwise() throws {
        #expect(try MergeTrainCompare.parse([]).days == 7)
        #expect(try MergeTrainCompare.parse(["--days", "14"]).days == 14)
        for bad in ["0", "15", "x"] {
            #expect(throws: (any Error).self) { _ = try MergeTrainCompare.parse(["--days", bad]) }
        }
    }

    @Test func setNeedsARepoAndSaysWhetherItActs() throws {
        let on = try MergeTrainSet.parse(["--repo", "acme/api", "--acting", "true"])
        #expect(on.repo == "acme/api" && on.acting)
        #expect(try !MergeTrainSet.parse(["--repo", "acme/api", "--acting", "false"]).acting)
        for bad in [["--repo", "acme/api"], ["--acting", "true"], ["--repo", "acme", "--acting", "true"],
                    ["--repo", "acme/api", "--acting", "maybe"]] {
            #expect(throws: (any Error).self) { _ = try MergeTrainSet.parse(bad) }
        }
    }

    @Test func theRootCommandHasIt() {
        #expect(CrowCommand.configuration.subcommands.contains { $0.configuration.commandName == "merge-train" })
    }
}
