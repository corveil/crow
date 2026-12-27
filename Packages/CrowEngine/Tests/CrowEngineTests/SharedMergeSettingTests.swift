import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// crow#1977: the merge setting is the PR's, so sessions that link one PR hold
/// one setting between them.
@Suite("Sessions on one PR share its merge setting (crow#1977)")
@MainActor
struct SharedMergeSettingTests {
    typealias Base = SessionAutonomyEngineTests
    typealias GitHub = SessionAutonomyEngineTests.ScriptedGitHub

    /// A second session links the same PR, in a workspace whose sessions start
    /// on `startsOn`. `setting` is one somebody chose for it.
    private func join(
        _ h: Base.Harness, startsOn: SessionAutonomy, setting: SessionAutonomy? = nil, url: String = Base.prURL,
        kind: SessionKind = .work
    ) -> UUID {
        let second = Session(
            name: "feature/x-2", kind: kind, provider: .github, mergeSetting: setting.map { .chosen($0) })
        h.state.sessions.append(second)
        h.state.links[second.id] = [SessionLink(sessionID: second.id, label: "PR #42", url: url, linkType: .pr)]
        h.state.prStatus[second.id] = PRStatus()
        h.state.worktrees[second.id] = [SessionWorktree(
            sessionID: second.id, repoName: "tools", repoPath: "/dev/Second/tools",
            worktreePath: "/dev/Second/tools-2", branch: "feature/x")]
        h.tracker.store.mutate { $0.sessions.append(second) }
        let config = AppConfig(workspaces: [WorkspaceInfo(name: "Second", defaultMergeSetting: startsOn)])
        h.tracker.mergeWithoutReviewConfigProvider = { config }
        return second.id
    }

    private func mode(_ h: Base.Harness, _ id: UUID) -> SessionAutonomy? {
        h.state.sessions.first { $0.id == id }?.mergeSetting?.mode
    }

    /// Polls well apart, each showing the label the PR has by then.
    private func poll(_ h: Base.Harness, times: Int = 3) async throws {
        let start = Date()
        for i in 0..<times {
            h.tracker.mergeIO.now = { start + Double(i) * 200 }
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [
                Base.pr(labeled: h.shell.labels.contains("crow:merge"), reviewDecision: "APPROVED"),
            ])
            await Base.settle()
            try await Base.drain(h)
        }
    }

    @Test(arguments: [SessionAutonomy.hold, .ask])
    func aDefaultOfShipNeverLoosensAChoice(chosen: SessionAutonomy) async throws {
        let h = Base.harness(setting: chosen, shell: GitHub(latestReviewStates: ["APPROVED"]))
        h.shell.crowSession = h.session.id
        try await poll(h, times: 1)
        let second = join(h, startsOn: .ship)
        try await poll(h)
        #expect(mode(h, h.session.id) == chosen)
        #expect(mode(h, second) == chosen)
        #expect(h.shell.writes.isEmpty, "no label, no merge")
    }

    /// Before the next poll stores it, too: the retry judges the PR at once.
    @Test func aSessionThatJustJoinedIsHeldAtOnce() async throws {
        let h = Base.harness(setting: .hold, shell: GitHub(latestReviewStates: ["APPROVED"]))
        h.shell.crowSession = h.session.id
        let second = join(h, startsOn: .ship)
        let session = try #require(h.state.sessions.first { $0.id == second })
        #expect(h.tracker.autonomy(for: session)?.mode == .hold)
        let pr = Base.pr(reviewDecision: "APPROVED")
        #expect(h.tracker.evaluateAutoMerge(session: session, byURL: [pr.url: pr]).dispatch == .none)
    }

    @Test func aChosenShipStaysShipWhenADefaultJoins() async throws {
        let h = Base.harness(setting: .ship, shell: GitHub(labels: ["crow:merge"]))
        try await poll(h, times: 1)
        let second = join(h, startsOn: .hold)
        try await poll(h)
        #expect(mode(h, h.session.id) == .ship)
        #expect(mode(h, second) == .ship)
        #expect(h.shell.labels == ["crow:merge"])
    }

    @Test func ofTwoDefaultsOrTwoChoicesTheStricterApplies() async throws {
        let defaults = Base.harness()
        let second = join(defaults, startsOn: .ship)
        try await poll(defaults)
        #expect(mode(defaults, defaults.session.id) == .ask)
        #expect(mode(defaults, second) == .ask)
        #expect(defaults.shell.writes.isEmpty)

        let chosen = Base.harness(setting: .hold)
        let other = join(chosen, startsOn: .ask, setting: .ship)
        try await poll(chosen)
        #expect(mode(chosen, chosen.session.id) == .hold)
        #expect(mode(chosen, other) == .hold)
    }

    @Test func changingOneChangesBothAndTheLabelIsReadAsCrows() async throws {
        let h = Base.harness(setting: .ask)
        let second = join(h, startsOn: .ask)
        try await poll(h, times: 1)
        for to in [SessionAutonomy.ship, .hold, .ship, .ask] {
            _ = try await h.tracker.setMergeSetting(sessionID: second, to: to)
            #expect(mode(h, h.session.id) == to)
            #expect(h.shell.labels == (to == .ship ? ["crow:merge"] : []))
            try await poll(h)
            #expect(mode(h, h.session.id) == to)
            #expect(mode(h, second) == to)
            #expect(h.stored == h.setting)
        }
        _ = try await h.tracker.addMergeLabel(sessionID: second)
        #expect(mode(h, h.session.id) == .ship)
    }

    /// A person's label change still reaches every session on the PR.
    @Test func aPersonsLabelChangesBoth() async throws {
        let h = Base.harness(setting: .hold)
        let second = join(h, startsOn: .ask)
        try await poll(h, times: 1)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr()])
        #expect(mode(h, h.session.id) == .ship)
        #expect(mode(h, second) == .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Base.pr(labeled: false)])
        #expect(mode(h, h.session.id) == .ask)
        #expect(mode(h, second) == .ask)
        try await Base.drain(h)
    }

    /// An agent can't loosen its own PR through another session that links it.
    @Test func anAgentCantLoosenItThroughTheOtherSession() async throws {
        let h = Base.harness(setting: .hold)
        let second = join(h, startsOn: .ask)
        await #expect(throws: SessionActionError.self) {
            _ = try await h.tracker.setMergeSetting(sessionID: second, to: .ship, caller: h.session.id)
        }
        await #expect(throws: SessionActionError.self) {
            _ = try await h.tracker.addMergeLabel(sessionID: second, caller: h.session.id)
        }
        #expect(h.shell.writes.isEmpty)
    }

    @Test func anotherPRAndAReviewSessionDontCount() async throws {
        let h = Base.harness(setting: .hold)
        let elsewhere = join(h, startsOn: .ship, url: "https://github.com/acme/tools/pull/43")
        let review = join(h, startsOn: .ship, setting: .ship, kind: .review)
        let session = try #require(h.state.sessions.first { $0.id == elsewhere })
        #expect(h.tracker.autonomy(for: session)?.mode == .ship)
        #expect(h.tracker.sessionsSharingPR(of: h.session) == [h.session.id])
        try await poll(h, times: 1)
        #expect(mode(h, h.session.id) == .hold)
        #expect(mode(h, review) == .ship, "untouched, and nothing reads it")
    }
}
