import ArgumentParser
import CrowIPC
import Foundation
import Testing
@testable import CrowCLILib

/// `crow release` (crow#2015): parsing, and what each verb sends.
@Suite("Release commands (crow#2015)")
struct ReleaseCommandParsingTests {
    static let release = ["--release", "acme/api@v0.6.0"]

    @Test func everyVerbRoutes() throws {
        #expect(try Release.parseAsRoot(["plan"] + Self.release) is ReleasePlan)
        #expect(try Release.parseAsRoot(["changes", "--repo", "acme/api"]) is ReleaseChanges)
        #expect(try Release.parseAsRoot(["hold"] + Self.release + ["--reason", "r", "--change", "12"]) is ReleaseHoldCommand)
        #expect(try Release.parseAsRoot(["ask"] + Self.release + ["--question", "q?"]) is ReleaseAsk)
        #expect(try Release.parseAsRoot(["clear"] + Self.release + ["--id", "h1"]) is ReleaseClear)
        #expect(try Release.parseAsRoot(["order"] + Self.release + ["--after", "acme/infra@v2.0"]) is ReleaseOrder)
        #expect(try Release.parseAsRoot(["add-read"] + Self.release + ["--check", "aws ecs list-services"]) is ReleaseAddRead)
        #expect(try Release.parseAsRoot(["note"] + Self.release + [
            "--kind", "test", "--name", "Buy", "--result", "open", "--effect", "writes", "--effect", "spends", "--does", "Buys a plan",
        ]) is ReleaseNoteCommand)
        #expect(try Release.parseAsRoot(["note"] + Self.release + ["--kind", "finding", "--name", "F", "--result", "filed"])
            is ReleaseNoteCommand)
        #expect(try Release.parseAsRoot(["note"] + Self.release + ["--kind", "check", "--name", "CI", "--result", "passed"])
            is ReleaseNoteCommand)
        for result in ["open", "passed"] {
            #expect(try Release.parseAsRoot(["note"] + Self.release + ["--kind", "later", "--name", "L", "--result", result]) is ReleaseNoteCommand)
        }
        #expect(try Release.parseAsRoot(["note"] + Self.release + [
            "--kind", "later", "--name", "L", "--result", "open", "--when", "deploy+3d", "--test", "T", "--by", "person", "--note", "No new errors",
        ]) is ReleaseNoteCommand)
        for result in ["failed", "skipped", "not_needed"] {
            #expect(try Release.parseAsRoot(["note"] + Self.release + ["--kind", "later", "--name", "L", "--result", result, "--note", "Why"])
                is ReleaseNoteCommand)
        }
        #expect(try Release.parseAsRoot(["note"] + Self.release + ["--kind", "later", "--name", "L", "--remove"]) is ReleaseNoteCommand)
        #expect(try Release.parseAsRoot(["watch"] + Self.release) is ReleaseWatchCommand)
        #expect(try Release.parseAsRoot(["urls", "--repo", "acme/api"]) is ReleaseURLs)
        #expect(try Release.parseAsRoot(["list"]) is ReleaseList)
        #expect(try Release.parseAsRoot(["show"] + Self.release) is ReleaseShow)
        #expect(try Release.parseAsRoot(["recipe", "set", "--repo", "acme/api", "--file", "-"]) is ReleaseRecipeSet)
        #expect(try Release.parseAsRoot(["recipe", "show", "--repo", "acme/api", "--recipe-version", "2"]) is ReleaseRecipeShow)
    }

    /// The operator approves on Crow's card, so an agent finds no verb for it,
    /// and none that tags or deploys (ADR 0046).
    @Test func noVerbTagsApprovesOrDeploys() {
        func names(_ commands: [ParsableCommand.Type]) -> Set<String> {
            commands.reduce(into: []) { found, command in
                if let name = command.configuration.commandName { found.insert(name) }
                found.formUnion(names(command.configuration.subcommands))
            }
        }
        let verbs = names(Release.configuration.subcommands)
        #expect(verbs == [
            "plan", "changes", "hold", "ask", "clear", "order", "add-read", "note", "watch", "list", "show", "urls", "recipe",
            "set",
            // It only writes down the commands (crow#2019).
            "rollback",
        ])
    }

    @Test func aPlanSendsWhatWasPassedAndTheCallersSession() throws {
        let session = UUID().uuidString
        let plan = try ReleasePlan.parse(Self.release + ["--commit", "main", "--move"])
        #expect(plan.params(environment: ["CROW_SESSION_ID": session]) == [
            "release": .string("acme/api@v0.6.0"), "commit": .string("main"), "move": .bool(true),
            "from_session": .string(session),
        ])
        #expect(try ReleasePlan.parse(Self.release).params(environment: ["CROW_SESSION_ID": "manager"])
            == ["release": .string("acme/api@v0.6.0")])
        #expect(try ReleasePlan.parse(Self.release + ["--session", session]).params(environment: [:])["session"]
            == .string(session))
        #expect(try ReleasePlan.parse(Self.release + ["--read", "a", "--read", "b"]).params(environment: [:])["reads"]
            == .array([.string("a"), .string("b")]))
        #expect(try ReleasePlan.parse(Self.release + ["--no-tag", "22:00-06:00", "--no-tag", "fri 16:00-24:00"]).params(environment: [:])["no_tag"]
            == .array([.string("22:00-06:00"), .string("fri 16:00-24:00")]))
        #expect(try ReleasePlan.parse(Self.release + ["--no-tag", "none"]).params(environment: [:])["no_tag"] == .array([.string("none")]))
    }

    @Test func aRollBackSendsItsCommandsInOrder() throws {
        let written = try ReleaseRollbackCommand.parse(Self.release + ["--command", "b --all", "--command", "a", "--note", "Back to v1"])
        #expect(written.params(environment: [:]) == [
            "release": .string("acme/api@v0.6.0"), "commands": .array([.string("b --all"), .string("a")]), "note": .string("Back to v1"),
        ])
        #expect(try ReleaseRollbackCommand.parse(Self.release + ["--result", "done"]).params(environment: [:])["result"] == .string("done"))
        #expect(try ReleaseRollbackCommand.parse(Self.release + ["--remove"]).params(environment: [:])["remove"] == .bool(true))
    }

    @Test(arguments: [
        ["plan"], ["plan", "--release", "acme/api"], ["plan", "--release", "acme/api@latest"],
        ["plan", "--release", "acme/api@v1", "--session", "manager"], ["plan", "--release", "acme/api@v1", "--page", "x"],
        ["changes", "--repo", "api"], ["list", "--repo", "a/b/c"],
        ["hold", "--release", "acme/api@v1"], ["hold", "--release", "acme/api@v1", "--reason", " "],
        ["ask", "--release", "acme/api@v1", "--question", ""],
        ["clear", "--release", "acme/api@v1", "--id", "12"], ["clear", "--release", "acme/api@v1", "--id", "q1"],
        ["order", "--release", "acme/api@v1", "--after", "ACME/api@v1"], ["order", "--release", "acme/api@v1", "--after", "x"],
        ["recipe", "set", "--repo", "acme/api"], ["recipe", "set", "--repo", "acme/api", "--file", "/no/such/recipe.json"],
        ["add-read", "--release", "acme/api@v1"], ["add-read", "--release", "acme/api@v1", "--check", " "],
        ["note", "--release", "acme/api@v1", "--kind", "check"], ["note", "--release", "acme/api@v1", "--name", "CI"],
        ["note", "--release", "acme/api@v1", "--kind", "approval", "--name", "Tag"],
        ["note", "--release", "acme/api@v1", "--kind", "check", "--name", " "],
        ["note", "--release", "acme/api@v1", "--kind", "check", "--name", "CI", "--result", "passed", "--effect", "none"],
        ["note", "--release", "acme/api@v1", "--kind", "test", "--name", "T", "--result", "open", "--effect", "reads"],
        ["note", "--release", "acme/api@v1", "--kind", "test", "--name", "T", "--result", "open", "--effect", "none", "--effect", "writes"],
        ["note", "--release", "acme/api@v1", "--kind", "finding", "--name", "F", "--result", "passed"],
        ["approve", "--release", "acme/api@v1", "--id", "tag-1"], ["tag", "--release", "acme/api@v1"], ["stop", "--release", "acme/api@v1"],
        ["plan", "--release", "acme/api@v1", "--read", ""], ["watch"], ["urls", "--repo", "api"],
        ["plan", "--release", "acme/api@v1", "--no-tag", "at night"],
        ["note", "--release", "acme/api@v1", "--kind", "object", "--name", "Customer 42", "--result", "open"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "left"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "failed"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "not_needed"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "open", "--when", "deploy"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "open", "--when", "deploy+0d"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "open", "--when", "deploy+100d"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "open", "--when", "3d"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "open", "--by", "me"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "open", "--test", " "],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--result", "passed", "--when", "deploy+1d"],
        ["note", "--release", "acme/api@v1", "--kind", "test", "--name", "T", "--result", "open", "--when", "deploy+1d"],
        ["note", "--release", "acme/api@v1", "--kind", "later", "--name", "L", "--remove", "--test", "T"],
        ["rollback", "--release", "acme/api@v1"], ["rollback", "--release", "acme/api@v1", "--command", " "],
        ["rollback", "--release", "acme/api@v1", "--command", "x", "--result", "done"],
        ["rollback", "--release", "acme/api@v1", "--result", "perhaps"],
        ["recipe", "show"], ["tag", "--release", "acme/api@v1"],
    ])
    func badValuesAreRefused(_ args: [String]) {
        #expect(throws: (any Error).self) { try Release.parseAsRoot(args) }
    }

    @Test func aRecipeFileIsSentAsJSON() throws {
        #expect(try ReleaseRecipeSet.recipe(Data(#"{"tag_starts": []}"#.utf8)) == .object(["tag_starts": .array([])]))
        #expect(throws: ValidationError.self) { try ReleaseRecipeSet.recipe(Data("make deploy".utf8)) }
    }
}
