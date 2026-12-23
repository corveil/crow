import Foundation
import CrowCore

/// Who is using a review clone right now (crow#1921).
///
/// Every round of a PR shares one clone, `{devRoot}/crow-reviews/{repo}-pr-{N}`,
/// but has its own session. So deleting a finished round must not remove the
/// folder while another session has it, or while a new round is preparing it
/// and has no session yet.
///
/// Every decision here is made on the main actor with no suspension between
/// the check and the claim, which is what makes it safe against the disk work
/// both sides do off it:
///
/// - A kickoff claims the path before it touches the disk
///   (``beginKickoff(path:)``) and keeps the claim until its session is
///   registered. If a removal is already running it waits for it to end, then
///   clones afresh.
/// - A deletion asks ``beginRemoval(path:sessionID:appState:)`` just before
///   its disk work, and removes the folder only on `true`.
@MainActor
final class ReviewCloneClaims {
    /// Kickoffs preparing each path.
    private var kickoffs: [String: Int] = [:]
    /// Paths a deletion is removing now, with the kickoffs waiting on each.
    private var removals: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Sessions whose deletion has made its decision. They no longer count as
    /// users, so two rounds deleted at once can't each keep the folder for
    /// the other and leave it behind (#305).
    private var departing: Set<UUID> = []

    /// `path` with symlinks and `..` resolved.
    static func key(_ path: String) -> String { WorktreePathPolicy.resolve(path) }

    /// Claim `path` for a starting round. Returns once no removal of it is
    /// running. Balance with ``endKickoff(path:)``.
    func beginKickoff(path: String) async {
        let key = Self.key(path)
        kickoffs[key, default: 0] += 1
        while removals[key] != nil {
            await withCheckedContinuation { removals[key]?.append($0) }
        }
    }

    func endKickoff(path: String) {
        let key = Self.key(path)
        guard let count = kickoffs[key] else { return }
        kickoffs[key] = count > 1 ? count - 1 : nil
    }

    func isBeingPrepared(path: String) -> Bool { kickoffs[Self.key(path)] != nil }

    /// Whether the deletion of `sessionID` may remove the clone at `path`.
    /// `true` claims the removal: balance it with ``endRemoval(path:)``.
    /// Either way the session stops counting as a user of any clone, until
    /// ``endDeletion(sessionID:)``.
    func beginRemoval(path: String, sessionID: UUID, appState: AppState) -> Bool {
        let key = Self.key(path)
        departing.insert(sessionID)
        guard removals[key] == nil, kickoffs[key] == nil else { return false }
        let inUse = appState.worktrees.contains { id, worktrees in
            !departing.contains(id) && worktrees.contains { Self.key($0.worktreePath) == key }
        }
        guard !inUse else { return false }
        removals[key] = []
        return true
    }

    func endRemoval(path: String) {
        let waiting = removals.removeValue(forKey: Self.key(path)) ?? []
        for continuation in waiting { continuation.resume() }
    }

    /// The deletion finished, or failed and left the session in place.
    func endDeletion(sessionID: UUID) { departing.remove(sessionID) }
}
