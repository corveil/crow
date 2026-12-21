import Foundation
import Testing
import CrowCore
import CrowPersistence
@testable import CrowEngine

/// The sidebar's session groups (crow#1826): the join rules crowd applies once
/// per session, and the changes made by hand. `swift test --filter Group`.
@Suite("Session group rules (crow#1826)")
struct SessionGroupRulesTests {
    let t0 = Date(timeIntervalSince1970: 1_797_000_000)

    /// A session `minutes` after `t0`.
    func session(
        _ name: String, _ kind: SessionKind = .work, at minutes: Double = 0, parent: UUID? = nil,
        epic: String? = nil, epicName: String? = nil, primary: Bool = false
    ) -> SessionGroupCandidate {
        SessionGroupCandidate(
            id: primary ? AppState.managerSessionID : UUID(), name: name, kind: kind, isPrimaryManager: primary,
            createdAt: t0.addingTimeInterval(minutes * 60), parentSessionID: parent,
            epicKey: epic, epicName: epicName)
    }

    func reconcile(
        _ state: SessionGroupState, _ sessions: [SessionGroupCandidate], joins: Bool = true
    ) -> SessionGroupState {
        SessionGroupRules.reconcile(state, sessions: sessions, joins: joins, now: t0)
    }

    /// From no groups at all.
    func reconcile(_ sessions: [SessionGroupCandidate], joins: Bool = true) -> SessionGroupState {
        reconcile(SessionGroupState(), sessions, joins: joins)
    }

    func name(of id: UUID?, in state: SessionGroupState) -> String? {
        id.flatMap { state.group($0)?.name }
    }

    // MARK: Parent

    @Test func aChildJoinsANewGroupNamedAfterItsWorkParentAndTheParentJoinsToo() throws {
        let parent = session("auth refactor")
        let child = session("auth tests", at: 1, parent: parent.id)
        let state = reconcile([parent, child])

        let groupID = try #require(state.groupID(for: child.id))
        #expect(state.groupID(for: parent.id) == groupID)
        let group = try #require(state.group(groupID))
        #expect(group.name == "auth refactor")
        #expect(group.origin == .parent)
        #expect(group.parentSessionID == parent.id)
        #expect(state.members[child.id]?.placedBy == .parent)
        #expect(state.members[parent.id]?.placedBy == .parent)

        // A second child joins the same group.
        let second = session("auth docs", at: 2, parent: parent.id)
        let next = reconcile(state, [parent, child, second])
        #expect(next.groupID(for: second.id) == groupID)
        #expect(next.groups.count == 1)
    }

    @Test func aManagerParentKeepsItsPlaceAmongTheManagers() throws {
        let manager = session("cascade #1808", .manager)
        let first = session("coder 1", at: 1, parent: manager.id)
        let second = session("coder 2", at: 2, parent: manager.id)
        let state = reconcile([manager, first, second])

        let groupID = try #require(state.groupID(for: first.id))
        #expect(state.groupID(for: second.id) == groupID)
        #expect(state.members[manager.id] == nil, "a Manager is never a member")
        #expect(state.group(groupID)?.name == "cascade #1808")
        #expect(state.group(groupID)?.parentSessionID == manager.id)
    }

    @Test func aChainGroupsUnderTheFirstParent() throws {
        let manager = session("cascade", .manager)
        let coder = session("coder", at: 1, parent: manager.id)
        let helper = session("helper", at: 2, parent: coder.id)
        // Listed out of creation order: the rules go oldest first.
        let state = reconcile([helper, coder, manager])
        let groupID = try #require(state.groupID(for: coder.id))
        #expect(state.groupID(for: helper.id) == groupID)
        #expect(state.groups.count == 1)
        #expect(state.group(groupID)?.name == "cascade")
    }

    @Test func thePrimaryManagerIsNoParentSoItsSessionsGoOnToTheEpicRule() throws {
        let primary = session("Manager", .manager, primary: true)
        let plain = session("one-off", at: 1, parent: primary.id)
        let coder = session("coder", at: 2, parent: primary.id, epic: "corveil/crow#1808", epicName: "Threads")
        let state = reconcile([primary, plain, coder])
        #expect(state.groupID(for: plain.id) == nil)
        #expect(state.members[plain.id] == nil, "still unplaced: an epic may come later")
        #expect(name(of: state.groupID(for: coder.id), in: state) == "Threads")
    }

    @Test func aParentThatIsGoneCountsAsNone() {
        let child = session("orphan", at: 1, parent: UUID())
        let state = reconcile([child])
        #expect(state.isEmpty)
    }

    @Test func aParentTheOperatorMovedOutStaysOutButItsChildStillGroups() throws {
        let parent = session("parent")
        var state = SessionGroupState()
        try SessionGroupRules.remove([parent.id], sessions: [parent], in: &state)
        let child = session("child", at: 1, parent: parent.id)
        state = reconcile(state, [parent, child])
        let groupID = try #require(state.groupID(for: child.id))
        #expect(state.group(groupID)?.name == "parent")
        #expect(state.groupID(for: parent.id) == nil)
        #expect(state.members[parent.id]?.placedBy == .manual)
    }

    @Test func aChildJoinsTheGroupItsParentIsIn() throws {
        let parent = session("parent")
        var state = SessionGroupState()
        let mine = try SessionGroupRules.create(name: "Mine", in: &state, now: t0)
        try SessionGroupRules.add([parent.id], to: mine.id, sessions: [parent], in: &state)
        let child = session("child", at: 1, parent: parent.id)
        state = reconcile(state, [parent, child])
        #expect(state.groupID(for: child.id) == mine.id)
        #expect(state.groups.count == 1)
    }

    // MARK: Epic

    @Test func sessionsWithTheSameEpicShareOneGroupNamedAfterIt() throws {
        let a = session("a", epic: "corveil/crow#1808", epicName: "Threads, not tickets")
        let b = session("b", at: 1, epic: "corveil/crow#1808", epicName: "Threads, not tickets")
        let other = session("c", at: 2, epic: "PROJ-7")
        let state = reconcile([a, b, other])
        let groupID = try #require(state.groupID(for: a.id))
        #expect(state.groupID(for: b.id) == groupID)
        let group = try #require(state.group(groupID))
        #expect(group.origin == .epic)
        #expect(group.epicKey == "corveil/crow#1808")
        #expect(group.name == "Threads, not tickets")
        #expect(state.members[a.id]?.placedBy == .epic)
        #expect(name(of: state.groupID(for: other.id), in: state) == "PROJ-7", "no title: named after the key")
    }

    @Test func theParentRuleComesFirst() throws {
        let manager = session("cascade", .manager)
        let coder = session("coder", at: 1, parent: manager.id, epic: "corveil/crow#1808", epicName: "Threads")
        let state = reconcile([manager, coder])
        #expect(name(of: state.groupID(for: coder.id), in: state) == "cascade")
        #expect(!state.groups.contains { $0.origin == .epic })
    }

    @Test func anEpicThatArrivesLaterPlacesTheSessionThen() throws {
        let id = UUID()
        let before = SessionGroupCandidate(id: id, name: "w", kind: .work, createdAt: t0)
        var state = reconcile([before])
        #expect(state.members[id] == nil)
        let after = SessionGroupCandidate(id: id, name: "w", kind: .work, createdAt: t0, epicKey: "PROJ-1", epicName: "Billing")
        state = reconcile(state, [after])
        #expect(name(of: state.groupID(for: id), in: state) == "Billing")
    }

    @Test func anEpicGroupNamedAfterItsKeyTakesTheTitleOnceOneArrives() throws {
        let id = UUID()
        let untitled = SessionGroupCandidate(id: id, name: "w", kind: .work, createdAt: t0, epicKey: "PROJ-1")
        var state = reconcile([untitled])
        let groupID = try #require(state.groupID(for: id))
        #expect(state.group(groupID)?.name == "PROJ-1", "no title yet: named after the key")

        // The board loads the epic's title.
        let titled = SessionGroupCandidate(
            id: id, name: "w", kind: .work, createdAt: t0, epicKey: "PROJ-1", epicName: "Billing")
        state = reconcile(state, [titled])
        #expect(state.group(groupID)?.name == "Billing")
        #expect(state.groupID(for: id) == groupID, "same group, renamed in place")

        // A group the operator renamed keeps their name.
        var renamed = reconcile([untitled])
        let renamedID = try #require(renamed.groupID(for: id))
        try SessionGroupRules.rename(renamedID, to: "Money", in: &renamed)
        renamed = reconcile(renamed, [titled])
        #expect(renamed.group(renamedID)?.name == "Money")

        // With the flag off, crowd doesn't rename it either.
        let off = reconcile(reconcile([untitled]), [titled], joins: false)
        #expect(off.groups.map(\.name) == ["PROJ-1"])
    }

    @Test func aRenamedEpicGroupIsStillTheOneItsSessionsJoin() throws {
        let a = session("a", epic: "PROJ-1", epicName: "Billing")
        var state = reconcile([a])
        let groupID = try #require(state.groupID(for: a.id))
        try SessionGroupRules.rename(groupID, to: "Money", in: &state)
        let b = session("b", at: 1, epic: "PROJ-1", epicName: "Billing")
        state = reconcile(state, [a, b])
        #expect(state.groupID(for: b.id) == groupID)
        #expect(state.group(groupID)?.name == "Money")
        #expect(state.group(groupID)?.origin == .epic)
    }

    // MARK: Once

    @Test func aSessionMovedOutStaysOut() throws {
        let a = session("a", epic: "PROJ-1")
        var state = reconcile([a])
        #expect(state.groupID(for: a.id) != nil)
        let removed = try SessionGroupRules.remove([a.id], sessions: [a], in: &state)
        #expect(removed == [a.id])
        state = reconcile(state, [a])
        #expect(state.groupID(for: a.id) == nil, "the epic rule doesn't put it back")
        #expect(state.groups.isEmpty, "the epic group, now empty, is pruned")
    }

    @Test func eachRuleAppliesOnceSoAParentsLaterMoveDoesntPullItsChild() throws {
        let parent = session("parent")
        let child = session("child", at: 1, parent: parent.id)
        var state = reconcile([parent, child])
        let first = try #require(state.groupID(for: child.id))
        let elsewhere = try SessionGroupRules.create(name: "Elsewhere", in: &state, now: t0)
        try SessionGroupRules.add([parent.id], to: elsewhere.id, sessions: [parent, child], in: &state)
        state = reconcile(state, [parent, child])
        #expect(state.groupID(for: child.id) == first)
        #expect(state.groupID(for: parent.id) == elsewhere.id)
    }

    @Test func deletingAGroupUngroupsItsSessionsForGood() throws {
        let a = session("a", epic: "PROJ-1")
        let b = session("b", at: 1, epic: "PROJ-1")
        var state = reconcile([a, b])
        let groupID = try #require(state.groupID(for: a.id))
        let ungrouped = try SessionGroupRules.delete(groupID, in: &state)
        #expect(Set(ungrouped) == [a.id, b.id])
        state = reconcile(state, [a, b])
        #expect(state.groupID(for: a.id) == nil)
        #expect(state.groupID(for: b.id) == nil)
        #expect(state.groups.isEmpty)
    }

    @Test func withTheFlagOffNothingIsPlacedAndWhatIsThereIsKept() throws {
        let parent = session("parent")
        let child = session("child", at: 1, parent: parent.id)
        let off = reconcile([parent, child], joins: false)
        #expect(off.isEmpty)

        let on = reconcile([parent, child])
        let kept = reconcile(on, [parent, child], joins: false)
        #expect(kept == on)
    }

    // MARK: Pruning

    @Test func aDeletedSessionsRecordGoesAndSoDoesItsEmptiedAutomaticGroup() throws {
        let a = session("a", epic: "PROJ-1")
        var state = reconcile([a])
        var manual = state
        let mine = try SessionGroupRules.create(name: "Mine", in: &manual, now: t0)
        state = reconcile(manual, [])
        #expect(state.members.isEmpty)
        #expect(state.groups == [mine], "a group the operator made stays, empty or not")
    }

    @Test func aManagerNeverKeepsARecord() {
        let managerID = UUID()
        let stale = SessionGroupState(members: [managerID: SessionGroupMembership(groupID: nil, placedBy: .manual)])
        let manager = SessionGroupCandidate(id: managerID, name: "m", kind: .manager, createdAt: t0)
        #expect(reconcile(stale, [manager]).members.isEmpty)
    }

    @Test func reconcilingTwiceChangesNothing() {
        let manager = session("cascade", .manager)
        let sessions = [manager, session("c1", at: 1, parent: manager.id), session("e", at: 2, epic: "PROJ-1")]
        let once = reconcile(sessions)
        #expect(reconcile(once, sessions) == once)
    }

    // MARK: By hand

    @Test func addMovesASessionAndRefusesManagersAndUnknownIDsWhole() throws {
        let a = session("a")
        let b = session("b")
        let manager = session("m", .manager)
        let all = [a, b, manager]
        var state = SessionGroupState()
        let one = try SessionGroupRules.create(name: "One", in: &state, now: t0)
        let two = try SessionGroupRules.create(name: "Two", in: &state, now: t0)
        try SessionGroupRules.add([a.id, b.id, a.id], to: one.id, sessions: all, in: &state)
        #expect(state.groupID(for: a.id) == one.id)
        #expect(state.memberIDs(of: one.id).count == 2)

        try SessionGroupRules.add([a.id], to: two.id, sessions: all, in: &state)
        #expect(state.groupID(for: a.id) == two.id, "a session is in at most one group")
        #expect(state.members[a.id]?.placedBy == .manual)

        let before = state
        #expect(throws: SessionGroupError.manager(manager.id)) {
            try SessionGroupRules.add([b.id, manager.id], to: two.id, sessions: all, in: &state)
        }
        let unknown = UUID()
        #expect(throws: SessionGroupError.unknownSession(unknown)) {
            try SessionGroupRules.add([b.id, unknown], to: two.id, sessions: all, in: &state)
        }
        #expect(throws: SessionGroupError.unknownGroup(unknown)) {
            try SessionGroupRules.add([b.id], to: unknown, sessions: all, in: &state)
        }
        #expect(throws: SessionGroupError.noSessions) {
            try SessionGroupRules.add([], to: two.id, sessions: all, in: &state)
        }
        #expect(state == before, "a refused change changes nothing")
    }

    @Test func namesAreTrimmedAndCheckedAndDerivedNamesAreCleaned() throws {
        var state = SessionGroupState()
        #expect(try SessionGroupRules.create(name: "  Release  ", in: &state, now: t0).name == "Release")
        for bad in ["", "   ", "two\nlines", String(repeating: "x", count: SessionGroup.maxNameLength + 1)] {
            #expect(throws: SessionGroupError.badName) { try SessionGroupRules.create(name: bad, in: &state, now: t0) }
        }
        #expect(SessionGroup.derivedName("a\tb", fallback: "f") == "a b")
        #expect(SessionGroup.derivedName("  ", fallback: "PROJ-1") == "PROJ-1")
        #expect(SessionGroup.derivedName(String(repeating: "y", count: 200), fallback: "f").count
            == SessionGroup.maxNameLength)
    }

    @Test func aMembershipNamingAGroupThatIsGoneReadsAsNone() {
        let id = UUID()
        let state = SessionGroupState(members: [id: SessionGroupMembership(groupID: UUID(), placedBy: .epic)])
        #expect(state.groupID(for: id) == nil)
        let reconciled = reconcile(state, [SessionGroupCandidate(id: id, name: "w", kind: .work, createdAt: t0)])
        #expect(reconciled.members[id] == SessionGroupMembership(groupID: nil, placedBy: .epic))
    }
}

/// `SessionGroupService` against a real (temporary) store: it writes only when
/// something moved, and reads the epic off each session's board issue.
@Suite("Session group service (crow#1826)")
@MainActor
struct SessionGroupServiceTests {
    func store() -> JSONStore {
        JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1826-groups-\(UUID().uuidString)"))
    }

    func groupsOn() throws -> AppConfig {
        var config = AppConfig()
        try ExperimentFlags.startTrial(.threadsGroups, now: Date(), in: &config)
        return config
    }

    @Test func reconcileReadsTheEpicFromTheBoardAndWritesOnlyWhenSomethingMoved() throws {
        let appState = AppState()
        let url = "https://github.com/corveil/crow/issues/1826"
        let coder = Session(name: "coder", kind: .work, ticketURL: url)
        appState.sessions = [coder]
        appState.assignedIssues = [AssignedIssue(
            id: "github:corveil/crow#1826", number: 1826, title: "Groups", state: "open", url: url,
            repo: "corveil/crow", provider: .github, parentKey: "corveil/crow#1808", parentSummary: "Threads")]
        let store = store()
        let service = SessionGroupService(appState: appState, store: store)

        let off = service.reconcile(config: AppConfig())
        #expect(off.isEmpty)
        #expect(store.data.sessionGroups == nil, "nothing to write: nothing written")

        let config = try groupsOn()
        let on = service.reconcile(config: config)
        let groupID = try #require(on.groupID(for: coder.id))
        #expect(on.group(groupID)?.name == "Threads")
        #expect(store.data.sessionGroups == on)
        #expect(SessionGroupRepository(store: store).save(on) == false, "an unchanged state isn't rewritten")
    }

    @Test func aRefusedChangeSavesNothing() throws {
        let appState = AppState()
        let manager = Session(name: "m", kind: .manager)
        appState.sessions = [manager]
        let store = store()
        let service = SessionGroupService(appState: appState, store: store)
        let (group, _) = try service.change(config: nil) { state, _ in
            try SessionGroupRules.create(name: "Mine", in: &state)
        }
        #expect(throws: SessionGroupError.manager(manager.id)) {
            try service.change(config: nil) { state, sessions in
                try SessionGroupRules.add([manager.id], to: group.id, sessions: sessions, in: &state)
            }
        }
        #expect(store.data.sessionGroups?.groups == [group])
        #expect(store.data.sessionGroups?.members.isEmpty == true)
    }
}
