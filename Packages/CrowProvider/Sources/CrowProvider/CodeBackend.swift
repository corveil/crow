import Foundation
import CrowCore

/// VCS-side operations: pull requests, merge labels, branch lookups, stale-PR state.
///
/// `CodeBackend` is paired with a `TaskBackend` (see `TaskBackend.swift` and ADR 0005)
/// when a session produces code. The split exists because tasks and code are
/// independent dimensions — a Corveil task may have a GitHub PR; a non-coding
/// task has no `CodeBackend` at all.
///
/// Backends are obtained from `ProviderManager` rather than instantiated directly so
/// the factory can pin the `ShellRunner` and provider-specific host config once.
public protocol CodeBackend: Sendable {
    /// Which provider this backend serves.
    var provider: Provider { get }

    /// CLI binary name this backend shells to (e.g. "gh", "glab"). Used by
    /// prompt-builders that render copy-paste hints — see `AutoRespondPrompts`.
    var cliName: String { get }

    /// What this backend can do, beyond the protocol's required methods.
    /// Replaces `guard session.provider == .github` style guards in call sites.
    var capabilities: Set<CodeCapability> { get }

    /// Find an existing PR/MR on `branch` in `repo` ("org/repo" slug), if one exists.
    /// Returns the first matching PR (any state) or `nil` if none found / call fails.
    func linkedPR(repo: String, branch: String) async throws -> LinkedPR?

    /// Ensure the auto-merge label exists in `repo`.
    /// Capability-gated: only call when `capabilities.contains(.autoMergeLabel)`.
    /// Without the capability this is a no-op (intentional — different VCS hosts
    /// have different label-management semantics, and a missing capability means
    /// "this provider doesn't need the same setup step").
    func ensureMergeLabel(repo: String) async throws

    /// Fetch the viewer's monitored PRs and review requests in one logical
    /// operation. GitHub batches both into a single GraphQL call; GitLab issues
    /// two REST calls. Returned together because IssueTracker consumes them
    /// together — the GraphQL batching is the original motivation for the
    /// combined return shape (see ADR 0005's "Migration status" note).
    func listMonitoredPRs() async throws -> MonitoredPRListing

    /// Batched state fetch for a set of PRs. Backends with `.batchedPRStates`
    /// issue one call; others fall back to per-PR. Returned keyed by `PRRef`
    /// (not URL) so callers don't have to round-trip through the API's
    /// canonical URL form to look up their result.
    ///
    /// - Parameter viewerLogin: the authenticated user's login, when known.
    ///   Lets a backend ask the host for *the viewer's own* latest verdict on
    ///   each PR, which populates `PRRecord.viewerLastReviewedAt` (CROW-945).
    ///   Pass nil when it isn't known — the backend then omits that selection
    ///   and leaves the field nil, which every consumer reads as "not
    ///   fetched" rather than "no review", per the convention documented on
    ///   `PRRecord`.
    func prStates(refs: [PRRef], viewerLogin: String?) async throws -> [PRRef: PRRecord]

    /// Fetch every commit on the PR identified by `prURL` and `repoSlug`.
    /// Returns the full commit list; the caller filters for the
    /// `Crow-Session:` trailer to identify Crow-authored commits.
    func fetchCrowAuthoredCommits(prURL: String, repoSlug: String, prNumber: Int) async throws -> [CommitInfo]

    /// Fetch recent commits on the repo's default branch, newest first,
    /// committed at or after `since`. Used by revert detection (#694) to
    /// spot `This reverts commit <sha>` messages targeting session-attributed
    /// commits, including reverts pushed directly or merged by others. The
    /// default implementation returns `[]` (no scan); GitHub overrides it.
    func fetchRecentDefaultBranchCommits(repoSlug: String, since: Date) async throws -> [CommitInfo]

    /// Fetch the file paths changed by the PR `prNumber` in `repoSlug`.
    /// Used by post-merge-fix detection (#694) to compute file overlap
    /// between a merged PR and later attributed PRs. The default
    /// implementation returns `[]` (no file listing); GitHub overrides it.
    func fetchPRChangedFiles(repoSlug: String, prNumber: Int) async throws -> [String]

    /// For each `(repoSlug, branch)` candidate, fetch up to 5 recently-updated
    /// PRs whose head matches `branch`. Used by session reconcile to recover
    /// dropped PR links. Returns one match per (candidate, PR) — callers run
    /// `decideReconcileLinks` to pick the best PR per candidate.
    func findRecentPRsForBranches(_ candidates: [BranchCandidate]) async throws -> [BranchPRMatch]

    /// For each `(repoSlug, key)` candidate, search the repo for PRs that
    /// reference `key` — a Jira key (`MAXX-6859`) in title/head, or a GitHub
    /// issue number (`#473`) via Closes/Fixes/Resolves in title/body — and
    /// return the recent matches. Used by reconcile when the PR head does not
    /// match the session's worktree branch. The default implementation returns
    /// `[]` (no key search); GitHub overrides it.
    func findPRsMatchingKeys(_ candidates: [KeyCandidate]) async throws -> [KeyPRMatch]

    /// Add the `crow:merge` auto-merge label to the PR at `prURL`.
    /// Capability-gated on `.autoMergeLabel`. Backends without the capability
    /// inherit the default no-op-throw in the protocol extension below.
    func addMergeLabel(prURL: String) async throws

    /// Enable auto-merge on the PR at `prURL` (squash + delete branch).
    /// Capability-gated on `.autoMerge`. Backends without the capability throw
    /// `ProviderError.unimplemented`.
    func enableAutoMerge(prURL: String) async throws

    /// Merge the PR at `prURL` **right now** (squash + delete branch), without
    /// queueing it behind the host's checks/reviews gate. Capability-gated on
    /// `.directMerge`.
    ///
    /// This is the escape hatch for repos with GitHub's "Allow auto-merge"
    /// turned off, where `enableAutoMerge` can never succeed (#888). It is a
    /// strictly more dangerous operation than `enableAutoMerge`: nothing on the
    /// host side re-checks eligibility, so the *caller* owes a full green-state
    /// verification before invoking it (see `IssueTracker.shouldDirectMerge`).
    func mergeNow(prURL: String) async throws

    /// Fetch a fresh ``PRMergeSnapshot`` for the PR at `prURL`: its state,
    /// mergeability, review decision, head check rollup, head commit and the
    /// repository's allowed merge methods, in one host call. The operator's
    /// **Merge PR** click re-reads the PR through this rather than trusting
    /// the polled card (CROW-1598). Capability-gated on `.directMerge`.
    func fetchMergeSnapshot(prURL: String) async throws -> PRMergeSnapshot

    /// Merge the PR at `prURL` now with `method`, deleting its branch, and
    /// only if its head is still `matchHeadCommit` (`gh pr merge
    /// --match-head-commit`), so a push after the caller looked aborts the
    /// merge instead of landing unseen commits (CROW-1598). Never `--admin`:
    /// branch protection still decides. Capability-gated on `.directMerge`.
    func merge(prURL: String, method: PRMergeMethod, matchHeadCommit: String) async throws

    /// Trigger a "Update branch" rebase/merge from the base branch on the PR
    /// at `prURL`. Capability-gated on `.updateBranch`. Backends without the
    /// capability throw `ProviderError.unimplemented`.
    func updateBranch(prURL: String) async throws

    /// Re-request review on the PR at `prURL` from each login in `logins`.
    /// Capability-gated on `.requestReviewers`.
    ///
    /// The host clears a pending review request the moment a reviewer submits,
    /// so a PR whose CHANGES_REQUESTED findings have been addressed needs the
    /// request *re-added* or it is invisible to both the reviewer's queue and
    /// Crow's `review-requested:@me` board (CROW-921). Idempotent by nature:
    /// adding a reviewer who is already requested is a host-side no-op, so the
    /// caller may safely race the prompt-driven hint in `AutoRespondPrompts`.
    func requestReviewers(prURL: String, logins: [String]) async throws

    /// Ensure the `crow:reviewing` label exists in `repo` (CROW-1310).
    /// Capability-gated on `.reviewInProgressLabel`. A label that already
    /// exists is success, not an error.
    func ensureReviewingLabel(repo: String) async throws

    /// Add `crow:reviewing` to the PR at `prURL`. Capability-gated on
    /// `.reviewInProgressLabel`.
    func addReviewingLabel(prURL: String) async throws

    /// Remove `crow:reviewing` from the PR at `prURL`. Capability-gated on
    /// `.reviewInProgressLabel`.
    func removeReviewingLabel(prURL: String) async throws

    /// Whether `crow:reviewing` is on the PR, who last added it, and the
    /// authenticated viewer's login. The actor is the latest `LabeledEvent`
    /// for that label, which is what a removal decision compares against.
    func reviewingLabelActor(prURL: String) async throws -> ReviewingLabelActor

    /// Open PRs that currently carry `crow:reviewing`, each with the login of
    /// whoever last added it. The stale-label sweep's input.
    func listOpenReviewingLabels() async throws -> ReviewingLabelListing

    /// Fetch the metadata SessionService needs to prep a review clone:
    /// title, head/base branch names, head commit SHA, number. Issues one
    /// `gh pr view` / `glab mr view` call.
    func fetchPRMetadata(prURL: String) async throws -> PRMetadata

    /// The login the backend's CLI is signed in as on `prURL`'s host. Crow
    /// compares it with the PR's author to tell a self-review (crow#1916).
    func viewerLogin(prURL: String) async throws -> String

    /// Post `body` as a comment on the PR at `prURL` (crow#1816).
    func commentOnPR(prURL: String, body: String) async throws

    /// Set `crow/review` to `error` where the viewer left it `pending`: on
    /// each of `shas` and on the PR's current head. Any other state stands, as
    /// does somebody else's `pending`. Returns the commits it changed. Used
    /// when a review can't finish (crow#1921).
    func failPendingSelfReview(prURL: String, shas: [String], description: String) async throws -> [String]

    /// Remove the label `name` from the PR at `prURL`. A label the PR doesn't
    /// carry is success. Used when a session turns full-stop (crow#1817).
    func removeLabel(prURL: String, name: String) async throws

    /// Turn off the host's auto-merge on the PR at `prURL`, so nothing merges
    /// it on its own. Used when a session turns full-stop (crow#1817).
    func disableAutoMerge(prURL: String) async throws

    /// Turn the PR at `prURL` back into a draft (crow#1817, `crow mark-wip`).
    func convertToDraft(prURL: String) async throws

    /// Set the PR's title (crow#1817, `crow mark-wip`).
    func setPRTitle(prURL: String, title: String) async throws

    /// Resolve `slug` ("owner/repo") to the host's *canonical* slug, following
    /// any org/repo rename the host redirects. Returns the canonical
    /// "owner/repo", `nil` when the repo can't be resolved (no such repo, or a
    /// backend that can't follow renames), and throws only on a transient
    /// backend failure the caller should retry.
    ///
    /// GitHub uses the REST `/repos/{owner}/{repo}` endpoint, which 301-follows
    /// renames and returns the canonical `full_name`. The GraphQL
    /// `repository(owner:name:)` used by `prStates` / `findRecentPRsForBranches`
    /// does NOT follow renames — which is exactly why a `.pr` link registered on
    /// a stale alias owner leaves every PR-status chip blank (CROW-1268). The
    /// default implementation returns `nil` (backends that can't canonicalize
    /// opt out, and the caller leaves the link untouched).
    func resolveCanonicalRepoSlug(_ slug: String) async throws -> String?
}

public extension CodeBackend {
    /// Default: no key-based PR search. Backends that can search PRs by text
    /// (GitHub) override this; others (GitLab today, Corveil stub) inherit the
    /// no-op so a Jira-key / GitHub-issue reconcile pass degrades to "no matches"
    /// rather than forcing every conformer to implement it.
    func findPRsMatchingKeys(_ candidates: [KeyCandidate]) async throws -> [KeyPRMatch] { [] }

    /// Default: no default-branch commit scan. GitHub overrides this; others
    /// (GitLab today, Corveil stub) inherit the no-op so revert detection
    /// degrades to "no branch scan" rather than forcing every conformer to
    /// implement it.
    func fetchRecentDefaultBranchCommits(repoSlug: String, since: Date) async throws -> [CommitInfo] { [] }

    /// Default: no changed-file listing. GitHub overrides this; others inherit
    /// the no-op so post-merge-fix detection degrades to "no overlap data".
    func fetchPRChangedFiles(repoSlug: String, prNumber: Int) async throws -> [String] { [] }

    /// Default: backends without `.autoMergeLabel` can't add the merge label.
    /// GitHub overrides this; others inherit the throw so a capability-gated
    /// caller that slips through degrades to an error rather than a silent no-op.
    func addMergeLabel(prURL: String) async throws {
        throw ProviderError.unimplemented("addMergeLabel not supported by \(provider)")
    }

    /// Default: backends without `.directMerge` can't merge a PR outright.
    /// GitHub overrides this; others inherit the throw. Defaulted rather than
    /// required so adding the direct-merge fallback (#888) didn't force every
    /// conformer to grow a method that only the GitHub path can use.
    func mergeNow(prURL: String) async throws {
        throw ProviderError.unimplemented("mergeNow not supported by \(provider)")
    }

    /// Default: backends without `.directMerge` can't read a merge snapshot.
    func fetchMergeSnapshot(prURL: String) async throws -> PRMergeSnapshot {
        throw ProviderError.unimplemented("fetchMergeSnapshot not supported by \(provider)")
    }

    /// Default: backends without `.directMerge` can't merge a PR outright.
    func merge(prURL: String, method: PRMergeMethod, matchHeadCommit: String) async throws {
        throw ProviderError.unimplemented("merge not supported by \(provider)")
    }

    /// Default: backends without `.requestReviewers` can't re-request review.
    /// GitHub overrides this; others inherit the throw so a capability-gated
    /// caller that slips through degrades to a logged error rather than a
    /// silent no-op that would look like the re-request succeeded (CROW-921).
    func requestReviewers(prURL: String, logins: [String]) async throws {
        throw ProviderError.unimplemented("requestReviewers not supported by \(provider)")
    }

    /// Default: no canonical-slug resolution. GitHub overrides this via its
    /// REST redirect-following endpoint; others (GitLab today, Corveil stub)
    /// inherit the `nil` so a caller normalizing an aliased `.pr` link
    /// (CROW-1268) leaves non-GitHub links untouched rather than forcing every
    /// conformer to implement it.
    func resolveCanonicalRepoSlug(_ slug: String) async throws -> String? { nil }

    func ensureReviewingLabel(repo: String) async throws {
        throw ProviderError.unimplemented("ensureReviewingLabel not supported by \(provider)")
    }

    func addReviewingLabel(prURL: String) async throws {
        throw ProviderError.unimplemented("addReviewingLabel not supported by \(provider)")
    }

    func removeReviewingLabel(prURL: String) async throws {
        throw ProviderError.unimplemented("removeReviewingLabel not supported by \(provider)")
    }

    func reviewingLabelActor(prURL: String) async throws -> ReviewingLabelActor {
        throw ProviderError.unimplemented("reviewingLabelActor not supported by \(provider)")
    }

    func listOpenReviewingLabels() async throws -> ReviewingLabelListing {
        throw ProviderError.unimplemented("listOpenReviewingLabels not supported by \(provider)")
    }

    /// Default: unknown, so a caller must treat the viewer as undetermined.
    func viewerLogin(prURL: String) async throws -> String {
        throw ProviderError.unimplemented("viewerLogin not supported by \(provider)")
    }

    func commentOnPR(prURL: String, body: String) async throws {
        throw ProviderError.unimplemented("commentOnPR not supported by \(provider)")
    }

    func failPendingSelfReview(prURL: String, shas: [String], description: String) async throws -> [String] {
        []
    }

    func removeLabel(prURL: String, name: String) async throws {
        throw ProviderError.unimplemented("removeLabel not supported by \(provider)")
    }

    func disableAutoMerge(prURL: String) async throws {
        throw ProviderError.unimplemented("disableAutoMerge not supported by \(provider)")
    }

    func convertToDraft(prURL: String) async throws {
        throw ProviderError.unimplemented("convertToDraft not supported by \(provider)")
    }

    func setPRTitle(prURL: String, title: String) async throws {
        throw ProviderError.unimplemented("setPRTitle not supported by \(provider)")
    }
}

/// Optional capabilities a `CodeBackend` may declare.
public enum CodeCapability: Sendable, Hashable {
    /// Supports creating/updating an auto-merge label (`crow:merge`) on the repo.
    /// Gates `ensureMergeLabel`.
    case autoMergeLabel

    /// Can fetch states for multiple PRs in one batched call rather than per-PR.
    /// Informational today — used by `IssueTracker`'s stale-PR follow-up to log
    /// which path was taken. Maintained as a capability so a future GitLab REST
    /// API upgrade can flip this on without rewriting callers.
    case batchedPRStates

    /// Supports `gh pr merge --auto` (or equivalent). Gates `enableAutoMerge`.
    /// GitHub declares this; GitLab does not (the `glab` CLI doesn't expose an
    /// equivalent "merge when checks pass" toggle).
    case autoMerge

    /// Supports `gh pr update-branch` (or equivalent). Gates `updateBranch`.
    /// GitHub declares this; GitLab does not.
    case updateBranch

    /// Supports merging a PR outright (`gh pr merge --squash`, no `--auto`).
    /// Gates `mergeNow`. GitHub declares this; GitLab does not. Distinct from
    /// `.autoMerge` on purpose: a repo can forbid the host's auto-merge queue
    /// while still allowing an ordinary merge, which is exactly the case that
    /// used to leave `crow:merge` PRs stranded forever (#888).
    case directMerge

    /// Supports re-requesting review from named logins (`gh pr edit
    /// --add-reviewer`). Gates `requestReviewers`. GitHub declares this;
    /// GitLab does not — `glab mr update --reviewer` exists, but the GitLab
    /// listing path doesn't populate `changesRequestedReviewerLogins`, so the
    /// watcher would have nobody to request (CROW-921).
    case requestReviewers

    /// Supports the `crow:reviewing` in-progress label (CROW-1310): create it,
    /// add it, remove it, and read the latest `LabeledEvent` actor. GitHub
    /// declares this; GitLab does not.
    case reviewInProgressLabel

    /// Can turn a PR back into a draft, retitle it, remove a label and turn
    /// off its auto-merge (crow#1817): the session merge modes' mechanics
    /// (`crow mark-wip`, a session turning full-stop). GitHub declares this.
    case prModeMechanics
}

/// Who last added `crow:reviewing` on one PR, plus whether the label is there
/// now and who the authenticated viewer is (CROW-1310).
public struct ReviewingLabelActor: Sendable, Equatable {
    public var labelPresent: Bool
    public var latestActor: String?
    public var viewerLogin: String

    public init(labelPresent: Bool, latestActor: String?, viewerLogin: String) {
        self.labelPresent = labelPresent
        self.latestActor = latestActor
        self.viewerLogin = viewerLogin
    }
}

/// Open PRs carrying `crow:reviewing`, with the viewer's login so the sweep
/// can keep only the ones that viewer added (CROW-1310).
public struct ReviewingLabelListing: Sendable, Equatable {
    public var viewerLogin: String
    public var candidates: [ReviewingLabel.Candidate]

    public init(viewerLogin: String, candidates: [ReviewingLabel.Candidate]) {
        self.viewerLogin = viewerLogin
        self.candidates = candidates
    }
}

/// Minimal PR/MR identity returned from `CodeBackend.linkedPR`.
public struct LinkedPR: Sendable, Equatable {
    public let number: Int
    public let url: String
    /// PR state as reported by the host (e.g. "OPEN", "MERGED", "CLOSED" for GitHub;
    /// "opened", "merged", "closed" for GitLab). Callers normalize as needed.
    public let state: String

    public init(number: Int, url: String, state: String) {
        self.number = number
        self.url = url
        self.state = state
    }
}
