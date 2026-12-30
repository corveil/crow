import Foundation

/// Who merges a session's PR: the one merge setting per PR (crow#1977).
///
/// Every work session has one, stored on it (``Session/mergeSetting``), and so
/// has a Manager while a PR is linked to it (crow#2089). crowd enforces it; the
/// agent only decides what counts as pushback. The `crow:merge` label on the PR
/// mirrors it: on for ``ship``, off otherwise.
///
/// It replaced crow#1817's full-send and full-stop modes, the label as a rule
/// of its own, and the CI queue's separate list. The type and the verb
/// (`crow set-autonomy`) keep their names, and the old words still parse.
public enum SessionAutonomy: String, Codable, Sendable, CaseIterable {
    /// Crow merges the PR when the merge gate passes.
    case ship
    /// Crow never merges it on its own. Once it is approved, the session
    /// shows as needing the operator, who picks Ship or Hold.
    case ask
    /// Crow leaves it alone: no merge, no branch update for being behind, no
    /// full suite, and no question. The operator's **Merge PR** still works.
    case hold

    /// `Ship`, `Ask me` or `Hold`, as messages and the web UI name it.
    public var displayName: String {
        switch self {
        case .ship: return "Ship"
        case .ask: return "Ask me"
        case .hold: return "Hold"
        }
    }

    /// Parse a CLI or RPC value, case ignored: `ship`, `ask` (also `ask-me`,
    /// `ask me`) or `hold`. crow#1817's words map onto them: `send` and
    /// `full-send` to ship, `stop` and `full-stop` to hold. Nil for anything
    /// else.
    public init?(argument raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ship", "send", "full-send": self = .ship
        case "ask", "ask-me", "ask me": self = .ask
        case "hold", "stop", "full-stop": self = .hold
        default: return nil
        }
    }

    /// The word a dispatch run carries (crow#1822). An older Crow on the other
    /// machine knows only crow#1817's words, so Ship and Hold go as those. Ask
    /// me has none: an older machine refuses the run and says why.
    public var dispatchWord: String {
        switch self {
        case .ship: return "full-send"
        case .ask: return "ask"
        case .hold: return "full-stop"
        }
    }

    /// How freely Crow may act: Hold, then Ask me, then Ship.
    private var looseness: Int {
        switch self {
        case .hold: return 0
        case .ask: return 1
        case .ship: return 2
        }
    }

    /// Whether this lets Crow do more than `other` does.
    public func isLooser(than other: SessionAutonomy) -> Bool { looseness > other.looseness }

    /// Where a setting came from.
    public enum Source: String, Codable, Sendable, Equatable {
        /// Someone set it: `crow set-autonomy`, `new-session --autonomy`, or
        /// the web UI.
        case set
        /// The `crow:merge` label on the PR: there when Crow first saw it, or
        /// added or removed on GitHub since.
        case label
        /// The session's workspace: ``WorkspaceInfo/fullSendRepos`` or
        /// ``WorkspaceInfo/defaultMergeSetting``.
        case workspace
        /// Nobody chose: Ask me.
        case `default`
    }

    /// The setting in force and where it came from.
    public struct Resolution: Sendable, Equatable {
        public let mode: SessionAutonomy
        public let source: Source

        public init(mode: SessionAutonomy, source: Source) {
            self.mode = mode
            self.source = source
        }
    }

    /// Whether `session` has a merge setting. A review session never does: its
    /// PR is someone else's. A Manager does while it has a PR link (crow#2089):
    /// it is that PR's session then, and without one there is nothing to merge.
    public static func applies(to session: Session, links: [SessionLink]) -> Bool {
        switch session.kind {
        case .review: return false
        case .manager: return links.contains { $0.linkType == .pr }
        case .work, .job: return true
        }
    }

    /// The setting stored for `session`, when it counts for the PR it links
    /// now. A Manager outlives its PRs, so what was chosen for one says
    /// nothing about the next: a Manager's setting counts only for the PR
    /// crowd stored it for.
    public static func stored(for session: Session, links: [SessionLink]) -> StoredMergeSetting? {
        guard applies(to: session, links: links), let stored = session.mergeSetting else { return nil }
        guard session.isManager else { return stored }
        guard let url = links.first(where: { $0.linkType == .pr })?.url,
              stored.label?.prURL.caseInsensitiveCompare(url) == .orderedSame else { return nil }
        return stored
    }

    /// The setting a session starts with, before anyone chose and with no
    /// `crow:merge` on its PR. In order:
    ///
    /// 1. Ticketless, in a repo its workspace lists in
    ///    ``WorkspaceInfo/fullSendRepos`` → Ship.
    /// 2. Its workspace's ``WorkspaceInfo/defaultMergeSetting``.
    /// 3. Ask me.
    public static func startingSetting(
        hasTicket: Bool, listedToShip: Bool, workspaceDefault: SessionAutonomy?
    ) -> Resolution {
        if !hasTicket, listedToShip { return Resolution(mode: .ship, source: .workspace) }
        if let workspaceDefault { return Resolution(mode: workspaceDefault, source: .workspace) }
        return Resolution(mode: .ask, source: .default)
    }

    /// ``startingSetting(hasTicket:listedToShip:workspaceDefault:)`` for a
    /// session. `links` are the session's links: a ticket link counts as a
    /// ticket, and PR links name the repos matched against
    /// ``WorkspaceInfo/fullSendRepos``. `repoNames` are its worktrees' repo
    /// names, for a session with no PR yet, and `workspaceNames` the folders
    /// they sit in: see ``AppConfig/defaultsToShip(repoSlugs:repoNames:workspaceNames:)``.
    ///
    /// A Manager starts as Ask me whatever its workspace says (crow#2089):
    /// those defaults are for the sessions that were started to make a PR.
    public static func startingSetting(
        session: Session, links: [SessionLink], repoNames: [String], workspaceNames: [String] = [],
        config: AppConfig?
    ) -> Resolution {
        guard !session.isManager, let config else { return Resolution(mode: .ask, source: .default) }
        let hasTicket = session.effectiveTicketURL(from: links) != nil
        let prSlugs = links.filter { $0.linkType == .pr }.compactMap { prRepoSlug(fromURL: $0.url) }
        return startingSetting(
            hasTicket: hasTicket,
            listedToShip: !hasTicket && config.defaultsToShip(
                repoSlugs: prSlugs, repoNames: repoNames, workspaceNames: workspaceNames),
            workspaceDefault: config.defaultMergeSetting(workspaceNames: workspaceNames))
    }

    /// The setting in force for a session: the stored one, else the one it
    /// starts with. Nil for a review session, and for a Manager with no PR
    /// linked. crowd stores the starting one when it first sees the PR, so a
    /// later change to a default doesn't move a PR that is already open.
    public static func resolve(
        session: Session, links: [SessionLink], repoNames: [String], workspaceNames: [String] = [],
        config: AppConfig?
    ) -> Resolution? {
        guard applies(to: session, links: links) else { return nil }
        if let stored = stored(for: session, links: links) { return Resolution(mode: stored.mode, source: stored.source) }
        return startingSetting(
            session: session, links: links, repoNames: repoNames, workspaceNames: workspaceNames, config: config)
    }

    /// The same, from the session's worktrees: their repo names and the
    /// workspace folders they sit in.
    public static func resolve(
        session: Session, links: [SessionLink], worktrees: [SessionWorktree], config: AppConfig?
    ) -> Resolution? {
        resolve(
            session: session, links: links, repoNames: worktrees.map(\.repoName),
            workspaceNames: worktrees.map { workspaceFolder(ofWorktreePath: $0.worktreePath) }, config: config)
    }

    /// The starting setting, from the session's worktrees.
    public static func startingSetting(
        session: Session, links: [SessionLink], worktrees: [SessionWorktree], config: AppConfig?
    ) -> Resolution {
        startingSetting(
            session: session, links: links, repoNames: worktrees.map(\.repoName),
            workspaceNames: worktrees.map { workspaceFolder(ofWorktreePath: $0.worktreePath) }, config: config)
    }

    /// The folder a worktree sits in: its workspace's name, since a worktree
    /// path is `{devRoot}/{workspace}/{dir}` (CROW-1396).
    public static func workspaceFolder(ofWorktreePath path: String) -> String {
        ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
    }

    /// Whether Crow refuses `caller` moving `target` from `current` to `mode`
    /// (nil goes back to the default). A session may only tighten its own
    /// setting (Ship to Ask me to Hold) or leave it as it is; loosening it is
    /// the operator's call, in the web UI or with `crow set-autonomy` from a
    /// Manager. `caller` is the CLI's `$CROW_SESSION_ID`, which the caller
    /// declares itself, so this stops an agent following an instruction, not
    /// one set on getting round it.
    public static func refusesSelfChange(
        caller: UUID?, target: UUID, from current: SessionAutonomy?, to mode: SessionAutonomy?
    ) -> Bool {
        guard caller == target else { return false }
        guard let mode else { return true }
        return mode.isLooser(than: current ?? .ask)
    }

    /// `owner/repo` from a GitHub `…/owner/repo/pull/N` or GitLab
    /// `…/group/project/-/merge_requests/N` URL, lowercased; nil otherwise.
    public static func prRepoSlug(fromURL url: String) -> String? {
        guard let parsed = URL(string: url), parsed.host != nil else { return nil }
        let parts = parsed.path.split(separator: "/").map(String.init)
        if let pull = parts.firstIndex(of: "pull"), pull >= 2 {
            return "\(parts[pull - 2])/\(parts[pull - 1])".lowercased()
        }
        if let dash = parts.firstIndex(of: "-"), dash >= 2, parts.count > dash + 1, parts[dash + 1] == "merge_requests" {
            return parts[..<dash].joined(separator: "/").lowercased()
        }
        return nil
    }

    // MARK: - Seeds

    /// What an agent does on pushback, in every contract but Ship's.
    private static let pushback = """
    When someone pushes back on the PR (says it is wrong, asks for a different approach, or asks you to stop), run this once, then address the feedback:

    ```bash
    crow mark-wip --session "$CROW_SESSION_ID"
    ```

    It turns the PR into a draft and prefixes its title with `WIP: `. Running it again changes nothing. Leave the PR as a draft; the person who pushed back marks it ready.
    """

    /// The rule every contract ends with. "Merge it" from the operator is
    /// theirs to press: the setting is one click away for them.
    private static let operatorsChoice = """
    The merge setting is the operator's choice. Don't loosen it yourself, and don't add or remove the `crow:merge` label, which mirrors it. If someone asks you to merge the PR, tell them to choose Ship in Crow or press Merge PR.
    """

    /// The contract a Ship session's agent is given (its seed).
    public static let shipSeed = """
    This PR is set to **Ship**: Crow merges it once it is approved, its checks pass and the merge gate has nothing else against it (`crow merge-gate --pr <url>` shows what still holds it). Crow puts `crow:merge` on it, except while it has `ci:full`, when that would run its suite again. Don't approve or merge the PR yourself. If the work isn't ready, open the PR as a draft.
    """

    /// The contract an Ask me session's agent is given.
    public static let askSeed = """
    This PR is set to **Ask me**: Crow doesn't merge it on its own. Once it is approved, Crow asks the operator whether to ship it. Don't merge it yourself.
    """

    /// The contract a Hold session's agent is given: crowd enforces the merge
    /// side, so past that it says only what the agent decides.
    public static let holdSeed = """
    This PR is on **Hold**: Crow never merges it, never updates its branch for being behind, and never starts its full test suite. A person decides when it moves. Don't merge it, add `ci:full` or rebase it for being behind.
    """

    /// The seed for this setting.
    public var seed: String {
        switch self {
        case .ship: return [Self.shipSeed, Self.operatorsChoice].joined(separator: "\n\n")
        case .ask: return [Self.askSeed, Self.pushback, Self.operatorsChoice].joined(separator: "\n\n")
        case .hold: return [Self.holdSeed, Self.pushback, Self.operatorsChoice].joined(separator: "\n\n")
        }
    }
}

/// A session's merge setting as `store.json` keeps it (crow#1977).
public struct StoredMergeSetting: Codable, Sendable, Equatable {
    public var mode: SessionAutonomy
    public var source: SessionAutonomy.Source
    /// What crowd last knew of `crow:merge` on the session's PR. A poll that
    /// sees the label differ from this saw a person change it on GitHub; a
    /// poll that sees it agree while the setting says otherwise has a label
    /// to write. Nil until crowd has seen the PR.
    public var label: SeenLabel?

    /// Whether `crow:merge` was on a PR.
    public struct SeenLabel: Codable, Sendable, Equatable {
        public var prURL: String
        public var present: Bool

        public init(prURL: String, present: Bool) {
            self.prURL = prURL
            self.present = present
        }
    }

    public init(mode: SessionAutonomy, source: SessionAutonomy.Source, label: SeenLabel? = nil) {
        self.mode = mode
        self.source = source
        self.label = label
    }

    /// Tolerant past the mode: an unknown source reads as someone's choice,
    /// so nothing later overrides it, and an unreadable label as not seen.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decode(SessionAutonomy.self, forKey: .mode)
        source = (try? c.decodeIfPresent(SessionAutonomy.Source.self, forKey: .source)) ?? nil ?? .set
        label = (try? c.decodeIfPresent(SeenLabel.self, forKey: .label)) ?? nil
    }

    /// The one setting of a PR that several sessions link, from each one's
    /// own. One somebody chose beats a session's default, and of those left
    /// the one that lets Crow do least applies: linking a PR someone put on
    /// Hold never makes it Ship. Nil only for an empty list.
    public static func shared(_ settings: [StoredMergeSetting]) -> StoredMergeSetting? {
        let chosen = settings.filter { $0.source == .set || $0.source == .label }
        var tightest: StoredMergeSetting?
        for setting in chosen.isEmpty ? settings : chosen {
            if let current = tightest, !current.mode.isLooser(than: setting.mode) { continue }
            tightest = setting
        }
        return tightest
    }

    /// Whether `crow:merge` was last known to be on the PR at `url`, or nil
    /// when crowd hasn't seen that PR.
    public func labelSeen(onPR url: String) -> Bool? {
        label.flatMap { $0.prURL == url ? $0.present : nil }
    }

    /// Whether the PR at `url` is set to Ship and crowd never put `crow:merge`
    /// on it, so a missing label says nothing. crowd doesn't add it while the
    /// PR has `ci:full`: GitHub would run the full suite again for it. False
    /// once the label was seen, since then a person took it off.
    public func shipsUnlabeled(onPR url: String) -> Bool {
        mode == .ship && labelSeen(onPR: url) == false
    }
}

/// crow#1817's two merge modes, as builds before crow#1977 store and read
/// them. ``Session`` keeps writing them beside the setting so that an older
/// build opening the same `store.json` merges nothing it shouldn't: it reads
/// Ask me and Hold alike as full-stop.
public enum LegacyMergeMode: String, Codable, Sendable {
    case send
    case stop

    public init(_ setting: SessionAutonomy) {
        self = setting == .ship ? .send : .stop
    }

    /// What it migrates to. A full-stop someone chose is Hold; a full-stop
    /// nobody chose was never stored (``MergeSettingMigration``).
    public var setting: SessionAutonomy {
        switch self {
        case .send: return .ship
        case .stop: return .hold
        }
    }
}
