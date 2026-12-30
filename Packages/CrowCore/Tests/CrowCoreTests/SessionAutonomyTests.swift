import Foundation
import Testing
@testable import CrowCore

/// crow#1977: the one merge setting per PR, Ship, Ask me or Hold.
@Suite("SessionAutonomy: the merge setting (crow#1977)")
struct SessionAutonomyTests {
    typealias Resolution = SessionAutonomy.Resolution

    static let id = UUID()
    static let session = Session(id: id, name: "s")
    static let ticketed = Session(id: id, name: "s", ticketURL: "https://github.com/acme/docs/issues/1")

    static func pr(_ slug: String) -> SessionLink {
        SessionLink(sessionID: id, label: "PR #3", url: "https://github.com/\(slug)/pull/3", linkType: .pr)
    }

    static func worktree(_ path: String, repo: String = "tools") -> SessionWorktree {
        SessionWorktree(sessionID: id, repoName: repo, repoPath: path, worktreePath: path, branch: "b")
    }

    static func decode(_ extra: String) throws -> Session {
        let json = #"{"id":"\#(UUID().uuidString)","name":"old","status":"active","createdAt":0,"updatedAt":0\#(extra)}"#
        return try JSONDecoder().decode(Session.self, from: Data(json.utf8))
    }

    // MARK: Defaults

    struct Start: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let hasTicket: Bool
        let listed: Bool
        let workspace: SessionAutonomy?
        let expected: Resolution
        init(_ name: String, ticket: Bool, listed: Bool, workspace: SessionAutonomy?, _ expected: Resolution) {
            testDescription = name
            hasTicket = ticket
            self.listed = listed
            self.workspace = workspace
            self.expected = expected
        }
    }

    @Test(arguments: [
        Start("ticketless: Ask me", ticket: false, listed: false, workspace: nil, .init(mode: .ask, source: .default)),
        Start("ticketed: Ask me", ticket: true, listed: false, workspace: nil, .init(mode: .ask, source: .default)),
        Start("a workspace default, ticketless", ticket: false, listed: false, workspace: .ship,
              .init(mode: .ship, source: .workspace)),
        Start("a workspace default, ticketed", ticket: true, listed: false, workspace: .hold,
              .init(mode: .hold, source: .workspace)),
        Start("ticketless in a repo listed to ship", ticket: false, listed: true, workspace: .hold,
              .init(mode: .ship, source: .workspace)),
        Start("the ship list is for ticketless sessions", ticket: true, listed: true, workspace: nil,
              .init(mode: .ask, source: .default)),
    ])
    func whatASessionStartsWith(_ c: Start) {
        #expect(SessionAutonomy.startingSetting(
            hasTicket: c.hasTicket, listedToShip: c.listed, workspaceDefault: c.workspace) == c.expected)
    }

    @Test func aSessionReadsItsTicketItsRepoAndItsWorkspace() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Acme", fullSendRepos: ["acme/docs"]),
            WorkspaceInfo(name: "Careful", defaultMergeSetting: .hold),
        ])
        func resolve(_ session: Session, _ links: [SessionLink] = [], _ worktrees: [SessionWorktree] = []) -> Resolution? {
            SessionAutonomy.resolve(session: session, links: links, worktrees: worktrees, config: config)
        }
        #expect(resolve(Self.session, [Self.pr("Acme/Docs")]) == .init(mode: .ship, source: .workspace))
        #expect(resolve(Self.session, [Self.pr("acme/api")]) == .init(mode: .ask, source: .default))
        // No PR yet: the worktree's repo name, read in the session's own workspace.
        #expect(resolve(Self.session, [], [Self.worktree("/dev/Acme/docs-1", repo: "docs")])
            == .init(mode: .ship, source: .workspace))
        // A ticket link, or ticketURL, counts as a ticket.
        let ticket = SessionLink(
            sessionID: Self.id, label: "Issue", url: "https://github.com/acme/docs/issues/1", linkType: .ticket)
        #expect(resolve(Self.session, [ticket, Self.pr("acme/docs")])?.mode == .ask)
        #expect(resolve(Self.ticketed, [Self.pr("acme/docs")])?.mode == .ask)
        // The workspace's own default, for either.
        #expect(resolve(Self.ticketed, [], [Self.worktree("/dev/careful/x-1")]) == .init(mode: .hold, source: .workspace))
        // A stored setting wins over all of it.
        let set = Session(id: Self.id, name: "s", mergeSetting: .init(mode: .hold, source: .set))
        #expect(resolve(set, [Self.pr("acme/docs")]) == .init(mode: .hold, source: .set))
        // Without a config, the safe default.
        #expect(SessionAutonomy.resolve(session: Self.session, links: [], repoNames: [], config: nil)
            == .init(mode: .ask, source: .default))
    }

    @Test(arguments: [SessionKind.manager, .review])
    func aReviewSessionOrAManagerWithNoPRHasNone(kind: SessionKind) {
        let session = Session(name: "m", kind: kind, mergeSetting: .init(mode: .ship, source: .set))
        let ticket = SessionLink(
            sessionID: session.id, label: "Issue", url: "https://github.com/acme/docs/issues/1", linkType: .ticket)
        for links in [[], [ticket]] {
            #expect(SessionAutonomy.resolve(session: session, links: links, repoNames: [], config: AppConfig()) == nil)
        }
        let withPR = SessionAutonomy.resolve(
            session: session, links: [Self.pr("acme/docs")], repoNames: [], config: AppConfig())
        #expect((withPR == nil) == (kind == .review))
    }

    /// crow#2089: neither the ship list nor the workspace's default moves a
    /// Manager's PR, where they do move a work session's.
    @Test func aManagersPRStartsAsAskMeWhateverTheDefaults() {
        let manager = Session(id: Self.id, name: "Manager 2", kind: .manager)
        for workspace in [
            WorkspaceInfo(name: "Acme", fullSendRepos: ["acme/docs"]),
            WorkspaceInfo(name: "Acme", defaultMergeSetting: .ship),
        ] {
            func start(_ session: Session) -> SessionAutonomy.Resolution? {
                SessionAutonomy.resolve(
                    session: session, links: [Self.pr("acme/docs")], repoNames: ["docs"], workspaceNames: ["Acme"],
                    config: AppConfig(workspaces: [workspace]))
            }
            #expect(start(manager) == .init(mode: .ask, source: .default))
            #expect(start(Self.session)?.mode == .ship)
        }
    }

    /// A Manager outlives its PRs, so a choice counts for the PR it was made for.
    @Test func aManagersStoredSettingCountsForItsPROnly() {
        let docs = Self.pr("acme/docs")
        func resolve(_ kind: SessionKind, label: StoredMergeSetting.SeenLabel?) -> SessionAutonomy? {
            var stored = StoredMergeSetting(mode: .ship, source: .set)
            stored.label = label
            let session = Session(id: Self.id, name: "m", kind: kind, mergeSetting: stored)
            return SessionAutonomy.resolve(session: session, links: [docs], repoNames: [], config: AppConfig())?.mode
        }
        #expect(resolve(.manager, label: .init(prURL: docs.url, present: true)) == .ship)
        #expect(resolve(.manager, label: .init(prURL: docs.url.uppercased(), present: false)) == .ship)
        #expect(resolve(.manager, label: .init(prURL: Self.pr("acme/api").url, present: true)) == .ask)
        #expect(resolve(.manager, label: nil) == .ask)
        #expect(resolve(.work, label: nil) == .ship)
    }

    @Test func twoWorkspacesThatDisagreeGiveTheTighterDefault() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "A", defaultMergeSetting: .ship), WorkspaceInfo(name: "B", defaultMergeSetting: .hold),
            WorkspaceInfo(name: "C"),
        ])
        #expect(config.defaultMergeSetting(workspaceNames: ["a", "b"]) == .hold)
        #expect(config.defaultMergeSetting(workspaceNames: ["A", "C"]) == .ship)
        #expect(config.defaultMergeSetting(workspaceNames: ["C"]) == nil)
        #expect(config.defaultMergeSetting(workspaceNames: []) == nil)
    }

    // MARK: The ship list

    @Test func shipReposMatchSlugsAndGlobs() {
        let config = AppConfig(workspaces: [WorkspaceInfo(name: "A", fullSendRepos: ["acme/docs", "tools/*"])])
        #expect(config.defaultsToShip(repoSlugs: ["acme/docs"]))
        #expect(config.defaultsToShip(repoSlugs: ["ACME/Docs"]))
        #expect(config.defaultsToShip(repoSlugs: ["tools/anything"]))
        #expect(!config.defaultsToShip(repoSlugs: ["acme/api"]))
        #expect(config.defaultsToShip(repoSlugs: [], repoNames: ["docs"], workspaceNames: ["a"]))
        // A glob never matches a bare worktree name: its owner is unknown.
        #expect(!config.defaultsToShip(repoSlugs: [], repoNames: ["anything"], workspaceNames: ["A"]))
        #expect(!AppConfig().defaultsToShip(repoSlugs: ["acme/docs"], repoNames: ["docs"]))
    }

    /// One workspace's list never makes another workspace's session Ship
    /// (crow#1817 review): the session's own workspace decides.
    @Test func shipReposBelongToTheSessionsOwnWorkspace() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Acme", fullSendRepos: ["acme/tools"]),
            WorkspaceInfo(name: "Other", fullSendRepos: []),
        ])
        #expect(config.defaultsToShip(repoSlugs: ["acme/tools"], workspaceNames: ["Acme"]))
        #expect(config.defaultsToShip(repoSlugs: [], repoNames: ["tools"], workspaceNames: ["Acme"]))
        #expect(!config.defaultsToShip(repoSlugs: [], repoNames: ["tools"], workspaceNames: ["Other"]))
        #expect(!config.defaultsToShip(repoSlugs: ["acme/tools"], workspaceNames: ["Other"]))
        // Workspace unknown (a worktree outside any workspace folder): the PR
        // slug against every list, never a bare name.
        #expect(config.defaultsToShip(repoSlugs: ["acme/tools"], workspaceNames: ["elsewhere"]))
        #expect(!config.defaultsToShip(repoSlugs: [], repoNames: ["tools"], workspaceNames: ["elsewhere"]))
        #expect(!config.defaultsToShip(repoSlugs: [], repoNames: ["tools"]))
        #expect(SessionAutonomy.workspaceFolder(ofWorktreePath: "/dev/Acme/tools-12-fix") == "Acme")
    }

    // MARK: Changing its own

    /// A session may only tighten its own setting.
    @Test func aSessionCanOnlyTightenItsOwnSetting() {
        let me = UUID()
        func refused(_ from: SessionAutonomy?, _ to: SessionAutonomy?, caller: UUID? = nil, me own: Bool = true) -> Bool {
            SessionAutonomy.refusesSelfChange(caller: own ? me : caller, target: me, from: from, to: to)
        }
        for (from, to) in [(SessionAutonomy.hold, SessionAutonomy.ask), (.hold, .ship), (.ask, .ship)] {
            #expect(refused(from, to), "\(from) to \(to) loosens it")
            #expect(!refused(to, from), "\(to) to \(from) tightens it")
            // The operator (no caller) and a Manager set it freely.
            #expect(!refused(from, to, me: false))
            #expect(!refused(from, to, caller: UUID(), me: false))
        }
        for same in SessionAutonomy.allCases { #expect(!refused(same, same)) }
        #expect(refused(.hold, nil), "back to the default may loosen it")
        #expect(refused(.ship, nil))
        #expect(!refused(.hold, nil, me: false))
        #expect(refused(nil, .ship), "nothing stored is Ask me")
    }

    @Test func prSlugsFromGitHubAndGitLab() {
        #expect(SessionAutonomy.prRepoSlug(fromURL: "https://github.com/Owner/Repo/pull/12") == "owner/repo")
        #expect(SessionAutonomy.prRepoSlug(fromURL: "https://gitlab.example.com/group/sub/proj/-/merge_requests/3")
            == "group/sub/proj")
        #expect(SessionAutonomy.prRepoSlug(fromURL: "https://github.com/owner/repo/issues/12") == nil)
        #expect(SessionAutonomy.prRepoSlug(fromURL: "not a url") == nil)
    }

    @Test func theThreeWordsAndTheOldOnes() {
        for (word, setting) in [
            ("ship", SessionAutonomy.ship), ("Ask", .ask), ("ask me", .ask), ("ask-me", .ask), (" HOLD ", .hold),
            // crow#1817's words still work.
            ("send", .ship), ("full-send", .ship), ("stop", .hold), (" Full-Stop ", .hold),
        ] {
            #expect(SessionAutonomy(argument: word) == setting, "\(word)")
        }
        #expect(SessionAutonomy(argument: "go") == nil)
        #expect(SessionAutonomy.allCases.map(\.displayName) == ["Ship", "Ask me", "Hold"])
    }

    @Test func theSeedsSayWhatTheAgentDecides() {
        let wip = "crow mark-wip --session \"$CROW_SESSION_ID\""
        #expect(SessionAutonomy.ask.seed.contains(wip))
        #expect(SessionAutonomy.hold.seed.contains(wip))
        #expect(!SessionAutonomy.ship.seed.contains(wip))
        #expect(SessionAutonomy.ship.seed.contains("crow merge-gate"))
        // Each leaves the setting to the operator, and none names the command
        // that changes it.
        for mode in SessionAutonomy.allCases {
            #expect(mode.seed.contains("**\(mode.displayName)**"))
            #expect(mode.seed.contains("Don't loosen it yourself"))
            #expect(!mode.seed.contains("set-autonomy"))
        }
    }

    @Test func theTrialFlagIsGone() {
        #expect(!ExperimentRegistry.all.contains { $0.key == "session.autonomy" })
    }

    // MARK: Persistence

    @Test func theSettingRoundTrips() throws {
        let stored = StoredMergeSetting(
            mode: .ask, source: .label, label: .init(prURL: "https://github.com/a/b/pull/1", present: false))
        let session = Session(name: "m", mergeSetting: stored, mergeSettingSeeded: .hold)
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(decoded.mergeSetting == stored)
        #expect(decoded.mergeSettingSeeded == .hold)
        #expect(stored.labelSeen(onPR: "https://github.com/a/b/pull/1") == false)
        #expect(stored.labelSeen(onPR: "https://github.com/a/b/pull/2") == nil, "another PR's label isn't this one's")
    }

    @Test func storesFromBeforeAnyModeDecodeAsUnset() throws {
        let decoded = try Self.decode("")
        #expect(decoded.mergeSetting == nil)
        #expect(decoded.mergeSettingSeeded == nil)
    }

    @Test func anUnknownValueDecodesAsUnsetNotAsALostSession() throws {
        let decoded = try Self.decode(#","mergeSetting":{"mode":"turbo"},"mergeSettingSeeded":7,"autonomy":3"#)
        #expect(decoded.name == "old")
        #expect(decoded.mergeSetting == nil)
        #expect(decoded.mergeSettingSeeded == nil)
        // A readable mode with an unknown source is someone's choice.
        #expect(try Self.decode(#","mergeSetting":{"mode":"hold","source":"moon","label":1}"#).mergeSetting
            == .init(mode: .hold, source: .set))
    }

    @Test func workspaceSettingsRoundTripAndDefaultEmpty() throws {
        let ws = WorkspaceInfo(name: "A", fullSendRepos: ["acme/docs"], defaultMergeSetting: .hold)
        let decoded = try JSONDecoder().decode(WorkspaceInfo.self, from: JSONEncoder().encode(ws))
        #expect(decoded.fullSendRepos == ["acme/docs"])
        #expect(decoded.defaultMergeSetting == .hold)
        let old = #"{"id":"\#(UUID().uuidString)","name":"B","provider":"github","cli":"gh"}"#
        let plain = try JSONDecoder().decode(WorkspaceInfo.self, from: Data(old.utf8))
        #expect(plain.fullSendRepos == [])
        #expect(plain.defaultMergeSetting == nil)
        let odd = #"{"id":"\#(UUID().uuidString)","name":"B","provider":"github","cli":"gh","defaultMergeSetting":"yolo"}"#
        #expect(try JSONDecoder().decode(WorkspaceInfo.self, from: Data(odd.utf8)).defaultMergeSetting == nil)
    }

    // MARK: Migration

    /// A stored mode was someone's choice: full-send is Ship, full-stop Hold.
    @Test func aStoredModeMigratesAsItDecodes() throws {
        let send = try Self.decode(#","autonomy":"send","autonomySeeded":"send""#)
        #expect(send.mergeSetting == .init(mode: .ship, source: .set))
        #expect(send.mergeSettingSeeded == .ship)
        let stop = try Self.decode(#","autonomy":"stop","autonomySeeded":"stop""#)
        #expect(stop.mergeSetting == .init(mode: .hold, source: .set))
        #expect(stop.mergeSettingSeeded == .hold)
        // The new key wins over the old one beside it.
        #expect(try Self.decode(#","autonomy":"stop","mergeSetting":{"mode":"ask","source":"default"}"#).mergeSetting
            == .init(mode: .ask, source: .default))
    }

    static func config(trialOn: Bool, shipRepos: [String] = []) -> AppConfig {
        var config = AppConfig(workspaces: [WorkspaceInfo(name: "Acme", fullSendRepos: shipRepos)])
        if trialOn { try? ExperimentFlags.startTrial(MergeSettingMigration.retiredFlag, now: Date(), in: &config) }
        return config
    }

    static func migrated(
        _ session: Session, links: [SessionLink] = [], worktrees: [SessionWorktree] = [], config: AppConfig
    ) -> Session {
        var session = session
        _ = MergeSettingMigration.migrate(&session, links: links, worktrees: worktrees, config: config)
        return session
    }

    /// A full-stop nobody chose, the no-ticket default, is Ask me.
    @Test func aDefaultFullStopMigratesToAskMe() {
        var session = Self.session
        session.mergeSettingSeeded = .hold
        let after = Self.migrated(session, config: Self.config(trialOn: true))
        #expect(after.mergeSetting == .init(mode: .ask, source: .default))
        #expect(after.mergeSettingSeeded == .ask, "its agent isn't told again")
        // A ticketless session its workspace made full-send is Ship.
        #expect(Self.migrated(
            Self.session, worktrees: [Self.worktree("/dev/Acme/tools-1")],
            config: Self.config(trialOn: true, shipRepos: ["acme/tools"])).mergeSetting
            == .init(mode: .ship, source: .workspace))
    }

    @Test func theMigrationLeavesEveryOtherSessionToItsLabel() {
        // The trial off: ticketless or not, the label decided, and still does.
        #expect(Self.migrated(Self.session, config: Self.config(trialOn: false)).mergeSetting == nil)
        #expect(Self.migrated(Self.ticketed, config: Self.config(trialOn: true)).mergeSetting == nil)
        // A choice stays, and it runs once.
        let hold = Session(name: "h", mergeSetting: .init(mode: .hold, source: .set))
        #expect(Self.migrated(hold, config: Self.config(trialOn: true)).mergeSetting == hold.mergeSetting)
        var again = Self.migrated(Self.session, config: Self.config(trialOn: true))
        #expect(!MergeSettingMigration.migrate(
            &again, links: [], worktrees: [], config: Self.config(trialOn: true)))
        // Neither a Manager nor a review session had one.
        for kind in [SessionKind.manager, .review] {
            var other = Session(name: "r", kind: kind)
            #expect(!MergeSettingMigration.migrate(
                &other, links: [Self.pr("acme/docs")], worktrees: [], config: Self.config(trialOn: true)))
            #expect(other.mergeSetting == nil)
        }
        // The trial turned off, or on, for one session.
        let out = Session(name: "o", experimentOverrides: ["session.autonomy": false])
        #expect(Self.migrated(out, config: Self.config(trialOn: true)).mergeSetting == nil)
        let optedIn = Session(name: "i", experimentOverrides: ["session.autonomy": true])
        #expect(Self.migrated(optedIn, config: Self.config(trialOn: false)).mergeSetting?.mode == .ask)
    }

    /// An older build reads crow#1817's keys: only Ship may merge, and Ask me
    /// reads as full-stop, not as "no mode", which would let a label merge it.
    @Test(arguments: [
        (SessionAutonomy.ship, "send"), (.ask, "stop"), (.hold, "stop"),
    ])
    func anOlderBuildMergesNothingItShouldnt(setting: SessionAutonomy, legacy: String) throws {
        struct OldSession: Decodable { var autonomy: String?; var autonomySeeded: String? }
        var session = Session(name: "m")
        #expect(try JSONDecoder().decode(OldSession.self, from: JSONEncoder().encode(session)).autonomy == nil)
        session.mergeSetting = .init(mode: setting, source: .set)
        session.mergeSettingSeeded = setting
        var old = try JSONDecoder().decode(OldSession.self, from: JSONEncoder().encode(session))
        #expect(old.autonomy == legacy)
        #expect(old.autonomySeeded == legacy)
        // The same when it is set at creation, and after a decode here.
        let created = Session(name: "c", mergeSetting: .init(mode: setting, source: .set))
        let reread = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(created))
        old = try JSONDecoder().decode(OldSession.self, from: JSONEncoder().encode(reread))
        #expect(old.autonomy == legacy)
        // The mode inside changing keeps the old key in step.
        session.mergeSetting?.mode = .hold
        #expect(try JSONDecoder().decode(OldSession.self, from: JSONEncoder().encode(session)).autonomy == "stop")
    }

    /// Only a Ship setting whose PR crowd saw without the label.
    @Test func shipsUnlabeledOnlyWhileTheLabelWasNeverSeen() {
        let url = "https://github.com/acme/tools/pull/42"
        func ships(_ mode: SessionAutonomy, _ present: Bool?, on pr: String = url) -> Bool {
            StoredMergeSetting(mode: mode, source: .set, label: present.map { .init(prURL: pr, present: $0) })
                .shipsUnlabeled(onPR: url)
        }
        #expect(ships(.ship, false))
        #expect(!ships(.ship, true), "a person took it off")
        #expect(!ships(.ship, nil))
        #expect(!ships(.ship, false, on: url + "0"))
        #expect(!ships(.ask, false))
        #expect(!ships(.hold, false))
    }
}
