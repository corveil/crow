import Foundation
import Testing
import ArgumentParser
@testable import CrowCLILib

/// crow#1823: `crow spawn-child` and `crow defaults set --max-live-children`.
/// crow#1831: `--no-notify`, `--child-notice-minutes`, and `--with-children`
/// on `interrupt` and `set-status`.

private let caller = "6F9619FF-8B86-D011-B42D-00C04FC964FF"

private func spawnChildParseError(_ args: [String]) -> String {
    do {
        _ = try SpawnChild.parse(args)
        return ""
    } catch {
        return SpawnChild.message(for: error)
    }
}

@Test func spawnChildSendsATaskWithTheCallingSessionAsParent() throws {
    let cmd = try SpawnChild.parse(["--repo", "crow", "--task", "Bump the SDK", "--base-branch", "release/2.4"])
    #expect(cmd.sentParams(environment: ["CROW_SESSION_ID": caller]) == [
        "parent_session_id": .string(caller), "repo": .string("crow"), "task": .string("Bump the SDK"),
        "base_branch": .string("release/2.4"),
    ])
    // Outside a Crow session, or with a stale value: no parent is sent.
    #expect(cmd.sentParams(environment: [:])["parent_session_id"] == nil)
    #expect(cmd.sentParams(environment: ["CROW_SESSION_ID": "stale"])["parent_session_id"] == nil)
}

@Test func spawnChildSendsAPRAndAnExplicitParentWins() throws {
    let parent = "A1B2C3D4-E5F6-7890-ABCD-EF1234567890"
    let cmd = try SpawnChild.parse([
        "--pr", "https://github.com/corveil/crow/pull/1870", "--parent", parent, "--workspace", "Corveil",
        "--name", "crow-pr-1870",
    ])
    #expect(cmd.sentParams(environment: ["CROW_SESSION_ID": caller]) == [
        "parent_session_id": .string(parent), "pr_url": .string("https://github.com/corveil/crow/pull/1870"),
        "workspace": .string("Corveil"), "name": .string("crow-pr-1870"), "notify_takeover": .bool(true),
    ])
}

/// crow#1833: a Manager or the operator accepting an offer for another
/// session asks crowd to tell that session's agent about a takeover; a
/// session naming itself as the parent reads the warning itself.
@Test func spawnChildAsksCrowdToTellAParentThatDidntRunIt() throws {
    let pr = "https://github.com/corveil/crow/pull/1870"
    let other = try SpawnChild.parse(["--pr", pr, "--parent", "A1B2C3D4-E5F6-7890-ABCD-EF1234567890"])
    #expect(other.sentParams(environment: ["CROW_SESSION_ID": caller])["notify_takeover"] == .bool(true))
    // The Manager's own id, and a terminal outside any session.
    #expect(other.sentParams(environment: ["CROW_SESSION_ID": "00000000-0000-0000-0000-000000000000"])["notify_takeover"]
        == .bool(true))
    #expect(other.sentParams(environment: [:])["notify_takeover"] == .bool(true))

    let itself = try SpawnChild.parse(["--pr", pr, "--parent", caller.lowercased()])
    #expect(itself.sentParams(environment: ["CROW_SESSION_ID": caller])["notify_takeover"] == nil)
    let defaulted = try SpawnChild.parse(["--pr", pr])
    #expect(defaulted.sentParams(environment: ["CROW_SESSION_ID": caller])["notify_takeover"] == nil)
}

@Test func spawnChildNeedsExactlyOneOfTaskOrPR() {
    #expect(spawnChildParseError([]).contains("--repo and --task"))
    #expect(spawnChildParseError(["--task", "x"]).contains("--task needs --repo"))
    #expect(spawnChildParseError(["--repo", "crow", "--task", "x", "--pr", "https://github.com/a/b/pull/1"])
        .contains("not both"))
    #expect(spawnChildParseError(["--pr", "https://github.com/a/b/pull/1", "--repo", "b"]).contains("--repo goes with --task"))
    #expect(spawnChildParseError(["--pr", "https://github.com/a/b/pull/1", "--base-branch", "main"])
        .contains("--base-branch goes with --task"))
    #expect(spawnChildParseError(["--repo", "crow", "--task", "x", "--parent", "me"]).contains("--parent must be"))
    #expect(spawnChildParseError(["--repo", "crow", "--task", "   "]).contains("--repo and --task"))
}

/// crow#1941: `--host` starts a session with no parent on the machine it
/// names: the session it runs in isn't made its parent.
@Test func spawnChildWithAHostSendsItAndNoParent() throws {
    let cmd = try SpawnChild.parse([
        "--host", "Mac mini", "--workspace", "Corveil", "--repo", "crow", "--task", "Bump the SDK",
    ])
    #expect(cmd.sentParams(environment: ["CROW_SESSION_ID": caller]) == [
        "host": .string("Mac mini"), "workspace": .string("Corveil"), "repo": .string("crow"),
        "task": .string("Bump the SDK"),
    ])
    #expect(spawnChildParseError(["--host", " ", "--workspace", "Corveil", "--repo", "crow", "--task", "x"])
        .contains("--host must not be blank"))
    #expect(spawnChildParseError([
        "--host", "auto", "--workspace", "Corveil", "--repo", "crow", "--task", "x", "--parent", caller,
    ]).contains("--host starts a session with no parent"))
    #expect(spawnChildParseError(["--host", "auto", "--workspace", "Corveil", "--pr", "https://github.com/a/b/pull/1"])
        .contains("--host goes with --repo and --task"))
    #expect(spawnChildParseError(["--host", "auto", "--repo", "crow", "--task", "x"]).contains("--host needs --workspace"))
}

@Test func defaultsSetTakesMaxLiveChildrenInRange() throws {
    let cmd = try DefaultsSet.parse(["--max-live-children", "8"])
    #expect(cmd.maxLiveChildren == 8)
    #expect(throws: (any Error).self) { _ = try DefaultsSet.parse(["--max-live-children", "0"]) }
    #expect(throws: (any Error).self) { _ = try DefaultsSet.parse(["--max-live-children", "51"]) }
}

@Test func spawnChildNoNotifyTurnsTheChildsNoticesOff() throws {
    let quiet = try SpawnChild.parse(["--repo", "crow", "--task", "x", "--no-notify"])
    #expect(quiet.sentParams(environment: ["CROW_SESSION_ID": caller])["notify"] == .bool(false))
    // Default on: nothing is sent, and crowd reads that as true.
    let chatty = try SpawnChild.parse(["--repo", "crow", "--task", "x"])
    #expect(chatty.sentParams(environment: ["CROW_SESSION_ID": caller])["notify"] == nil)
}

@Test func defaultsSetTakesChildNoticeMinutesInRange() throws {
    let cmd = try DefaultsSet.parse(["--child-notice-minutes", "30"])
    #expect(cmd.childNoticeMinutes == 30)
    #expect(throws: (any Error).self) { _ = try DefaultsSet.parse(["--child-notice-minutes", "0"]) }
    #expect(throws: (any Error).self) { _ = try DefaultsSet.parse(["--child-notice-minutes", "1441"]) }
}

@Test func interruptWithChildrenAsksCrowdToStopThemToo() throws {
    #expect(try Interrupt.parse(["--session", caller, "--with-children"]).params == [
        "session_id": .string(caller), "with_children": .bool(true),
    ])
    #expect(try Interrupt.parse(["--session", caller]).params["with_children"] == nil)
}

@Test func setStatusWithChildrenGoesWithArchivedOnly() throws {
    #expect(try SetStatus.parse(["--session", caller, "archived", "--with-children"]).params == [
        "session_id": .string(caller), "status": .string("archived"), "with_children": .bool(true),
    ])
    #expect(try SetStatus.parse(["--session", caller, "archived"]).params["with_children"] == nil)
    #expect(throws: (any Error).self) { _ = try SetStatus.parse(["--session", caller, "paused", "--with-children"]) }
}
