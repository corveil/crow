import Foundation

/// Whether Crow may merge a session's PR on its own (crow#1817), behind the
/// `session.autonomy` trial flag (``ExperimentSpec/sessionAutonomy``).
///
/// crowd enforces the mode; the agent only decides what counts as pushback.
/// A session with no mode in force (the flag is off for it, or it has a ticket
/// and nobody set one) keeps the behavior from before the mode existed: the
/// `crow:merge` label decides.
public enum SessionAutonomy: String, Codable, Sendable, CaseIterable {
    /// Full-send: crowd adds `crow:merge` once the PR is ready for review (not
    /// a draft), and the watcher merges it only when the merge gate passes.
    case send
    /// Full-stop: Crow never merges the PR. `add-merge-label` is refused and
    /// the watcher skips the session. On pushback, the agent runs
    /// `crow mark-wip`, which turns the PR into a draft titled `WIP: …`. The
    /// operator's own **Merge PR** still merges it.
    case stop

    /// `full-send` or `full-stop`, as messages and the web menu name it.
    public var displayName: String {
        switch self {
        case .send: return "full-send"
        case .stop: return "full-stop"
        }
    }

    /// Parse a CLI or RPC value: `send`, `stop`, `full-send` or `full-stop`,
    /// case ignored. Nil for anything else.
    public init?(argument raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "send", "full-send": self = .send
        case "stop", "full-stop": self = .stop
        default: return nil
        }
    }

    /// Where the mode in force came from.
    public enum Source: String, Sendable, Equatable {
        /// Set on the session: `crow set-autonomy`, `new-session --autonomy`,
        /// or the web menu.
        case set
        /// A ticketless session in a repo its workspace lists in
        /// ``WorkspaceInfo/fullSendRepos``.
        case workspace
        /// A ticketless session anywhere else: the safe default.
        case noTicket = "no-ticket"
    }

    /// The mode in force and why.
    public struct Resolution: Sendable, Equatable {
        public let mode: SessionAutonomy
        public let source: Source

        public init(mode: SessionAutonomy, source: Source) {
            self.mode = mode
            self.source = source
        }
    }

    /// The mode in force, or nil when the `crow:merge` label decides (today's
    /// behavior). The rule, in order:
    ///
    /// 1. Managers and review sessions never have one: neither merges.
    /// 2. The flag is off for the session → nil, so behavior is unchanged.
    /// 3. The mode set on the session.
    /// 4. A session with a ticket → nil: the label decides, as before.
    /// 5. Ticketless: full-send when its workspace lists the repo in
    ///    ``WorkspaceInfo/fullSendRepos``, else full-stop.
    public static func resolve(
        kind: SessionKind, explicit: SessionAutonomy?, flagOn: Bool, hasTicket: Bool, fullSendDefault: Bool
    ) -> Resolution? {
        guard kind != .manager, kind != .review, flagOn else { return nil }
        if let explicit { return Resolution(mode: explicit, source: .set) }
        guard !hasTicket else { return nil }
        return fullSendDefault
            ? Resolution(mode: .send, source: .workspace)
            : Resolution(mode: .stop, source: .noTicket)
    }

    /// ``resolve(kind:explicit:flagOn:hasTicket:fullSendDefault:)`` for a
    /// session, reading the flag and the workspace lists from `config` (nil
    /// reads as the flag off). `links` are the session's links: a ticket link
    /// counts as a ticket, and PR links name the repos matched against
    /// ``WorkspaceInfo/fullSendRepos``. `repoNames` are its worktrees' repo
    /// names, for a session with no PR yet, and `workspaceNames` the folders
    /// they sit in: see ``AppConfig/defaultsToFullSend(repoSlugs:repoNames:workspaceNames:)``.
    public static func resolve(
        session: Session, links: [SessionLink], repoNames: [String], workspaceNames: [String] = [],
        config: AppConfig?
    ) -> Resolution? {
        guard let config, ExperimentFlags.isOn(.sessionAutonomy, session: session, in: config) else { return nil }
        let hasTicket = session.effectiveTicketURL(from: links) != nil
        let prSlugs = links.filter { $0.linkType == .pr }.compactMap { prRepoSlug(fromURL: $0.url) }
        return resolve(
            kind: session.kind, explicit: session.autonomy, flagOn: true, hasTicket: hasTicket,
            fullSendDefault: !hasTicket && session.autonomy == nil
                && config.defaultsToFullSend(repoSlugs: prSlugs, repoNames: repoNames, workspaceNames: workspaceNames))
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

    /// The folder a worktree sits in: its workspace's name, since a worktree
    /// path is `{devRoot}/{workspace}/{dir}` (CROW-1396).
    public static func workspaceFolder(ofWorktreePath path: String) -> String {
        ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
    }

    /// Whether `set-autonomy` refuses `caller` setting `target`'s mode to
    /// `mode` (nil clears it). A session may set its own mode only to
    /// full-stop; loosening it is the operator's call (the session menu, or
    /// `crow set-autonomy` from a Manager). `caller` is the CLI's
    /// `$CROW_SESSION_ID`, which the caller declares itself, so this stops an
    /// agent following an instruction, not one set on getting round it.
    public static func refusesSelfChange(caller: UUID?, target: UUID, mode: SessionAutonomy?) -> Bool {
        caller == target && mode != .stop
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

    /// The contract a full-stop session's agent is given (its seed): crowd
    /// enforces the merge side, so this says only what the agent decides,
    /// which is when the PR has met pushback.
    public static let fullStopSeed = """
    This session is **full-stop**: Crow never merges its PR, and `crow add-merge-label` is refused. A person reviews and merges it.

    When someone pushes back on the PR (says it is wrong, asks for a different approach, or asks you to stop), run this once, then address the feedback:

    ```bash
    crow mark-wip --session "$CROW_SESSION_ID"
    ```

    It turns the PR into a draft and prefixes its title with `WIP: `. Running it again changes nothing. Leave the PR as a draft; the person who pushed back marks it ready.

    The merge mode is the operator's choice: don't change this session's mode yourself.
    """

    /// The contract a full-send session's agent is given.
    public static let fullSendSeed = """
    This session is **full-send**: once the PR is ready for review (not a draft), Crow adds `crow:merge` itself and merges it when the merge gate passes (`crow merge-gate --pr <url>` shows what still holds it). Don't add the label or approve the PR yourself. If the work isn't ready, open the PR as a draft. The merge mode is the operator's choice: don't change this session's mode yourself.
    """

    /// The seed for this mode.
    public var seed: String {
        switch self {
        case .send: return Self.fullSendSeed
        case .stop: return Self.fullStopSeed
        }
    }
}
