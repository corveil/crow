import Foundation
import Testing
@testable import CrowPersistence
@testable import CrowCore

@Test func emptyStoreCreation() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    let data = store.data
    #expect(data.sessions.isEmpty)
    #expect(data.worktrees.isEmpty)
    #expect(data.links.isEmpty)
    #expect(data.terminals.isEmpty)
    #expect(data.todos == nil)
}

@Test func mutatePersistsToFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    let session = Session(name: "persist-test")
    store.mutate { data in
        data.sessions.append(session)
    }

    // Create a new store from the same directory — data should survive
    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.sessions.count == 1)
    #expect(reloaded.data.sessions.first?.name == "persist-test")
    #expect(reloaded.data.sessions.first?.id == session.id)
}

@Test func concurrentMutatesAreConsistent() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    let iterations = 50

    // Dispatch concurrent mutates that each append a session
    let group = DispatchGroup()
    for i in 0..<iterations {
        group.enter()
        DispatchQueue.global().async {
            store.mutate { data in
                data.sessions.append(Session(name: "session-\(i)"))
            }
            group.leave()
        }
    }
    group.wait()

    #expect(store.data.sessions.count == iterations)

    // Verify file on disk is also consistent
    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.sessions.count == iterations)
}

// Guards the lock-scope + write-coalescing change (#304): the in-memory data
// lock is released before the disk write, but writes must still land in
// mutation order and the newest snapshot must win. A stale snapshot winning
// would leave the on-disk state internally inconsistent across fields.
@Test func concurrentMutatesAcrossFieldsAreConsistent() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    let iterations = 100

    let group = DispatchGroup()
    for i in 0..<iterations {
        group.enter()
        DispatchQueue.global().async {
            // Each mutate appends to two different arrays. The newest snapshot
            // always reflects every prior mutation, so the final on-disk state
            // must carry equal counts for both — never a torn write where one
            // array advanced but the other did not.
            store.mutate { data in
                data.sessions.append(Session(name: "s-\(i)"))
                data.links.append(SessionLink(
                    sessionID: UUID(), label: "l-\(i)",
                    url: "https://example.com/\(i)", linkType: .pr
                ))
            }
            group.leave()
        }
    }
    group.wait()

    #expect(store.data.sessions.count == iterations)
    #expect(store.data.links.count == iterations)

    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.sessions.count == iterations)
    #expect(reloaded.data.links.count == iterations)
}

// Regression guard for #728: two *distinct* writers race on the ONE shared
// instance — one appends sessions (the `SessionService` role), the other
// appends links (the `IssueTracker` role). Each touches only its own
// collection, mirroring the real race where an IssueTracker refresh wrote a
// link while a session was being created. Before the fix, IssueTracker used a
// throwaway `JSONStore()` whose stale full-store snapshot dropped the session;
// with a single shared instance, `lock` + `writeSeq` serialize both writers
// and every session must survive on disk.
@Test func concurrentSessionAndLinkWritersLoseNoSession() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    let count = 200
    let expectedSessions = count / 2

    DispatchQueue.concurrentPerform(iterations: count) { i in
        if i.isMultiple(of: 2) {
            // SessionService role: create a session.
            store.mutate { $0.sessions.append(Session(name: "s-\(i)")) }
        } else {
            // IssueTracker role: append a PR link (formerly a throwaway write).
            store.mutate {
                $0.links.append(SessionLink(
                    sessionID: UUID(), label: "PR #\(i)",
                    url: "https://example.com/\(i)", linkType: .pr
                ))
            }
        }
    }

    #expect(store.data.sessions.count == expectedSessions)

    // No session may be lost after a reload from disk either.
    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.sessions.count == expectedSessions)
    #expect(reloaded.data.links.count == count - expectedSessions)
}

// The final mutation in a rapid burst must always be the one persisted —
// write coalescing may drop intermediate snapshots but never the latest (#304).
@Test func lastMutationInBurstIsPersisted() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    for i in 0..<200 {
        store.mutate { data in
            data.sessions.append(Session(name: "burst-\(i)"))
        }
    }

    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.sessions.count == 200)
    #expect(reloaded.data.sessions.last?.name == "burst-199")
}

@Test func corruptFileCreatesBackup() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let storeFile = dir.appendingPathComponent("store.json")
    try "not valid json{{{".write(to: storeFile, atomically: true, encoding: .utf8)

    // Init should detect corruption, create backup, and start fresh
    let store = JSONStore(directory: dir)
    #expect(store.data.sessions.isEmpty)

    // Backup file should exist
    let backupFile = dir.appendingPathComponent("store.json.bak")
    #expect(FileManager.default.fileExists(atPath: backupFile.path))

    // Backup should contain the original corrupt content
    let backupContent = try String(contentsOf: backupFile, encoding: .utf8)
    #expect(backupContent == "not valid json{{{")
}

@Test func filePermissionsAreOwnerOnly() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    store.mutate { data in
        data.sessions.append(Session(name: "perm-test"))
    }

    let storeFile = dir.appendingPathComponent("store.json")
    let attributes = try FileManager.default.attributesOfItem(atPath: storeFile.path)
    let permissions = attributes[.posixPermissions] as? Int
    #expect(permissions == 0o600)
}

@Test func roundTripAllModelTypes() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let sessionID = UUID()
    let session = Session(id: sessionID, name: "round-trip")
    let worktree = SessionWorktree(
        sessionID: sessionID, repoName: "crow", repoPath: "/path/to/crow",
        worktreePath: "/path/to/worktree", branch: "feature/test"
    )
    let link = SessionLink(
        sessionID: sessionID, label: "Issue", url: "https://github.com/org/repo/issues/1",
        linkType: .ticket
    )
    let terminal = SessionTerminal(
        sessionID: sessionID, name: "Claude Code", cwd: "/path/to/worktree",
        command: nil, isManaged: true
    )

    let store = JSONStore(directory: dir)
    store.mutate { data in
        data.sessions.append(session)
        data.worktrees.append(worktree)
        data.links.append(link)
        data.terminals.append(terminal)
    }

    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.sessions.count == 1)
    #expect(reloaded.data.worktrees.count == 1)
    #expect(reloaded.data.links.count == 1)
    #expect(reloaded.data.terminals.count == 1)

    let rt = reloaded.data.terminals.first!
    #expect(rt.name == "Claude Code")
    #expect(rt.isManaged == true)
    #expect(rt.sessionID == sessionID)

    let rw = reloaded.data.worktrees.first!
    #expect(rw.branch == "feature/test")

    let rl = reloaded.data.links.first!
    #expect(rl.linkType == .ticket)
    #expect(rl.label == "Issue")
}

// MARK: - CROW-508 store backward compat

@Test func storeDataIgnoresLegacyIssueTrackerStateBlob() throws {
    // CROW-508 removed `issueTrackerState` (and `PersistedIssueTrackerState`,
    // `EmittedTransitionMeta`, etc.) — the stateless "needs refine" rule
    // derives the answer from the PR on every poll, so no cross-restart
    // state is needed. Older `store.json` files still carry the blob; the
    // decoder must ignore the unknown key rather than failing and falling
    // back to the corrupt-store backup path.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let legacyJSON = """
    {
      "sessions": [],
      "worktrees": [],
      "links": [],
      "terminals": [],
      "issueTrackerState": {
        "previousPRStatus": {},
        "emittedTransitionKeys": [],
        "emittedTransitionMeta": {}
      }
    }
    """
    try legacyJSON.data(using: .utf8)!.write(to: dir.appendingPathComponent("store.json"))

    let store = JSONStore(directory: dir)
    #expect(store.data.sessions.isEmpty)
    #expect(store.data.worktrees.isEmpty)
}

@Test func storeDataDecodesWithoutIssueTrackerStateField() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let legacyJSON = """
    {
      "sessions": [],
      "worktrees": [],
      "links": [],
      "terminals": []
    }
    """
    try legacyJSON.data(using: .utf8)!.write(to: dir.appendingPathComponent("store.json"))

    let store = JSONStore(directory: dir)
    #expect(store.data.sessions.isEmpty)
}

// MARK: - Analytics snapshots (#690, ADR 0008)

// The ticket's headline requirement: a persisted end-of-session snapshot
// survives a simulated relaunch (new store instance over the same directory).
@Test func analyticsSnapshotsRoundTripAcrossReload() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let sessionID = UUID()
    // Whole-second date: the store encodes dates as ISO8601 (no sub-second).
    let snapshot = SessionAnalyticsSnapshot(
        sessionID: sessionID,
        endedAt: Date(timeIntervalSince1970: 1_752_000_000),
        status: .completed,
        analytics: SessionAnalytics(
            totalCost: 4.2, inputTokens: 1_000, outputTokens: 2_000,
            activeTimeSeconds: 900, promptCount: 12
        )
    )

    let store = JSONStore(directory: dir)
    store.mutate { data in
        data.analyticsSnapshots = [sessionID.uuidString: snapshot]
    }

    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.analyticsSnapshots?[sessionID.uuidString] == snapshot)
}

// Optional-field backward compat, same contract as `hookStates`: an older
// store.json without the key must decode with the field nil, never trip the
// corrupt-store backup path.
@Test func storeDataDecodesWithoutAnalyticsSnapshotsField() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let legacyJSON = """
    {
      "sessions": [],
      "worktrees": [],
      "links": [],
      "terminals": []
    }
    """
    try legacyJSON.data(using: .utf8)!.write(to: dir.appendingPathComponent("store.json"))

    let store = JSONStore(directory: dir)
    #expect(store.data.analyticsSnapshots == nil)
    #expect(store.data.sessions.isEmpty)
}

// `SessionService.persistState()` rewrites the live-state fields wholesale on
// quit; snapshots are not part of live AppState and must survive that rewrite.
@Test func liveStateRewriteDoesNotClobberAnalyticsSnapshots() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let sessionID = UUID()
    let snapshot = SessionAnalyticsSnapshot(
        sessionID: sessionID,
        endedAt: Date(timeIntervalSince1970: 1_752_000_000),
        status: .archived,
        analytics: SessionAnalytics(promptCount: 3)
    )

    let store = JSONStore(directory: dir)
    store.mutate { data in
        data.analyticsSnapshots = [sessionID.uuidString: snapshot]
    }

    // Mirror persistState: rewrite every live-state field, touch nothing else.
    store.mutate { data in
        data.sessions = [Session(name: "fresh")]
        data.worktrees = []
        data.links = []
        data.terminals = []
        data.hookStates = [:]
    }

    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.analyticsSnapshots?[sessionID.uuidString] == snapshot)
    #expect(reloaded.data.sessions.count == 1)
}

// MARK: - Manager rollup back-compat (CROW-983)

/// A `store.json` written before CROW-983 must keep decoding. `StoreData`
/// decoding is all-or-nothing — `JSONStore.init` catches any throw by copying
/// the file to `store.json.bak` and resetting to an empty store — so a
/// non-optional field added to `ManagerWeeklyUsage` would not lose the
/// scorecard, it would lose the user's **sessions**. This pins that the new
/// `sessionID`/`compactionCount` fields stayed optional.
@Test func preCROW983ManagerRollupStillDecodes() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    // Verbatim pre-CROW-983 shape: bare "yyyy-MM-dd" key, a rollup with only
    // weekStart + analytics, and a session that must survive alongside it.
    let legacy = """
    {
      "sessions": [
        {"id": "11111111-1111-1111-1111-111111111111", "name": "keep-me",
         "status": "active", "kind": "work",
         "createdAt": "2026-07-13T00:00:00Z", "updatedAt": "2026-07-13T00:00:00Z"}
      ],
      "worktrees": [], "links": [], "terminals": [],
      "managerUsageWeekly": {
        "2026-07-13": {
          "weekStart": "2026-07-13T00:00:00Z",
          "analytics": {
            "totalCost": 4.25, "inputTokens": 900, "outputTokens": 0,
            "cacheReadTokens": 0, "cacheCreationTokens": 0,
            "activeTimeSeconds": 1800, "linesAdded": 0, "linesRemoved": 0,
            "commitCount": 0, "promptCount": 7, "toolCallCount": 0,
            "apiRequestCount": 0, "apiErrorCount": 0
          }
        }
      }
    }
    """
    try Data(legacy.utf8).write(to: dir.appendingPathComponent("store.json"))

    let store = JSONStore(directory: dir)

    // The decode succeeded rather than falling back to an empty store.
    #expect(store.data.sessions.count == 1)
    #expect(store.data.sessions.first?.name == "keep-me")
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("store.json.bak").path))

    let rollup = try #require(store.data.managerUsageWeekly?["2026-07-13"])
    #expect(rollup.analytics.promptCount == 7)
    #expect(rollup.analytics.totalCost == 4.25)
    // Absent in the old shape ⇒ nil, which the DTO resolves to the primary
    // Manager and reads as "never counted" respectively.
    #expect(rollup.sessionID == nil)
    #expect(rollup.compactionCount == nil)
}

// MARK: - reload() conflict-awareness (CROW-1301)

// reload() must NOT re-adopt (or report a change for) a file this store itself
// just wrote. The daemon's store-mtime poll can't tell its own writes from an
// external one, so it fires reload() on every write; if reload adopted our own
// write it would drive a `reseed` that — mid-burst, reading the pre-save window
// of an in-flight mutate — dropped a just-registered worktree from AppState
// (the lost `list-worktrees` row in CROW-1301). A settled self-write must read
// back as "nothing to adopt".
@Test func reloadSkipsOurOwnWrite() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    let sessionID = UUID()
    store.mutate { $0.sessions.append(Session(id: sessionID, name: "s")) }
    store.mutate {
        $0.worktrees.append(SessionWorktree(
            sessionID: sessionID, repoName: "crow", repoPath: "/repo",
            worktreePath: "/repo/wt", branch: "feature/crow-1301"))
    }

    // Our own committed write → no external change to adopt, and the snapshot is
    // left exactly as we wrote it.
    #expect(store.reload() == false)
    #expect(store.data.worktrees.count == 1)
    #expect(store.data.worktrees.first?.branch == "feature/crow-1301")
    // Idempotent: a second reload still finds nothing to adopt.
    #expect(store.reload() == false)
    #expect(store.data.worktrees.count == 1)
}

// The flip side: reload() must still adopt a write made by a DIFFERENT process
// (a hand edit, or a second writer) so the cross-process live-reload the poll
// exists for keeps working. A foreign write changes the file's (mtime, size)
// signature, which is how reload tells it apart from its own.
@Test func reloadAdoptsExternalWrite() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = JSONStore(directory: dir)
    store.mutate { $0.sessions.append(Session(name: "ours")) }
    #expect(store.data.sessions.count == 1)

    // Simulate a second writer replacing store.json with more content (so the
    // size — and thus the signature — differs from our last write).
    var external = StoreData()
    external.sessions = [Session(name: "ours"), Session(name: "theirs")]
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(external).write(to: dir.appendingPathComponent("store.json"), options: .atomic)

    #expect(store.reload() == true)
    #expect(store.data.sessions.count == 2)
    #expect(store.data.sessions.contains { $0.name == "theirs" })
}

// crow#1812: a store written before the attention record (no `attention` on
// its sessions, no `attentionSnapshots`) loads with neither, and never trips
// the corrupt-store backup path.
@Test func storeDataDecodesWithoutAttentionFields() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let legacyJSON = """
    {
      "sessions": [{"id": "8B0C3D2E-1111-4222-8333-944455556666", "name": "w", "status": "active",
                    "createdAt": "2026-12-01T10:00:00Z", "updatedAt": "2026-12-01T10:00:00Z"}],
      "worktrees": [],
      "links": [],
      "terminals": []
    }
    """
    try legacyJSON.data(using: .utf8)!.write(to: dir.appendingPathComponent("store.json"))

    let store = JSONStore(directory: dir)
    #expect(store.data.sessions.count == 1)
    #expect(store.data.sessions.first?.attention == nil)
    #expect(store.data.attentionSnapshots == nil)
}

// crow#1812: a session's attention record and its durable snapshot survive a
// relaunch (a new store over the same directory).
@Test func attentionRoundTripsAcrossReload() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    // Whole-second dates: the store encodes dates as ISO8601.
    var record = SessionAttention(kickoffAt: Date(timeIntervalSince1970: 1_800_000_000))
    record.addTouch(.answer, viaMCP: true, at: Date(timeIntervalSince1970: 1_800_000_060))
    record.openAsk("request:claude:toolu_1", at: Date(timeIntervalSince1970: 1_800_000_120))
    var session = Session(name: "w", agentRuntime: .sdk, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                          updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
    session.attention = record
    let snapshot = try #require(SessionAttentionSnapshot(session, at: Date(timeIntervalSince1970: 1_800_000_200)))

    let store = JSONStore(directory: dir)
    store.mutate { data in
        data.sessions = [session]
        data.attentionSnapshots = [session.id.uuidString: snapshot]
    }

    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.sessions.first?.attention == record)
    #expect(reloaded.data.attentionSnapshots?[session.id.uuidString] == snapshot)
}

// Trial-flag overrides (crow#1810) are an optional `Session` field: a
// store.json written before them must decode with every session intact and
// no override, never trip the corrupt-store backup path (ADR 0008, CROW-983).
@Test func storeDataDecodesSessionsWrittenBeforeExperimentOverrides() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let legacyJSON = """
    {
      "sessions": [{"id": "6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11", "name": "old", "status": "active",
                    "createdAt": "2026-12-01T00:00:00Z", "updatedAt": "2026-12-01T00:00:00Z"}],
      "worktrees": [],
      "links": [],
      "terminals": []
    }
    """
    try legacyJSON.data(using: .utf8)!.write(to: dir.appendingPathComponent("store.json"))

    let store = JSONStore(directory: dir)
    #expect(store.data.sessions.map(\.name) == ["old"])
    #expect(store.data.sessions.first?.experimentOverrides == nil)

    store.mutate { $0.sessions[0].setExperimentOverride("sample.trial", true) }
    let reloaded = JSONStore(directory: dir)
    #expect(reloaded.data.sessions.first?.experimentOverrides == ["sample.trial": true])
}

// Sidebar session groups (crow#1826) are an optional `sessionGroups`
// collection. A store.json written before them decodes with no groups; one
// that has them round-trips; and an entry this build can't read is dropped,
// never the store (the corrupt-store backup would start it empty).
@Test func storeDataKeepsSessionGroupsAndDropsOnlyEntriesItCantRead() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let sessionID = "6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11"
    let groupID = "0C0FFEE0-0000-4000-8000-000000000001"
    let json = """
    {
      "sessions": [{"id": "\(sessionID)", "name": "old", "status": "active",
                    "createdAt": "2026-12-01T00:00:00Z", "updatedAt": "2026-12-01T00:00:00Z"}],
      "worktrees": [], "links": [], "terminals": [],
      "sessionGroups": {
        "groups": [
          {"id": "\(groupID)", "name": "Threads", "origin": "epic", "epicKey": "corveil/crow#1808",
           "createdAt": "2026-12-01T00:00:00Z"},
          {"id": "not-a-uuid", "name": "broken", "origin": "manual", "createdAt": "2026-12-01T00:00:00Z"},
          {"id": "0C0FFEE0-0000-4000-8000-000000000002", "name": "future", "origin": "someday",
           "createdAt": "2026-12-01T00:00:00Z"}
        ],
        "members": {
          "\(sessionID)": {"groupID": "\(groupID)", "placedBy": "epic"},
          "not-a-uuid": {"groupID": "\(groupID)", "placedBy": "epic"},
          "0C0FFEE0-0000-4000-8000-0000000000AA": {"placedBy": "nobody"}
        }
      }
    }
    """
    try json.data(using: .utf8)!.write(to: dir.appendingPathComponent("store.json"))

    let store = JSONStore(directory: dir)
    #expect(store.data.sessions.map(\.name) == ["old"], "the store itself decoded")
    let groups = try #require(store.data.sessionGroups)
    #expect(groups.groups.map(\.name) == ["Threads", "future"], "only the group with a bad id is dropped")
    #expect(groups.groups.first?.origin == .epic)
    // An origin or placement a later build added reads as manual: the group
    // and the record are kept, and no rule prunes or moves them.
    #expect(groups.groups.last?.origin == .manual)
    #expect(groups.members.count == 2)
    #expect(groups.groupID(for: UUID(uuidString: sessionID)!) == UUID(uuidString: groupID))
    #expect(groups.members[UUID(uuidString: "0C0FFEE0-0000-4000-8000-0000000000AA")!]
        == SessionGroupMembership(groupID: nil, placedBy: .manual))

    // Round trip: members are written as an object keyed by session id.
    store.mutate { $0.sessionGroups = groups }
    let raw = try String(contentsOf: dir.appendingPathComponent("store.json"), encoding: .utf8)
    #expect(raw.contains("\"\(sessionID)\""))
    #expect(JSONStore(directory: dir).data.sessionGroups == groups)

    // A store written before groups existed has none.
    let legacy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: legacy) }
    try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
    try #"{"sessions": [], "worktrees": [], "links": [], "terminals": []}"#.data(using: .utf8)!
        .write(to: legacy.appendingPathComponent("store.json"))
    #expect(JSONStore(directory: legacy).data.sessionGroups == nil)
}
