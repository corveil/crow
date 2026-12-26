import Foundation

/// Opt-in settings that let Crow type instructions into a session's managed
/// Claude Code terminal when a watched PR transitions into a state that
/// usually requires action.
///
/// `respondToChangesRequested` defaults **on** as of CROW-505 — auto-refine
/// is the answer to the user's complaint that a PR sitting in
/// CHANGES_REQUESTED with an idle agent never re-prompts. Existing users'
/// explicit choices stay sticky: `decodeIfPresent` returns whatever was
/// previously written, so a user who turned this off keeps it off across
/// the upgrade. `respondToFailedChecks` still defaults off — typing into a
/// terminal unprompted is intrusive, and CI flakes shouldn't auto-trigger
/// a fix-attempt.
public struct AutoRespondSettings: Codable, Sendable, Equatable {
    /// Inject a "fix the review feedback" prompt when a PR transitions into
    /// `reviewStatus == .changesRequested`.
    public var respondToChangesRequested: Bool
    /// Inject a "fix the failing checks" prompt when a PR transitions into
    /// `checksPass == .failing` (keyed on the head SHA, so re-runs of the
    /// same commit don't re-fire).
    public var respondToFailedChecks: Bool
    /// Auto-rebase Crow-authored PR branches that fall BEHIND base or become
    /// CONFLICTING: rebase onto base and force-push (`--force-with-lease`);
    /// when the rebase hits conflicts, inject the fixConflicts prompt into the
    /// session's managed terminal so Claude resolves them. Force-push-bearing,
    /// so opt-in: defaults to false (CROW-551; formerly the top-level
    /// `autoRebaseWatcherEnabled`, CROW-318).
    public var autoRebaseAndResolveConflicts: Bool
    /// Re-request review automatically when a CHANGES_REQUESTED PR's findings
    /// have been addressed and nobody has been asked to look again (CROW-921).
    /// Runs `gh pr edit --add-reviewer` from the daemon rather than asking the
    /// agent to do it, so it works no matter which path fixed the PR. Also
    /// asks the approvers again when the merge gate holds a full-send
    /// session's PR only on `approval-stale` (crow#1973).
    ///
    /// Defaults to **true**, alongside `respondToChangesRequested`: the
    /// `addressChanges` prompt has always instructed the agent to re-request,
    /// so this completes behaviour users already expect rather than adding a
    /// new one. (Contrast `autoRebaseAndResolveConflicts`, which defaults off
    /// because it force-pushes.) Re-requesting is idempotent and reversible.
    public var autoReRequestReview: Bool
    /// How a BEHIND or CONFLICTING PR is brought up to date (CROW-1544):
    /// `.rebase` (rebase + `--force-with-lease`, the default) or `.merge`
    /// (never rewrite history). Drives both auto-rebase's own push and the
    /// `fixConflicts` prompt. A workspace's ``WorkspaceInfo/prUpdateStrategy``
    /// overrides it. Decoded leniently: missing or unknown → `.rebase`.
    public var prUpdateStrategy: PRUpdateStrategy
    /// How long, in days, a Crow PR may go without its base's newer commits
    /// before auto-rebase stops updating it mechanically and asks the agent to
    /// run `/crow-modernize` instead (crow#1811): decide whether the PR still
    /// belongs (MODERNIZE, REWORK or CLOSE) before it is rebased or merged
    /// onto a base that may have solved, moved or replaced what it changes.
    /// Measured from the oldest commit on the base that the PR doesn't have.
    ///
    /// `0` turns the check off: auto-rebase then behaves as it did before the
    /// setting existed. Only read while `autoRebaseAndResolveConflicts` is on.
    /// Decoded leniently: missing or not an integer → the default, and a
    /// number outside ``modernizeAfterDaysRange`` (a hand edit, or a Settings
    /// save) → the nearest end of it.
    public var modernizeAfterDays: Int

    /// The default for ``modernizeAfterDays``: one week.
    public static let defaultModernizeAfterDays = 7

    /// What `crow automation set` and the Settings field accept for
    /// ``modernizeAfterDays``: off, or up to a year.
    public static let modernizeAfterDaysRange: ClosedRange<Int> = 0...365

    /// `days` moved into ``modernizeAfterDaysRange``.
    static func clampedModernizeAfterDays(_ days: Int) -> Int {
        min(max(days, modernizeAfterDaysRange.lowerBound), modernizeAfterDaysRange.upperBound)
    }

    public init(
        respondToChangesRequested: Bool = true,
        respondToFailedChecks: Bool = false,
        autoRebaseAndResolveConflicts: Bool = false,
        autoReRequestReview: Bool = true,
        prUpdateStrategy: PRUpdateStrategy = .default,
        modernizeAfterDays: Int = AutoRespondSettings.defaultModernizeAfterDays
    ) {
        self.respondToChangesRequested = respondToChangesRequested
        self.respondToFailedChecks = respondToFailedChecks
        self.autoRebaseAndResolveConflicts = autoRebaseAndResolveConflicts
        self.autoReRequestReview = autoReRequestReview
        self.prUpdateStrategy = prUpdateStrategy
        self.modernizeAfterDays = Self.clampedModernizeAfterDays(modernizeAfterDays)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        respondToChangesRequested = try c.decodeIfPresent(Bool.self, forKey: .respondToChangesRequested) ?? true
        respondToFailedChecks = try c.decodeIfPresent(Bool.self, forKey: .respondToFailedChecks) ?? false
        autoRebaseAndResolveConflicts = try c.decodeIfPresent(Bool.self, forKey: .autoRebaseAndResolveConflicts) ?? false
        autoReRequestReview = try c.decodeIfPresent(Bool.self, forKey: .autoReRequestReview) ?? true
        prUpdateStrategy = PRUpdateStrategy(
            lenient: try? c.decodeIfPresent(String.self, forKey: .prUpdateStrategy)) ?? .default
        // `try?`: a hand-edited non-integer must not make config.json
        // undecodable, as with `prUpdateStrategy`. The write paths are strict.
        modernizeAfterDays = Self.clampedModernizeAfterDays(
            (try? c.decodeIfPresent(Int.self, forKey: .modernizeAfterDays))
                ?? Self.defaultModernizeAfterDays)
    }

    private enum CodingKeys: String, CodingKey {
        case respondToChangesRequested, respondToFailedChecks, autoRebaseAndResolveConflicts
        case autoReRequestReview, prUpdateStrategy, modernizeAfterDays
    }
}
