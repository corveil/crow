import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// What a recipe may hold (crow#2015). Repos, hosts and jobs are invented.
@Suite("ReleaseRecipeFormat")
struct ReleaseRecipeFormatTests {
    static let deploys = """
    {"tag_starts": [{"workflow": ".github/workflows/deploy.yml", "does": "Builds and deploys the API"}],
     "deploy": {"kind": "github_job", "workflow": "deploy.yml", "job": "Deploy to production"},
     "live": [{"kind": "version_url", "url": "https://api.example.com/version", "field": "build.version"}],
     "known_red": [{"workflow": "deploy.yml", "job": "Smoke", "why": "Needs a VPN"}],
     "lane": "acme-prod"}
    """
    static let publishes = """
    {"tag_starts": [{"workflow": "release.yml", "does": "Builds and publishes"}],
     "publish": {"kind": "release_files", "files": ["app-{version}.zip", "app-{version}.zip.sha256"]}}
    """

    static func recipe(_ text: String) throws -> ReleaseRecipe {
        try ReleaseRecipe(json: try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))
    }

    /// `deploys` with one field replaced (`null` removes it).
    static func changed(_ key: String, _ value: String) throws -> ReleaseRecipe {
        guard case .object(var object) = try JSONDecoder().decode(JSONValue.self, from: Data(deploys.utf8)) else {
            throw ReleaseError("not an object")
        }
        object[key] = try JSONDecoder().decode(JSONValue.self, from: Data(value.utf8))
        return try ReleaseRecipe(json: .object(object))
    }

    static func words(_ body: () throws -> ReleaseRecipe) -> String {
        do { _ = try body(); return "taken" } catch { return error.localizedDescription }
    }

    @Test func aRepoThatDeploys() throws {
        let recipe = try Self.recipe(Self.deploys)
        #expect(recipe.tagStarts.map(\.workflow) == ["deploy.yml"])
        #expect(recipe.deploy == .githubJob(workflow: "deploy.yml", job: "Deploy to production"))
        #expect(recipe.live == [
            .versionURL(url: "https://api.example.com/version", field: "build.version", reports: .version),
        ])
        #expect(recipe.knownRed.map(\.job) == ["Smoke"])
        #expect(recipe.lane == "acme-prod")
    }

    @Test func aRepoThatPublishesAndOneWhoseTagStartsNothing() throws {
        let publishes = try Self.recipe(Self.publishes)
        #expect(publishes.publish == .releaseFiles(["app-{version}.zip", "app-{version}.zip.sha256"]))
        #expect(publishes.deploy == nil)
        let nothing = try Self.recipe(#"{"tag_starts": []}"#)
        #expect(nothing.tagStarts.isEmpty && nothing.publish == nil && nothing.lane == nil)
    }

    @Test func whatIsWrittenReadsBackTheSame() throws {
        for text in [Self.deploys, Self.publishes, #"{"tag_starts": []}"#] {
            let recipe = try Self.recipe(text)
            #expect(try ReleaseRecipe(json: recipe.json) == recipe)
            #expect(try JSONDecoder().decode(ReleaseRecipe.self, from: JSONEncoder().encode(recipe)) == recipe)
        }
    }

    @Test(arguments: [
        #"["curl -s https://api.example.com/version | jq .version"]"#,
        #"[{"kind": "shell", "command": "aws ecs describe-services"}]"#,
        #"[{"kind": "command", "run": "ls"}]"#,
    ])
    func aCommandIsRefusedWithAReason(_ live: String) {
        let words = Self.words { try Self.changed("live", live) }
        #expect(words.contains("live[0]"))
        #expect(words.contains("never runs a command"))
        #expect(words.contains("github_job, version_url, release_files"))
    }

    /// A command can't ride along inside a kind that is allowed.
    @Test func aKeyCrowDoesNotKnowIsRefused() {
        #expect(Self.words {
            try Self.changed("deploy", #"{"kind": "github_job", "workflow": "deploy.yml", "job": "D", "command": "ls"}"#)
        }.contains("deploy.command isn't part of a recipe"))
        #expect(Self.words { try Self.changed("before_tag", #""make check""#) }.contains("before_tag isn't part"))
        #expect(Self.words {
            try Self.changed("known_red", #"[{"workflow": "deploy.yml", "job": "S", "why": "w", "rerun": true}]"#)
        }.contains("known_red[0].rerun"))
    }

    @Test(arguments: [
        ("http://api.example.com/version", "must be https"),
        ("file:///etc/passwd", "isn't a web address"),
        ("https://sam:secret@api.example.com/", "no secrets"),
        ("https://api.example.com/$(id) x", "isn't a web address"),
        ("api.example.com/version", "isn't a web address"),
    ])
    func aVersionURLIsPlainHTTPS(_ url: String, _ reason: String) {
        #expect(Self.words { try Self.changed("live", #"[{"kind": "version_url", "url": "\#(url)"}]"#) }.contains(reason))
    }

    @Test(arguments: [
        ("tag_starts", "null", "tag_starts is missing"),
        ("tag_starts", #"[{"workflow": "deploy.yml"}]"#, "tag_starts[0].does is missing"),
        ("tag_starts", #"[{"workflow": "../deploy.yml", "does": "x"}]"#, "must be a file in .github/workflows"),
        ("tag_starts", #"[{"workflow": "other.yml", "does": "x"}]"#, "which tag_starts doesn't name"),
        ("deploy", "null", "say which job deploys"),
        ("deploy", #"{"kind": "version_url", "url": "https://x.example"}"#, "must be a github_job check"),
        ("deploy", #"{"kind": "github_job", "workflow": "deploy.yml", "job": "Smoke"}"#, "is the deploy job"),
        ("deploy", #"{"kind": "github_job", "workflow": "deploy.yml", "job": "a\nb"}"#, "one line"),
        ("publish", #"{"kind": "release_files", "files": ["a.zip"]}"#, "not both"),
        ("lane", "null", "needs a lane"),
        ("lane", #""Acme Prod""#, "lowercase"),
        ("live", #"[{"kind": "release_files", "files": []}]"#, "is empty"),
        ("live", #"[{"kind": "release_files", "files": ["../a"]}]"#, "must be a file name"),
        ("live", #"[{"kind": "release_files", "files": ["{sha}.zip"]}]"#, "only placeholders"),
        ("live", #"[{"kind": "version_url", "url": "https://x.example", "reports": "date"}]"#, "version or commit"),
    ])
    func aRecipeThatDoesNotHoldTogetherIsRefused(_ key: String, _ value: String, _ reason: String) {
        let words = Self.words { try Self.changed(key, value) }
        #expect(words.contains(reason), "\(words)")
    }
}

/// Drafts, versions and the lane.
@Suite("ReleaseRecipeStore")
struct ReleaseRecipeStoreTests {
    let api: JSONValue = .string("acme/api")

    func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

    @Test func aRecipeIsADraftAndAChangeIsANewVersion() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        #expect(await refusal { _ = try service.recipe(["repo": api]) }.contains("no recipe"))
        let first = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.deploys)])
        #expect(first["saved"] == .bool(true))
        #expect(first["version"] == .int(1))
        #expect(first["status"] == .string("draft"))

        let same = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.deploys)])
        #expect(same["saved"] == .bool(false))
        #expect(same["version"] == .int(1))
        let second = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.publishes)])
        #expect(second["version"] == .int(2))
        // The earlier version stays readable, also after a restart.
        let old = try repo.service().recipe(["repo": api, "recipe_version": .int(1)])
        #expect(old["recipe"] == first["recipe"])
        #expect(old["current_version"] == .int(2))
        #expect(await refusal { _ = try service.recipe(["repo": api, "recipe_version": .int(3)]) }.contains("no version 3"))
    }

    @Test func aChangedRecipeIsADraftAgain() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        _ = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.deploys)])
        // What #2018's approval will write.
        try service.store.transaction { store in
            var history = try #require(try store.recipe("acme/api"))
            history.versions[0].approved = .init(by: "sam", at: repo.now)
            try store.save(history)
        }
        #expect(try service.recipe(["repo": api])["status"] == .string("approved"))
        #expect(try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.deploys)])["status"] == .string("approved"))
        let changed = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.publishes)])
        #expect(changed["status"] == .string("draft"))
        #expect(try service.recipe(["repo": api, "recipe_version": .int(1)])["status"] == .string("approved"))
    }

    @Test func aRecordSaysWhichVersionItUsed() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        let id: JSONValue = .string("acme/api@v0.6.0")
        _ = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.deploys)])
        _ = try await service.plan(["release": id])
        _ = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.publishes)])
        let release = try service.get(["release": id]).release
        #expect(release["recipe_version"] == .int(1))
        #expect(release["recipe"] == .object([
            "version": .int(1), "status": .string("draft"), "current_version": .int(2),
        ]))
        #expect(try await service.plan(["release": id]).release["recipe_version"] == .int(2))
    }

    @Test func aRefusedRecipeSavesNothing() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        #expect(await refusal { _ = try service.setRecipe(["repo": api, "recipe": .string("make deploy")]) }
            .contains("must be a JSON object"))
        #expect(await refusal { _ = try service.setRecipe(["repo": api]) }.contains("recipe is required"))
        #expect(!FileManager.default.fileExists(atPath: service.store.recipeURL("acme/api").path))
    }

    @Test func theLaneNamesTheReposThatShareIt() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        let deploys = try json(ReleaseRecipeFormatTests.deploys)
        _ = try service.setRecipe(["repo": .string("acme/infra"), "recipe": deploys])
        _ = try service.setRecipe(["repo": .string("acme/.github"), "recipe": deploys])
        _ = try service.setRecipe(["repo": .string("acme/site"), "recipe": json(ReleaseRecipeFormatTests.publishes)])
        #expect(try service.setRecipe(["repo": api, "recipe": deploys]).strings("lane_shared_with")
            == ["acme/.github", "acme/infra"])
        // One that can't be read may share it too.
        try Data("{".utf8).write(to: service.store.recipeURL("acme/infra"))
        let shown = try service.recipe(["repo": api])
        #expect(shown.strings("lane_shared_with") == ["acme/.github"])
        #expect(shown.strings("warnings").contains { $0.contains("the recipe of acme/infra can't be read") })
    }

    @Test func aRecipeNothingCanCheckSaysSo() async throws {
        let repo = try await ReleaseFixture()
        guard case .object(var recipe) = try json(ReleaseRecipeFormatTests.deploys) else { return }
        recipe["live"] = nil
        let saved = try repo.service().setRecipe(["repo": api, "recipe": .object(recipe)])
        #expect(saved.strings("warnings").first?.contains("session's agent") == true)
    }

    /// A command written into the file by hand gets no further than one in a
    /// draft, and a damaged recipe is reported and never replaced.
    @Test func aRecipeFileEditedByHandIsCheckedToo() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        _ = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.deploys)])
        let url = service.store.recipeURL("acme/api")
        let edited = try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: "\"github_job\"", with: "\"shell\"")
        try Data(edited.utf8).write(to: url)

        #expect(await refusal { _ = try service.recipe(["repo": api]) }.contains("api.json.corrupt"))
        #expect(await refusal {
            _ = try service.setRecipe(["repo": api, "recipe": json(ReleaseRecipeFormatTests.deploys)])
        }.contains("Crow won't start over"))
        #expect(await refusal { _ = try await service.plan(["release": .string("acme/api@v0.6.0")]) }.contains("recipe"))
        let unreadable = try service.list([:]).list("unreadable")
        #expect(unreadable.map { $0["what"] } == [.string("recipe")])
        #expect(try service.list(["repo": .string("acme/web")]).list("unreadable").isEmpty)
    }
}
