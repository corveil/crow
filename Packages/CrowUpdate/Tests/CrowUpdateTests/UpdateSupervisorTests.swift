import CrowCore
@testable import CrowUpdate
import Foundation
import Testing

/// Updates and rollbacks with real processes (ADR 0058).
@Suite(.serialized, .timeLimit(.minutes(5))) struct UpdateSupervisorTests {
    typealias Step = FakeCrow.Step

    // MARK: Updating

    @Test func aGoodBuildIsCommittedAndKeepsItsMigratedState() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old"), new = try crow.build("new", trial: [Step.migrate, Step.ready, Step.untilCommitted])
        try crow.begin(.update, from: old, to: new)
        let id = try #require(crow.folder.record()).id

        #expect(crow.supervise(fallback: old) == .exit(0))
        // Same arguments as the crowd it replaces, and the old one isn't started.
        #expect(crow.events == ["new trial --http-port 1", "new committed"])
        #expect(crow.folder.active()?.build == new)
        #expect(crow.folder.active()?.previous == .init(build: old, snapshotID: id))
        #expect(crow.read("store.json")?.contains("snoozed") == true)
    }

    // MARK: A bad build

    /// Each way a new build can fail its trial: the old one runs again, on
    /// exactly the state it left.
    @Test(arguments: [
        ("exits at once", ["exit 3"], "exited with code 3 before it was ready"),
        ("crashes before it is ready", [Step.migrate, "kill -SEGV $$"], "signal 11 before it was ready"),
        ("never gets ready", [Step.migrate, Step.hang], "wasn't ready after"),
        ("can't read the state", [Step.migrate, #"mkdir -p "$UPDATE/trial"; printf '{"id":"%s","sha":"new","problem":"store.json is broken"}' "$CROW_UPDATE_TRIAL" > "$UPDATE/trial/report.json""#, "sleep 30"], "store.json is broken"),
        ("starts, then crashes", [Step.migrate, Step.ready, "sleep 0.1", "kill -ABRT $$"], "It started, then was ended by signal 6"),
        ("starts, then exits", [Step.migrate, Step.ready, "exit 1"], "It started, then exited with code 1"),
        ("starts, then stops answering", [Step.migrate, Step.ready, #"rm "$ROOT/alive""#, Step.hang], "stopped answering"),
    ])
    func aFailedTrialGoesBackByItself(name: String, trial: [String], reason: String) throws {
        let crow = try FakeCrow()
        if name.contains("never") { crow.timing.ready = 1.5; crow.timing.stopGrace = 0.3 }
        if name.contains("answering") { crow.timing.stopGrace = 0.3 }
        let old = try crow.build("old"), new = try crow.build("new", trial: trial)
        let names = ["store.json", "config.json", "agent-runtime.sqlite", "agent-runtime.sqlite-wal", "releases/records/one.json"]
        let before = names.map { crow.read($0) }
        try crow.begin(.update, from: old, to: new)

        #expect(crow.supervise(fallback: old) == .exit(0))
        #expect(crow.events.last == "old plain --http-port 1")
        let record = try #require(crow.folder.record())
        #expect(record.phase == .rolledBack)
        #expect(record.reason?.contains(reason) == true, "\(record.reason ?? "nil")")
        #expect(names.map { crow.read($0) } == before)
        #expect(crow.read("only-in-new.json") == nil)
        #expect(crow.folder.active() == nil)
    }

    @Test func aBuildThatCantBeStartedAtAllGoesBack() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old"), new = try crow.build("new")
        // A binary for another machine, or cut off while it was copied.
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0, 0]).write(to: URL(fileURLWithPath: new.crowdPath))
        try crow.begin(.update, from: old, to: new)
        #expect(crow.supervise(fallback: old) == .exit(0))
        #expect(crow.events == ["old plain --http-port 1"])
        #expect(crow.folder.record()?.phase == .rolledBack)
    }

    @Test func stoppingAFailedBuildLeavesItsSessionsRunning() throws {
        let crow = try FakeCrow()
        crow.timing.ready = 1
        crow.timing.stopGrace = 0.3
        let old = try crow.build("old")
        // An agent runs in a process of its own, as tmux and the runners do.
        let new = try crow.build("new", trial: [#"sleep 60 >/dev/null 2>&1 & echo $! > "$ROOT/agent""#, Step.hang])
        try crow.begin(.update, from: old, to: new)
        #expect(crow.supervise(fallback: old) == .exit(0))
        let text = try String(contentsOf: crow.root.appendingPathComponent("agent"), encoding: .utf8)
        let agent = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(agent, 0) == 0)
        kill(agent, SIGKILL)
    }

    @Test func theOldBuildIsStartedAgainWhenItEndsAtOnce() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old", plain: #"[ "$(grep -c plain "$ROOT/events")" -ge 2 ] || exit 1"#)
        let new = try crow.build("new", trial: ["exit 1"])
        try crow.begin(.update, from: old, to: new)
        #expect(crow.supervise(fallback: old) == .exit(0))
        #expect(crow.events.filter { $0.hasPrefix("old plain") }.count == 2)
    }

    @Test func aFailedCopyOfTheStateChangesNothing() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old"), new = try crow.build("new")
        try crow.begin(.update, from: old, to: new)
        // The snapshot's folder can't be made.
        try "in the way".write(to: crow.folder.snapshots, atomically: true, encoding: .utf8)
        #expect(crow.supervise(fallback: old) == .exit(0))
        #expect(crow.events == ["old plain --http-port 1"])
        #expect(crow.folder.record()?.phase == .failed)
    }

    // MARK: After the trial

    @Test(arguments: ["kill -SEGV $$", #"rm "$ROOT/alive"; "# + Step.hang])
    func aBuildThatFailsSoonAfterItsTrialGoesBackAndKeepsNewSessions(failure: String) throws {
        let crow = try FakeCrow()
        crow.timing.stopGrace = 0.3
        let old = try crow.build("old", trial: [Step.ready, Step.untilCommitted])
        let new = try crow.build("new", trial: [Step.migrate, Step.ready, Step.untilCommitted, Step.work, failure])
        try crow.begin(.update, from: old, to: new)

        #expect(crow.supervise(fallback: old) == .exit(0))
        #expect(crow.events.last == "old committed")
        let record = try #require(crow.folder.record())
        #expect(record.kind == .rollback && record.automatic && record.phase == .done)
        #expect(record.reason?.contains("After its trial") == true)
        #expect(crow.folder.active()?.build == old)
        try expectMigrationTakenBack(crow)
    }

    private func expectMigrationTakenBack(_ crow: FakeCrow) throws {
        let store = try crow.json("store.json")
        #expect(store["sessions"] as? NSArray == [
            ["id": "b", "name": "second", "status": "active"], ["id": "a", "name": "first", "status": "paused"],
        ])
        #expect(try crow.json("config.json") == ["oldName": "yes", "workspaces": [["id": "w", "name": "W"]]])
    }

    // MARK: Going back by hand

    /// Updates `crow`, then adds a session, as a person would have by the time
    /// they go back.
    private func updated(_ crow: FakeCrow, old: StagedBuild, new: StagedBuild) throws -> String {
        try crow.begin(.update, from: old, to: new)
        #expect(crow.supervise(fallback: old) == .exit(0))
        return try #require(crow.folder.active()?.previous).snapshotID
    }

    @Test func aPersonCanGoBackAfterTheTrialPassed() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old", trial: [Step.ready, Step.untilCommitted])
        let new = try crow.build("new", trial: [Step.migrate, Step.ready, Step.untilCommitted, Step.work])
        let snapshot = try updated(crow, old: old, new: new)
        try crow.begin(.rollback, from: new, to: old, undoes: snapshot)

        #expect(crow.supervise(fallback: new) == .exit(0))
        #expect(crow.events.suffix(2) == ["old trial --http-port 1", "old committed"])
        #expect(crow.folder.record()?.phase == .done)
        #expect(crow.folder.record()?.notes == [])
        #expect(crow.folder.active()?.build == old)
        #expect(crow.folder.active()?.previous == nil)
        try expectMigrationTakenBack(crow)
        // The older build reads these events, so they stay.
        #expect(crow.read("agent-runtime.sqlite") == "events 2\n")
    }

    @Test func aFileTheOldBuildCantReadGoesBackToItsOwnCopy() throws {
        let crow = try FakeCrow()
        // Refuses a store with session b, and events a newer build wrote.
        let old = try crow.build("old", trial: [Step.ready, Step.untilCommitted], check: #"""
        P=""; grep -q second "$2/store.json" && P='"store.json":"unknown status"'
        grep -q "events 2" "$2/agent-runtime.sqlite" && P="$P${P:+,}\"agent-runtime.sqlite\":\"newer\""
        echo "{\"problems\":{$P}}" > "$2/check.json"
        """#)
        let new = try crow.build("new", trial: [Step.migrate, Step.ready, Step.untilCommitted, Step.work])
        let snapshot = try updated(crow, old: old, new: new)
        try crow.begin(.rollback, from: new, to: old, undoes: snapshot)

        #expect(crow.supervise(fallback: new) == .exit(0))
        let record = try #require(crow.folder.record())
        #expect(record.phase == .done)
        #expect(record.notes.count == 2)
        #expect(record.notes.first?.contains("missing from the list") == true)
        #expect(try crow.json("store.json")["sessions"] as? NSArray == [["id": "a", "name": "first", "status": "paused"]])
        #expect(crow.read("agent-runtime.sqlite") == "events 1")
        #expect(crow.read("agent-runtime.sqlite-wal") == "wal 1")
        // Nothing is lost: the state it left is still there.
        let kept = crow.folder.snapshot(record.id).appendingPathComponent("before/store.json")
        #expect(try String(contentsOf: kept, encoding: .utf8).contains("second"))
    }

    @Test func aRollbackTheOldBuildCantReadAnythingForIsRefused() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old", check: #"echo '{"problems":{"config.json":"no"}}' > "$2/check.json""#)
        let new = try crow.build("new", trial: [Step.migrate, Step.ready, Step.untilCommitted, Step.work])
        let snapshot = try updated(crow, old: old, new: new)
        let store = crow.read("store.json")
        try crow.begin(.rollback, from: new, to: old, undoes: snapshot)

        #expect(crow.supervise(fallback: new) == .exit(0))
        #expect(crow.events.last == "new plain --http-port 1")
        #expect(crow.folder.record()?.phase == .failed)
        #expect(crow.read("store.json") == store)
        #expect(crow.folder.active()?.build == new)
    }

    @Test func aRollbackThatFailsItsTrialComesBackToTheNewerBuild() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old", trial: [Step.ready, "exit 1"])
        let new = try crow.build("new", trial: [Step.migrate, Step.ready, Step.untilCommitted, Step.work])
        let snapshot = try updated(crow, old: old, new: new)
        let before = ["store.json", "config.json", "agent-runtime.sqlite"].map { crow.read($0) }
        try crow.begin(.rollback, from: new, to: old, undoes: snapshot)

        #expect(crow.supervise(fallback: new) == .exit(0))
        #expect(crow.events.last == "new plain --http-port 1")
        #expect(crow.folder.record()?.phase == .rolledBack)
        #expect(["store.json", "config.json", "agent-runtime.sqlite"].map { crow.read($0) } == before)
        // So a person can try again.
        #expect(crow.folder.active()?.previous?.build == old)
    }

    /// The crash of the new build may have a cause outside it, which then hits
    /// the old one as well. Nobody is there to start Crow again.
    @Test func aBuildGoneBackToIsStartedAgainWhenItEndsAtOnce() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old", trial: [Step.ready, Step.untilCommitted, "exit 1"])
        let new = try crow.build("new", trial: [Step.ready, Step.untilCommitted, "exit 1"])
        try crow.begin(.update, from: old, to: new)
        #expect(crow.supervise(fallback: old) == .exit(0))
        #expect(crow.events.suffix(3) == ["old trial --http-port 1", "old committed", "old plain --http-port 1"])
        #expect(crow.folder.active()?.build == old)
    }

    // MARK: The process around it

    @Test func itEndsTheWayCrowdEnds() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old")
        let crash = try crow.build("crash", trial: [Step.ready, Step.untilCommitted, "kill -SEGV $$"])
        crow.timing.watch = 0
        try crow.begin(.update, from: old, to: crash)
        #expect(crow.supervise(fallback: old) == .raise(SIGSEGV))

        let next = try crow.build("next", trial: [Step.ready, Step.untilCommitted, "exit 75"])
        try crow.begin(.update, from: old, to: next)
        #expect(crow.supervise(fallback: old) == .handOver(next))
    }

    @Test func withNoRecordCrowStillRuns() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old")
        #expect(crow.supervise(fallback: old) == .exit(0))
        #expect(crow.events == ["old plain --http-port 1"])
    }

    @Test func onlyOneSupervisorRuns() throws {
        let crow = try FakeCrow()
        let old = try crow.build("old")
        let lock = SupervisorLock.acquire(in: crow.folder)
        #expect(lock != nil)
        #expect(crow.supervise(fallback: old) == .exit(1))
        withExtendedLifetime(lock) {}
    }

    // MARK: Cut short

    @Test func aTrialCutShortIsPutBackAtTheNextStart() throws {
        let crow = try FakeCrow()
        crow.timing.ready = 30
        let old = try crow.build("old"), new = try crow.build("new", trial: [Step.migrate, #"touch "$ROOT/migrated""#, "sleep 30"])
        let before = ["store.json", "config.json", "agent-runtime.sqlite"].map { crow.read($0) }
        try crow.begin(.update, from: old, to: new)
        let marker = crow.root.appendingPathComponent("migrated").path
        // Stopped mid-trial, which leaves what a power cut leaves.
        let supervisor = UpdateSupervisor(
            folder: crow.folder, arguments: [], timing: crow.timing, probe: { true },
            stopRequested: { FileManager.default.fileExists(atPath: marker) }, log: { _ in })
        #expect(supervisor.run(fallback: old) == .exit(0))
        #expect(crow.folder.record()?.phase == .trial)
        #expect(crow.read("store.json")?.contains("snoozed") == true)

        // Not while a supervisor is at work.
        var lock = SupervisorLock.acquire(in: crow.folder)
        #expect(lock != nil)
        #expect(try UpdateRecovery.run(folder: crow.folder, supervised: false, log: { _ in }) == .inProgress)
        lock = nil

        _ = try UpdateRecovery.run(folder: crow.folder, supervised: false, log: { _ in })
        #expect(crow.folder.record()?.phase == .rolledBack)
        #expect(["store.json", "config.json", "agent-runtime.sqlite"].map { crow.read($0) } == before)
    }

    @Test func recoveryFinishesEachPhase() throws {
        for (phase, committed, expected) in [
            (UpdateRecord.Phase.building, false, UpdateRecord.Phase.failed), (.stopping, false, .failed),
            (.snapshotting, false, .failed), (.trial, false, .rolledBack), (.preparing, false, .rolledBack),
            (.restoring, false, .rolledBack), (.trial, true, .done), (.watching, true, .done),
        ] {
            let crow = try FakeCrow()
            let old = try crow.build("old"), new = try crow.build("new")
            try crow.begin(.update, from: old, to: new)
            var record = try #require(crow.folder.record())
            let store = crow.read("store.json")
            try StateSnapshot(folder: crow.folder.snapshot(record.id), state: crow.state).take()
            try crow.write("store.json", "migrated")
            try crow.folder.advance(&record, to: phase)
            if committed { try crow.folder.save(ActiveBuild(base: record.base, build: new, previous: nil, state: crow.state)) }
            let result = try UpdateRecovery.run(folder: crow.folder, supervised: false, log: { _ in })
            guard case .finished = result else { Issue.record("\(phase): \(result)"); continue }
            #expect(crow.folder.record()?.phase == expected, "\(phase)")
            #expect(crow.read("store.json") == (expected == .rolledBack ? store : "migrated"), "\(phase)")
        }
    }

    @Test func aRestoreCutShortCanRunAgain() throws {
        let crow = try FakeCrow()
        let snapshot = StateSnapshot(folder: crow.folder.snapshot("one"), state: crow.state)
        let store = crow.read("store.json")
        try snapshot.take()
        try crow.write("store.json", "broken by the new build")
        try snapshot.restore()
        try snapshot.restore()
        #expect(crow.read("store.json") == store)
        // What the new build left is kept, not the second run's copy.
        #expect(try String(contentsOf: snapshot.replaced.appendingPathComponent("store.json"), encoding: .utf8) == "broken by the new build")
    }
}
