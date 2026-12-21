import Foundation
import Testing
@testable import CrowCore

/// crow#1817: a session's merge mode, `autonomy: send|stop`, behind the
/// `session.autonomy` trial flag.
@Suite("Session merge modes (crow#1817)")
struct SessionAutonomyTests {

    static func flagOn(workspaces: [WorkspaceInfo] = []) throws -> AppConfig {
        var config = AppConfig(workspaces: workspaces)
        try ExperimentFlags.startTrial(.sessionAutonomy, now: Date(), in: &config)
        return config
    }

    // MARK: The rule

    struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        let kind: SessionKind
        let explicit: SessionAutonomy?
        let flagOn: Bool
        let hasTicket: Bool
        let fullSendDefault: Bool
        let expected: SessionAutonomy.Resolution?
        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(name: "flag off: the label decides, whatever is set", kind: .work, explicit: .stop, flagOn: false,
             hasTicket: false, fullSendDefault: true, expected: nil),
        Case(name: "a set mode wins", kind: .work, explicit: .send, flagOn: true, hasTicket: true,
             fullSendDefault: false, expected: .init(mode: .send, source: .set)),
        Case(name: "a set full-stop wins over a full-send repo", kind: .work, explicit: .stop, flagOn: true,
             hasTicket: false, fullSendDefault: true, expected: .init(mode: .stop, source: .set)),
        Case(name: "a ticket and no mode: the label decides", kind: .work, explicit: nil, flagOn: true,
             hasTicket: true, fullSendDefault: true, expected: nil),
        Case(name: "ticketless: full-stop", kind: .work, explicit: nil, flagOn: true, hasTicket: false,
             fullSendDefault: false, expected: .init(mode: .stop, source: .noTicket)),
        Case(name: "ticketless in a full-send repo: full-send", kind: .work, explicit: nil, flagOn: true,
             hasTicket: false, fullSendDefault: true, expected: .init(mode: .send, source: .workspace)),
        Case(name: "never a Manager", kind: .manager, explicit: .send, flagOn: true, hasTicket: false,
             fullSendDefault: true, expected: nil),
        Case(name: "never a review", kind: .review, explicit: .send, flagOn: true, hasTicket: false,
             fullSendDefault: true, expected: nil),
        Case(name: "a job follows the rule", kind: .job, explicit: nil, flagOn: true, hasTicket: false,
             fullSendDefault: false, expected: .init(mode: .stop, source: .noTicket)),
    ]

    @Test(arguments: cases)
    func theRule(_ c: Case) {
        #expect(SessionAutonomy.resolve(
            kind: c.kind, explicit: c.explicit, flagOn: c.flagOn, hasTicket: c.hasTicket,
            fullSendDefault: c.fullSendDefault) == c.expected)
    }

    @Test func aSessionReadsTheFlagItsTicketAndItsRepo() throws {
        let fullSend = WorkspaceInfo(name: "Acme", fullSendRepos: ["acme/docs"])
        let off = AppConfig(workspaces: [fullSend])
        let on = try Self.flagOn(workspaces: [fullSend])
        let id = UUID()
        let pr = SessionLink(sessionID: id, label: "PR #3", url: "https://github.com/Acme/Docs/pull/3", linkType: .pr)
        let otherPR = SessionLink(sessionID: id, label: "PR #4", url: "https://github.com/acme/api/pull/4", linkType: .pr)
        let ticket = SessionLink(sessionID: id, label: "Issue", url: "https://github.com/acme/docs/issues/1", linkType: .ticket)
        let session = Session(id: id, name: "s")

        #expect(SessionAutonomy.resolve(session: session, links: [pr], repoNames: [], config: off) == nil)
        #expect(SessionAutonomy.resolve(session: session, links: [pr], repoNames: [], config: nil) == nil)
        #expect(SessionAutonomy.resolve(session: session, links: [pr], repoNames: [], config: on)
            == .init(mode: .send, source: .workspace))
        #expect(SessionAutonomy.resolve(session: session, links: [otherPR], repoNames: [], config: on)
            == .init(mode: .stop, source: .noTicket))
        // No PR yet: the worktree's repo name, read in the session's own workspace.
        #expect(SessionAutonomy.resolve(
            session: session, links: [], repoNames: ["docs"], workspaceNames: ["Acme"], config: on)
            == .init(mode: .send, source: .workspace))
        #expect(SessionAutonomy.resolve(
            session: session, links: [], repoNames: ["api"], workspaceNames: ["Acme"], config: on)
            == .init(mode: .stop, source: .noTicket))
        #expect(SessionAutonomy.resolve(session: session, links: [], repoNames: ["docs"], config: on)
            == .init(mode: .stop, source: .noTicket), "a bare name needs the session's workspace")
        // A ticket link, or ticketURL, counts as a ticket.
        #expect(SessionAutonomy.resolve(session: session, links: [ticket, pr], repoNames: [], config: on) == nil)
        let ticketed = Session(id: id, name: "s", ticketURL: "https://github.com/acme/docs/issues/1")
        #expect(SessionAutonomy.resolve(session: ticketed, links: [pr], repoNames: [], config: on) == nil)
        // A per-session override turns the flag off for one session.
        let optedOut = Session(id: id, name: "s", experimentOverrides: ["session.autonomy": false])
        #expect(SessionAutonomy.resolve(session: optedOut, links: [pr], repoNames: [], config: on) == nil)
        // ...or on, with the flag off globally.
        let optedIn = Session(id: id, name: "s", experimentOverrides: ["session.autonomy": true], autonomy: .stop)
        #expect(SessionAutonomy.resolve(session: optedIn, links: [], repoNames: [], config: off)
            == .init(mode: .stop, source: .set))
    }

    @Test func fullSendReposMatchSlugsAndGlobs() {
        let config = AppConfig(workspaces: [WorkspaceInfo(name: "A", fullSendRepos: ["acme/docs", "tools/*"])])
        #expect(config.defaultsToFullSend(repoSlugs: ["acme/docs"]))
        #expect(config.defaultsToFullSend(repoSlugs: ["ACME/Docs"]))
        #expect(config.defaultsToFullSend(repoSlugs: ["tools/anything"]))
        #expect(!config.defaultsToFullSend(repoSlugs: ["acme/api"]))
        #expect(config.defaultsToFullSend(repoSlugs: [], repoNames: ["docs"], workspaceNames: ["a"]))
        // A glob never matches a bare worktree name: its owner is unknown.
        #expect(!config.defaultsToFullSend(repoSlugs: [], repoNames: ["anything"], workspaceNames: ["A"]))
        #expect(!AppConfig().defaultsToFullSend(repoSlugs: ["acme/docs"], repoNames: ["docs"]))
    }

    /// One workspace's list never makes another workspace's session full-send
    /// (crow#1817 review): the session's own workspace decides.
    @Test func fullSendReposBelongToTheSessionsOwnWorkspace() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Acme", fullSendRepos: ["acme/tools"]),
            WorkspaceInfo(name: "Other", fullSendRepos: []),
        ])
        // Acme's own session: its PR, or its worktree's repo before a PR.
        #expect(config.defaultsToFullSend(repoSlugs: ["acme/tools"], workspaceNames: ["Acme"]))
        #expect(config.defaultsToFullSend(repoSlugs: [], repoNames: ["tools"], workspaceNames: ["Acme"]))
        // A session in Other: neither a bare `tools` (some other owner's) nor
        // even the same slug.
        #expect(!config.defaultsToFullSend(repoSlugs: [], repoNames: ["tools"], workspaceNames: ["Other"]))
        #expect(!config.defaultsToFullSend(repoSlugs: ["acme/tools"], workspaceNames: ["Other"]))
        // Workspace unknown (a worktree outside any workspace folder): the PR
        // slug against every list, never a bare name.
        #expect(config.defaultsToFullSend(repoSlugs: ["acme/tools"], workspaceNames: ["elsewhere"]))
        #expect(!config.defaultsToFullSend(repoSlugs: [], repoNames: ["tools"], workspaceNames: ["elsewhere"]))
        #expect(!config.defaultsToFullSend(repoSlugs: [], repoNames: ["tools"]))
    }

    @Test func aSessionsWorkspaceIsItsWorktreesFolder() throws {
        let config = try Self.flagOn(workspaces: [WorkspaceInfo(name: "Acme", fullSendRepos: ["acme/tools"])])
        let session = Session(name: "s")
        func worktree(_ path: String) -> SessionWorktree {
            SessionWorktree(sessionID: session.id, repoName: "tools", repoPath: path, worktreePath: path, branch: "b")
        }
        #expect(SessionAutonomy.workspaceFolder(ofWorktreePath: "/dev/Acme/tools-12-fix") == "Acme")
        #expect(SessionAutonomy.resolve(
            session: session, links: [], worktrees: [worktree("/dev/Acme/tools-12-fix")], config: config)
            == .init(mode: .send, source: .workspace))
        #expect(SessionAutonomy.resolve(
            session: session, links: [], worktrees: [worktree("/dev/Other/tools-12-fix")], config: config)
            == .init(mode: .stop, source: .noTicket))
    }

    /// A session may set its own mode only to full-stop (crow#1817 review).
    @Test func aSessionCanOnlyTightenItsOwnMode() {
        let me = UUID()
        let manager = UUID()
        #expect(SessionAutonomy.refusesSelfChange(caller: me, target: me, mode: .send))
        #expect(SessionAutonomy.refusesSelfChange(caller: me, target: me, mode: nil))
        #expect(!SessionAutonomy.refusesSelfChange(caller: me, target: me, mode: .stop))
        // The operator (no caller) and a Manager set it freely.
        #expect(!SessionAutonomy.refusesSelfChange(caller: nil, target: me, mode: .send))
        #expect(!SessionAutonomy.refusesSelfChange(caller: manager, target: me, mode: .send))
        #expect(!SessionAutonomy.refusesSelfChange(caller: manager, target: me, mode: nil))
    }

    @Test func prSlugsFromGitHubAndGitLab() {
        #expect(SessionAutonomy.prRepoSlug(fromURL: "https://github.com/Owner/Repo/pull/12") == "owner/repo")
        #expect(SessionAutonomy.prRepoSlug(fromURL: "https://gitlab.example.com/group/sub/proj/-/merge_requests/3")
            == "group/sub/proj")
        #expect(SessionAutonomy.prRepoSlug(fromURL: "https://github.com/owner/repo/issues/12") == nil)
        #expect(SessionAutonomy.prRepoSlug(fromURL: "not a url") == nil)
    }

    @Test func argumentsAndNames() {
        #expect(SessionAutonomy(argument: "send") == .send)
        #expect(SessionAutonomy(argument: " Full-Stop ") == .stop)
        #expect(SessionAutonomy(argument: "full-send") == .send)
        #expect(SessionAutonomy(argument: "go") == nil)
        #expect(SessionAutonomy.send.displayName == "full-send")
        #expect(SessionAutonomy.stop.displayName == "full-stop")
        #expect(SessionAutonomy.stop.seed.contains("crow mark-wip --session \"$CROW_SESSION_ID\""))
        #expect(SessionAutonomy.send.seed.contains("crow merge-gate"))
        // Both seeds leave the mode to the operator, and neither names the
        // command that changes it.
        for mode in [SessionAutonomy.send, .stop] {
            #expect(mode.seed.contains("don't change this session's mode yourself"))
            #expect(!mode.seed.contains("set-autonomy"))
        }
    }

    @Test func theFlagIsRegisteredPerSession() {
        #expect(ExperimentRegistry.all.contains(.sessionAutonomy))
        #expect(ExperimentSpec.sessionAutonomy.key == "session.autonomy")
        #expect(ExperimentSpec.sessionAutonomy.scope == .perSession)
        #expect(ExperimentSpec.sessionAutonomy.issue == 1817)
    }

    // MARK: Persistence

    @Test func theModeRoundTrips() throws {
        let session = Session(name: "m", autonomy: .send, autonomySeeded: .stop)
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(decoded.autonomy == .send)
        #expect(decoded.autonomySeeded == .stop)
    }

    @Test func oldSessionFilesStillDecode() throws {
        // A session written before crow#1817 has no `autonomy` key.
        let id = UUID()
        let old = #"{"id":"\#(id.uuidString)","name":"old","status":"active","createdAt":0,"updatedAt":0}"#
        let decoded = try JSONDecoder().decode(Session.self, from: Data(old.utf8))
        #expect(decoded.id == id)
        #expect(decoded.autonomy == nil)
        #expect(decoded.autonomySeeded == nil)
    }

    @Test func anUnknownModeDecodesAsNone() throws {
        // A newer build's mode must not lose the whole session.
        let old = #"{"id":"\#(UUID().uuidString)","name":"x","status":"active","createdAt":0,"updatedAt":0,"autonomy":"turbo","autonomySeeded":7}"#
        let decoded = try JSONDecoder().decode(Session.self, from: Data(old.utf8))
        #expect(decoded.name == "x")
        #expect(decoded.autonomy == nil)
        #expect(decoded.autonomySeeded == nil)
    }

    @Test func workspaceFullSendReposRoundTripAndDefaultEmpty() throws {
        let ws = WorkspaceInfo(name: "A", fullSendRepos: ["acme/docs"])
        let decoded = try JSONDecoder().decode(WorkspaceInfo.self, from: JSONEncoder().encode(ws))
        #expect(decoded.fullSendRepos == ["acme/docs"])
        let old = #"{"id":"\#(UUID().uuidString)","name":"B","provider":"github","cli":"gh"}"#
        #expect(try JSONDecoder().decode(WorkspaceInfo.self, from: Data(old.utf8)).fullSendRepos == [])
    }
}
