import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// `crowd` pushing an approved tag (crow#2018, ADR 0046): real git, to a bare
/// repo in a temp folder.
/// One at a time: each test runs git many times, and dozens at once starve the
/// tests that measure time.
@Suite(.serialized) struct ReleaseTagTests {
    private typealias Fixture = ApprovalFixture

    /// Approved, with the countdown waiting.
    private func counting() async throws -> Fixture {
        let fixture = try await Fixture()
        try await fixture.ready()
        fixture.blocking = true
        #expect(try await fixture.approve("tag")["approved"] == true)
        try await fixture.counting()
        return fixture
    }

    private func finished(_ fixture: Fixture) async {
        fixture.letGo()
        await fixture.tagger.idle()
    }

    /// Someone else's tag, from another clone.
    private func tagElsewhere(_ fixture: Fixture, at commit: String, annotated: Bool = false) async throws {
        try await fixture.repo.git(fixture.repo.work, ["tag"] + (annotated ? ["-a", "-m", "x"] : []) + ["v0.6.0", commit])
        try await fixture.repo.git(fixture.repo.work, "push", "--quiet", "origin", "refs/tags/v0.6.0")
    }

    // MARK: The push

    @Test func anApprovedTagIsPushedOnceAtItsCommitAfterTenSeconds() async throws {
        let fixture = try await counting()
        #expect(fixture.pushState == "counting" && fixture.sleeps == [10])
        #expect(fixture.approvals["push"]?.objectValue?["seconds_left"] == 10)
        #expect(fixture.card["headline"] == "Approved. Tagging in a few seconds")
        #expect(try await fixture.tag() == nil && fixture.pushes.isEmpty, "nothing goes before the time is up")

        await finished(fixture)
        let record = fixture.record
        #expect(try await fixture.tag() == record.commit)
        #expect(fixture.pushes.count == 1)
        #expect(record.actions.map(\.outcome) == ["pushed"] && record.actions[0].approval == "tag-1")
        #expect(record.approvals.last?.items.first == "Push the tag v0.6.0 to acme/api, at \(record.commit)")
        #expect(fixture.pushState == "pushed" && fixture.offer("tag") == nil)
        #expect(record.messages?.last?.text.contains("Crow pushed the tag on T's approval") == true)
        #expect(await refusal { _ = try await fixture.service.plan(["release": Fixture.release]) }.contains("past planning"))
        // The clone has no tag of its own that a later push could send.
        #expect(try await fixture.repo.git(fixture.repo.clone, "tag", "--list", "v0.6.0").isEmpty)
    }

    @Test func thePushNamesOneRefAndCanOnlyCreateIt() async throws {
        let fixture = try await counting()
        await finished(fixture)
        let args = try #require(fixture.pushes.first), commit = fixture.record.commit
        #expect(args.filter { $0.contains("refs/tags/") } == [
            "--force-with-lease=refs/tags/v0.6.0:", "\(commit):refs/tags/v0.6.0",
        ])
        #expect(!args.contains { ["--force", "-f", "--delete", "-d", "--tags", "--mirror", "--all", "--follow-tags"].contains($0) || $0.hasPrefix("+") })
        #expect(args.contains("--no-follow-tags"))
    }

    @Test func aDoubleClickAndASecondDevicePushOnce() async throws {
        let fixture = try await Fixture()
        try await fixture.ready()
        fixture.blocking = true
        let offer = try #require(fixture.offer("tag"))
        let answers = try await withThrowingTaskGroup(of: [String: JSONValue].self) { group in
            for _ in 0..<6 { group.addTask { try await fixture.approve(offer) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(answers.count { $0["approved"] == true } == 1)
        try await fixture.counting()
        #expect(try await fixture.approve(offer)["approval"]?.objectValue?["state"] == "Counting down")
        await finished(fixture)
        #expect(try await fixture.approve(offer)["approval"]?.objectValue?["state"] == "Used: the tag was pushed")
        await fixture.tagger.idle()
        #expect(fixture.pushes.count == 1 && fixture.record.actions.count == 1)
    }

    // MARK: Cancelling

    @Test func aCancelInTimeTagsNothingAndTheTagCanBeApprovedAgain() async throws {
        let fixture = try await counting()
        let answer = try await fixture.service.cancelTag(["release": Fixture.release, "id": "tag-1"])
        #expect(answer["cancelled"] == true)
        await finished(fixture)
        #expect(try await fixture.tag() == nil && fixture.pushes.isEmpty && fixture.record.actions.isEmpty)
        #expect(fixture.note == "Nothing was tagged. Cancelled by T" && fixture.offerIDs.contains("tag-2"))
        // Again, from a page that still counted.
        #expect(try await fixture.service.cancelTag(["release": Fixture.release, "id": "tag-1"])["cancelled"] == true)

        try await fixture.approve("tag")
        await fixture.tagger.idle()
        #expect(try await fixture.tag() == fixture.record.commit)
        #expect(fixture.record.actions.map(\.approval) == ["tag-2"])
    }

    @Test func aCancelAfterThePushStartedIsTooLate() async throws {
        let fixture = try await counting()
        await finished(fixture)
        let answer = try await fixture.service.cancelTag(["release": Fixture.release, "id": "tag-1"])
        #expect(answer["cancelled"] == false && answer["refused"]?.stringValue?.contains("Too late") == true)
        #expect(await refusal { _ = try await fixture.service.stop(["release": Fixture.release, "stopped": true]) }.contains("too late to stop"))
        #expect(await refusal { _ = try await fixture.service.cancelTag(["release": Fixture.release, "id": "tag-9"]) }.contains("no approval tag-9"))
    }

    @Test func stoppingDuringTheCountdownTagsNothing() async throws {
        let fixture = try await counting()
        _ = try await fixture.service.stop(["release": Fixture.release, "stopped": true])
        await finished(fixture)
        #expect(try await fixture.tag() == nil && fixture.pushes.isEmpty)
    }

    // MARK: The last check

    @Test(arguments: ["hold", "question", "failed", "recipe", "move", "flag", "slept", "branch", "address", "offline"])
    func whatChangedDuringTheCountdownEndsTheApproval(_ what: String) async throws {
        let fixture = try await counting()
        let expected: String
        switch what {
        case "hold":
            _ = try fixture.service.hold(["release": Fixture.release, "reason": "Wait"])
            expected = "On hold: Wait"
            #expect(fixture.pushState == nil, "it ends at once, not when the time is up")
        case "question":
            _ = try fixture.service.ask(["release": Fixture.release, "question": "Now?"])
            expected = "Not answered: Now?"
        case "failed":
            try fixture.note("check", "CI on the commit", "failed")
            expected = "A check failed"
        case "recipe":
            let changed = Fixture.recipe.replacingOccurrences(of: "Builds and deploys", with: "Deploys")
            _ = try fixture.service.setRecipe(["repo": "acme/api", "recipe": try JSONDecoder().decode(JSONValue.self, from: Data(changed.utf8))])
            expected = "The recipe was version 1, and is now version 2"
        case "move":
            try await fixture.repo.commit("One more (#13)")
            try await fixture.repo.push()
            _ = try await fixture.service.plan(["release": Fixture.release, "commit": "main", "move": true])
            expected = "The commit was"
        case "flag":
            fixture.on = false
            expected = "The trial was turned off"
        case "slept":
            fixture.repo.now += 3600
            expected = "too old"
        case "branch":
            // Force-pushed away on origin.
            try await fixture.repo.git(fixture.repo.work, "push", "--quiet", "--force", "origin", "v0.5.0^{commit}:refs/heads/main")
            expected = "isn't on any branch"
        case "address":
            try await fixture.repo.git(fixture.repo.clone, "remote", "set-url", "--push", "origin", "https://github.com/acme/other.git")
            expected = "doesn't push to acme/api alone"
        default:
            fixture.repo.beforeGit = { if $0.first == "ls-remote" { throw ReleaseError("offline") } }
            expected = "GitHub couldn't be read"
        }
        await finished(fixture)
        #expect(try await fixture.tag() == nil && fixture.pushes.isEmpty && fixture.record.actions.isEmpty)
        let ended = try #require(fixture.record.approvals.last { $0.kind == "tag" }?.ended)
        #expect(ended.why.contains(expected) && ended.by == nil, "\(ended.why)")
    }

    @Test(arguments: [60, 600])
    func aSlowFetchHasItsOwnLimit(_ seconds: TimeInterval) async throws {
        let fixture = try await counting()
        fixture.repo.beforeGit = { if $0.first == "fetch" { fixture.repo.now += seconds } }
        await finished(fixture)
        #expect((try await fixture.tag() != nil) == (seconds == 60))
        let why = fixture.record.approvals.last?.ended?.why
        #expect(why == (seconds == 60 ? nil : "Looking at GitHub before the push took too long. Approve it again"))
    }

    @Test func mainMovingOnDoesntStopTheTag() async throws {
        let fixture = try await counting()
        try await fixture.repo.commit("Merged meanwhile (#14)")
        try await fixture.repo.push()
        await finished(fixture)
        #expect(try await fixture.tag() == fixture.record.commit)
    }

    // MARK: A tag that is there already

    @Test(arguments: [false, true])
    func aTagSomeoneElsePushedFirstIsFollowed(_ annotated: Bool) async throws {
        let fixture = try await counting()
        try await tagElsewhere(fixture, at: fixture.record.commit, annotated: annotated)
        await finished(fixture)
        #expect(fixture.pushes.isEmpty && fixture.record.actions.map(\.outcome) == ["outside"])
        #expect(fixture.note == "Tagged outside this card" && fixture.offer("tag") == nil)
    }

    @Test func aTagThatAppearsBetweenTheCheckAndThePushIsFollowed() async throws {
        let fixture = try await counting()
        let commit = fixture.record.commit
        fixture.onPush = { real in
            try await self.tagElsewhere(fixture, at: commit)
            return try await real()
        }
        await finished(fixture)
        #expect(fixture.record.actions.map(\.outcome) == ["outside"] && fixture.note == "Tagged outside this card")
    }

    @Test(arguments: [false, true])
    func aTagAtAnotherCommitIsLeftWhereItIsAndSaid(_ late: Bool) async throws {
        let fixture = try await counting()
        let other = try await fixture.repo.head("v0.5.0")
        if late {
            fixture.onPush = { real in
                try await self.tagElsewhere(fixture, at: other)
                return try await real()
            }
        } else {
            try await tagElsewhere(fixture, at: other)
        }
        await finished(fixture)
        #expect(try await fixture.tag() == other, "never moved")
        #expect(fixture.record.actions.map(\.outcome) == ["elsewhere"])
        #expect(fixture.note?.contains("and not at the approved commit") == true && fixture.offer("tag") == nil)
        #expect(fixture.record.messages?.last?.text.contains("Stop, and look into it") == true)
    }

    @Test func aTagPushedByHandWithoutAnyClickIsSaidToo() async throws {
        let fixture = try await Fixture()
        try fixture.store.transaction { store in
            var record = try store.record(try ReleaseID("acme/api@v0.6.0"))!
            record.watch = ReleaseWatch(at: fixture.repo.now, state: .tagged, detail: "")
            record.watch?.tag = .init(commit: record.commit, seenAt: fixture.repo.now)
            try store.save(record)
        }
        #expect(fixture.note == "Tagged outside this card")
    }

    // MARK: A lost reply

    @Test func aPushWhoseReplyWasLostIsFoundOnGitHub() async throws {
        let fixture = try await counting()
        fixture.onPush = { real in
            _ = try await real()
            throw ReleaseError("git push didn't answer within 60s")
        }
        await finished(fixture)
        #expect(fixture.record.actions.map(\.outcome) == ["pushed"] && fixture.pushes.count == 1)
        #expect(fixture.record.actions[0].detail?.contains("gave no clear answer") == true)
    }

    /// The connection drops once GitHub has the tag. Git then exits with a
    /// status, and doesn't throw. The hook kills the server's process.
    @Test(arguments: ["after", "before"])
    func aPushWhoseConnectionDroppedIsLookedForAndIsntSomeoneElses(_ when: String) async throws {
        let fixture = try await counting()
        let hook = fixture.repo.origin + "/hooks/" + (when == "after" ? "post-receive" : "pre-receive")
        try Data("#!/bin/sh\nkill -9 $PPID\n".utf8).write(to: URL(fileURLWithPath: hook))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        fixture.onPush = { real in
            let push = try await real()
            #expect(push.status != 0 && !ReleaseTagger.isRejection(push.stdout, "refs/tags/v0.6.0"))
            return push
        }
        await finished(fixture)
        #expect(fixture.pushes.count == 1)
        if when == "after" {
            #expect(try await fixture.tag() == fixture.record.commit)
            #expect(fixture.record.actions.map(\.outcome) == ["pushed"] && fixture.note == nil)
            #expect(fixture.record.messages?.last?.text.contains("Crow pushed the tag on T's approval") == true)
        } else {
            #expect(fixture.record.actions.map(\.outcome) == ["not_pushed"])
            #expect(fixture.sleeps.dropFirst().reduce(0, +) >= 90, "it may still have been on its way")
            #expect(fixture.note?.contains("git push said: ") == true, "\(fixture.note ?? "")")
        }
    }

    @Test(arguments: ["", "!\tabc:refs/tags/v0.6.0\t[remote failure] (remote failed to report status)\n"])
    func aTagThatLandsAMomentAfterTheConnectionDroppedIsCrowsOwn(_ stdout: String) async throws {
        let fixture = try await counting()
        let commit = fixture.record.commit
        fixture.onPush = { _ in
            let looks = Looks()
            fixture.repo.beforeGit = { args in
                guard args.first == "ls-remote", looks.next() == 3 else { return }
                #expect(fixture.pushState == "pushing" && fixture.offer("tag") == nil)
                #expect(await refusal { _ = try await fixture.service.plan(["release": Fixture.release]) }.contains("past planning"))
                try await self.tagElsewhere(fixture, at: commit)
            }
            return .init(status: 128, stdout: stdout, stderr: "fatal: the remote end hung up unexpectedly")
        }
        await finished(fixture)
        #expect(fixture.record.actions.map(\.outcome) == ["pushed"] && fixture.pushes.count == 1)
    }

    private final class Looks: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    @Test func aPushThatNeverArrivedAsksTheOperatorAgain() async throws {
        let fixture = try await counting()
        fixture.onPush = { _ in throw ReleaseError("git push didn't answer within 60s") }
        await finished(fixture)
        #expect(fixture.record.actions.map(\.outcome) == ["not_pushed"] && fixture.pushes.count == 1, "never pushed again by itself")
        #expect(fixture.sleeps.dropFirst().reduce(0, +) >= 90, "it may still have been on its way")
        #expect(fixture.offerIDs.contains("tag-2") && fixture.card["waits_on_you"] != .null)
        fixture.onPush = nil
        try await fixture.approve("tag")
        await fixture.tagger.idle()
        #expect(try await fixture.tag() == fixture.record.commit)
    }

    @Test func aPushGitHubRefusedSaysWhy() async throws {
        let fixture = try await counting()
        let hook = fixture.repo.origin + "/hooks/pre-receive"
        try Data("#!/bin/sh\necho 'tags are protected' >&2\nexit 1\n".utf8).write(to: URL(fileURLWithPath: hook))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        await finished(fixture)
        #expect(fixture.record.actions.map(\.outcome) == ["not_pushed"])
        #expect(fixture.note?.contains("tags are protected") == true, "\(fixture.note ?? "")")
        #expect(fixture.offerIDs.contains("tag-2"))
    }

    @Test func whileGitHubCantBeAskedNothingIsOfferedAndItAsksUntilItCan() async throws {
        let fixture = try await counting()
        fixture.onPush = { real in
            _ = try await real()
            fixture.repo.beforeGit = { args in
                guard args.first == "ls-remote" else { return }
                if fixture.sleeps.count >= 4 { return }
                #expect(fixture.pushState == "pushing" && fixture.offer("tag") == nil)
                throw ReleaseError("offline")
            }
            throw ReleaseError("connection reset")
        }
        await finished(fixture)
        #expect(fixture.record.actions.map(\.outcome) == ["pushed"] && fixture.pushes.count == 1)
    }

    // MARK: A restart

    @Test func aRestartDuringTheCountdownPushesNothingAndAsksAgain() async throws {
        let fixture = try await counting()
        await fixture.restart()
        await fixture.tagger.idle()
        #expect(try await fixture.tag() == nil && fixture.pushes.isEmpty)
        #expect(fixture.record.approvals.last?.ended?.why.contains("Crow stopped before") == true)
        #expect(fixture.offerIDs.contains("tag-2") && fixture.card["waits_on_you"] != .null)
    }

    /// The entry is written, and Crow stopped before it heard how the push ended.
    @Test(arguments: ["right", "missing", "elsewhere"])
    func aRestartAfterTheEntryLooksForTheTag(_ found: String) async throws {
        let fixture = try await Fixture()
        try await fixture.ready()
        let commit = fixture.record.commit
        let shown = try ReleaseShown(json: fixture.offer("tag")?["shown"])
        try fixture.store.transaction { store in
            var record = try store.record(try ReleaseID("acme/api@v0.6.0"))!
            record.approvals.append(ReleaseApproval(
                id: "tag-1", kind: .tag, by: "T", at: fixture.repo.now, commit: commit, recipeVersion: 1, shown: shown))
            record.actions = [ReleaseAction(id: "a1", kind: "tag", approval: "tag-1", startedAt: fixture.repo.now)]
            try store.save(record)
        }
        switch found {
        case "right": try await tagElsewhere(fixture, at: commit)
        case "elsewhere": try await tagElsewhere(fixture, at: try await fixture.repo.head("v0.5.0"))
        default: break
        }
        await fixture.restart()
        await fixture.tagger.idle()
        #expect(fixture.pushes.isEmpty, "a restart never pushes")
        let outcomes = ["right": "pushed", "missing": "not_pushed", "elsewhere": "elsewhere"]
        #expect(fixture.record.actions.map(\.outcome) == [outcomes[found]])
        #expect(fixture.offerIDs.contains("tag-2") == (found == "missing"))
    }

    @Test func aRestartAfterItEndedChangesNothing() async throws {
        let fixture = try await counting()
        await finished(fixture)
        let before = fixture.record
        await fixture.restart()
        await fixture.tagger.idle()
        #expect(fixture.record == before && fixture.pushes.count == 1)
    }

    // MARK: git's words

    @Test func theLineOfTheTagIsReadAndNoOther() {
        let ref = "refs/tags/v1"
        #expect(ReleaseTagger.flag("To x\n*\tabc:refs/tags/v1\t[new tag]\nDone\n", ref) == "*")
        #expect(ReleaseTagger.flag("To x\n!\tabc:refs/tags/v1\t[rejected] (already exists)\n", ref) == "!")
        #expect(ReleaseTagger.flag("To x\n*\tabc:refs/tags/v12\t[new tag]\n", ref) == nil)
        #expect(ReleaseTagger.flag("", ref) == nil)
    }

    @Test func onlyAPlainNoIsARefusal() {
        for (said, no) in [
            ("[rejected] (stale info)", true), ("[remote rejected] (pre-receive hook declined)", true),
            ("[remote failure] (remote failed to report status)", false), ("[something new]", false),
        ] {
            #expect(ReleaseTagger.isRejection("To x\n!\tabc:refs/tags/v1\t\(said)\nDone\n", "refs/tags/v1") == no, "\(said)")
        }
        #expect(!ReleaseTagger.isRejection("*\tabc:refs/tags/v1\t[new tag]\n", "refs/tags/v1"))
    }

    @Test func onlyThisRepoOnGitHubIsPushedTo() {
        let isRepo = ReleaseTagger.IO.live().isRepo
        #expect(isRepo("git@github.com:Acme/API.git", "acme/api") && isRepo("https://github.com/acme/api", "acme/api"))
        for url in ["git@github.com:acme/web.git", "https://gitlab.com/acme/api", "/tmp/acme/api", "https://github.com.evil.test/acme/api"] {
            #expect(!isRepo(url, "acme/api"), "\(url)")
        }
    }
}
