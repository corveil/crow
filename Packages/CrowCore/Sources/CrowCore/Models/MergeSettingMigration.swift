import Foundation

/// The one-time move from crow#1817's modes to the merge setting (crow#1977).
///
/// A mode stored on a session needs nothing here: ``Session`` decodes
/// full-send as Ship and full-stop, which someone chose, as Hold. What the
/// store never held is the full-stop a ticketless session got by default while
/// the `session.autonomy` trial was on for it. Those become Ask me, before
/// crowd first looks at their PRs, so a `crow:merge` label left on one is
/// taken off rather than read as Ship. Every other session keeps following
/// its label, as it did.
public enum MergeSettingMigration {
    /// crow#1817's trial flag, gone from ``ExperimentRegistry``. Its state is
    /// still in `config.json`, and says which sessions had a default mode.
    static let retiredFlag = ExperimentSpec(
        key: "session.autonomy", summary: "Session merge modes, replaced by the merge setting (crow#1977).",
        owner: "dgershman", metric: "None: it is retired.", scope: .perSession, issue: 1817)

    /// Migrate `session` in place. True when it changed.
    public static func migrate(
        _ session: inout Session, links: [SessionLink], worktrees: [SessionWorktree], config: AppConfig?
    ) -> Bool {
        // A Manager had no mode to move (crow#2089).
        guard !session.isManager, SessionAutonomy.applies(to: session, links: links),
              session.mergeSetting == nil, let config,
              ExperimentFlags.isOn(retiredFlag, session: session, in: config),
              session.effectiveTicketURL(from: links) == nil else { return false }
        let start = SessionAutonomy.startingSetting(
            session: session, links: links, worktrees: worktrees, config: config)
        session.mergeSetting = StoredMergeSetting(mode: start.mode, source: start.source)
        // Its agent has the full-stop contract, which asks of it what Ask me's
        // does. Don't start a turn in every ticketless session to repeat it.
        if start.mode == .ask, session.mergeSettingSeeded == .hold { session.mergeSettingSeeded = .ask }
        return true
    }
}
