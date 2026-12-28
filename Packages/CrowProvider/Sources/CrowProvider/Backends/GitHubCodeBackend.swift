import Foundation
import CrowCore

/// `CodeBackend` implementation for GitHub. Wraps the `gh` CLI for PR/label operations.
///
/// Facade (CROW-1253): protocol methods, `capabilities`, `shellRunner`, and
/// the `gh` argv wrappers. GraphQL documents and `PRRecord` parsers live in
/// `GitHubCodeBackend+Parsing.swift` as `extension GitHubCodeBackend` so
/// `@testable` tests keep `GitHubCodeBackend.parseMonitoredPRsResponse` etc.
///
/// Capabilities:
/// - `.autoMergeLabel` — supports `gh label create crow:merge`.
/// - `.batchedPRStates` — batches multiple PR states in one GraphQL call.
/// - `.updateBranch` — supports `gh pr update-branch`.
/// - `.directMerge` — supports `gh pr merge --squash --delete-branch` (no `--auto`).
/// - `.requestReviewers` — supports `gh pr edit --add-reviewer`.
///
/// See ADR 0005 for the protocol contract.
public struct GitHubCodeBackend: CodeBackend {
    public let provider: Provider = .github
    public let cliName: String = "gh"
    public var capabilities: Set<CodeCapability> { Self.declaredCapabilities }

    /// The capability set, readable without a backend instance so the web's
    /// live payload can say whether **Merge PR** merges directly (CROW-1598).
    public static let declaredCapabilities: Set<CodeCapability> = [
        .autoMergeLabel,
        .batchedPRStates,
        .updateBranch,
        .directMerge,
        .requestReviewers,
        .prModeMechanics,
        .reviewInProgressLabel
    ]

    private let shellRunner: ShellRunner
    /// Backoff for transient gateway errors on `listMonitoredPRs` (#1350).
    private let transientRetryDelays: [Duration]

    public init(
        shellRunner: ShellRunner,
        transientRetryDelays: [Duration] = GitHubTaskBackend.transientRetryDelays
    ) {
        self.shellRunner = shellRunner
        self.transientRetryDelays = transientRetryDelays
    }

    // MARK: - linkedPR / ensureMergeLabel

    public func linkedPR(repo: String, branch: String) async throws -> LinkedPR? {
        let output = try await shellRunner.run(
            "gh", "pr", "list",
            "--repo", repo,
            "--head", branch,
            "--state", "all",
            "--json", "number,url,state",
            "--limit", "1"
        )
        guard let data = output.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = arr.first,
              let number = first["number"] as? Int,
              let url = first["url"] as? String,
              let state = first["state"] as? String else {
            return nil
        }
        return LinkedPR(number: number, url: url, state: state)
    }

    public func ensureMergeLabel(repo: String) async throws {
        do {
            _ = try await shellRunner.run(
                "gh", "label", "create", "crow:merge",
                "--repo", repo,
                "--color", "1D76DB",
                "--description", "Auto-merge when checks pass"
            )
        } catch ShellRunnerError.nonZeroExit(_, let output) where output.localizedCaseInsensitiveContains("already exists") {
            return
        }
    }

    // MARK: - resolveCanonicalRepoSlug

    /// Resolve `slug` ("owner/repo") to GitHub's canonical `full_name` via the
    /// REST `/repos/{owner}/{repo}` endpoint, which 301-follows org/repo renames
    /// (unlike the GraphQL `repository(owner:name:)` this backend uses elsewhere,
    /// which returns null for a renamed owner — the root of CROW-1268). Returns
    /// the canonical "owner/repo", or `nil` when the repo doesn't exist under
    /// that slug (a definitive 404 the caller can cache rather than retry). Any
    /// other `gh` failure is rethrown so the caller treats it as transient.
    public func resolveCanonicalRepoSlug(_ slug: String) async throws -> String? {
        let trimmed = slug.trimmingCharacters(in: .whitespaces)
        guard trimmed.split(separator: "/").count == 2 else { return nil }
        do {
            let output = try await shellRunner.run(
                "gh", "api", "repos/\(trimmed)", "--jq", ".full_name"
            )
            let full = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return full.isEmpty ? nil : full
        } catch ShellRunnerError.nonZeroExit(_, let stderr)
            where stderr.localizedCaseInsensitiveContains("not found")
                || stderr.localizedCaseInsensitiveContains("404") {
            // Definitive: no repo at that slug. `nil` (not a throw) so the caller
            // caches the miss and stops re-querying it every poll.
            return nil
        }
    }

    // MARK: - listMonitoredPRs

    public func listMonitoredPRs() async throws -> MonitoredPRListing {
        let reviewQuery = "review-requested:@me state:open type:pr"
        // The board's post-request half (CROW-982, widened by CROW-990). This
        // has to be its own search: submitting a review clears the pending
        // request, so a reviewed PR leaves `review-requested:@me` outright and
        // no filtering of that result set could ever recover it.
        //
        // Two searches, because "still open" and "already finished" are disjoint
        // GitHub states that no single query expresses: `state:open` for PRs
        // parked with their author, and a closed-since window for PRs that
        // merged or closed. Both ride in the *same* GraphQL document as the
        // search above, so they are two more search nodes on an existing request
        // rather than extra HTTP round trips. `sort:updated-desc` matters at
        // `first: 50`: a review bumps the PR's `updatedAt`, so the rows these
        // groups want sort to the front instead of relying on relevance order.
        let reviewedQuery = "reviewed-by:@me state:open type:pr sort:updated-desc"
        let completedQuery = Self.completedReviewsQuery(now: Date())
        // Two requests in flight at once, not one (CROW-1351): see
        // `monitoredViewerPRsQuery`. Both must land; a half that fails outright
        // fails the cycle, as the single request did, because an empty review
        // half would read as "nothing is asking me" downstream.
        async let viewerHalf = fetchMonitoredHalf([
            "-f", "query=\(Self.monitoredViewerPRsQuery)",
        ])
        async let searchHalf = fetchMonitoredHalf([
            "-f", "query=\(Self.monitoredReviewSearchesQuery)",
            "-F", "reviewQuery=\(reviewQuery)",
            "-F", "reviewedQuery=\(reviewedQuery)",
            "-F", "completedQuery=\(completedQuery)",
        ])
        let halves = try await [viewerHalf, searchHalf]
        var dataObj = try Self.mergeMonitoredHalves(halves)

        // Label events only for rows carrying `crow:reviewing` — usually none,
        // so usually no request. Best-effort: they feed only the display-only
        // `reviewingBy`, so a failure leaves that nil rather than failing the
        // poll.
        let ids = Self.reviewingLabelNodeIDs(in: dataObj)
        if !ids.isEmpty,
           let output = try? await shellRunner.run(
               args: ["gh", "api", "graphql", "-f", "query=\(Self.reviewingLabelEventsQuery)"]
                   + ids.flatMap { ["-f", "ids[]=\($0)"] },
               env: [:],
               cwd: nil
           ) {
            dataObj = Self.injectReviewingLabelTimelines(
                Self.parseReviewingLabelTimelines(output),
                into: dataObj
            )
        }
        return Self.parseMonitoredPRsData(
            dataObj,
            samlRestricted: halves.contains { $0.samlRestricted }
        )
    }

    /// Run one half of the monitored-PR fetch. A SAML rejection comes back as
    /// the error blob, flagged, so the accessible-org rows GitHub still
    /// returned can be recovered. A gateway error is retried per half (#1350),
    /// so a 502 on one half doesn't re-send the other. Any other failure — or
    /// a gateway error that outlasts the retries — throws, classified.
    private func fetchMonitoredHalf(_ fields: [String]) async throws -> MonitoredHalf {
        do {
            let output = try await GitHubTaskBackend.runGraphQLRetryingTransient(delays: transientRetryDelays) {
                try await shellRunner.run(
                    args: ["gh", "api", "graphql"] + fields,
                    env: [:],
                    cwd: nil
                )
            }
            return MonitoredHalf(output: output, samlRestricted: false)
        } catch ProviderError.samlRestricted(let blob) {
            return MonitoredHalf(output: blob, samlRestricted: true)
        }
    }

    // MARK: - prStates

    /// `prStates` and `findRecentPRsForBranches` deliberately omit the
    /// `rateLimit { remaining limit resetAt cost }` block their pre-migration
    /// IssueTracker counterparts used to carry. The cycle's main consolidated
    /// poll (`listAssigned` + `listMonitoredPRs`) already refreshes
    /// `appState.githubRateLimit` every ~60s, so threading rate-limit out
    /// of these secondary calls only sharpens the soft-threshold accounting
    /// by a few requests of granularity. Re-add the block and a return-shape
    /// tuple if that granularity ever starts mattering.

    public func prStates(refs: [PRRef], viewerLogin: String?) async throws -> [PRRef: PRRecord] {
        guard !refs.isEmpty else { return [:] }
        // The viewer's own latest *verdict* on each PR (CROW-945). This is the
        // signal that closes a review round, and it has to come from the PR
        // itself: the `review-requested:@me` search that used to be its only
        // source drops the PR the instant the viewer submits a review, i.e.
        // exactly when the round should close. A review session's PR is
        // authored by someone else, so it is never in `viewerPRs` and always
        // lands here — this query already runs every poll, so the signal costs
        // no extra API call.
        //
        // `states:` is load-bearing, not decoration. GraphQL's
        // `viewerLatestReview` takes no arguments and returns the latest review
        // of ANY state, so a follow-up `--comment` review (COMMENTED) or an
        // unsubmitted draft (PENDING, null `submittedAt`) would mask a real
        // CHANGES_REQUESTED verdict and reproduce CROW-945 through a new field.
        // Filtering server-side also beats scanning `reviews(last: 20)`: one
        // node per alias instead of twenty, and immune to the >20-review
        // truncation that the search path's unfiltered scan still has.
        //
        // Omitted entirely when the login is unknown (a failed
        // `listMonitoredPRs` earlier in the cycle), leaving the field nil —
        // "not fetched", never "no review". See `PRRecord`.
        let viewer = viewerLogin?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Sorted so the query text is stable across runs (a Set's iteration
        // order is not) — an unstable query string would defeat any response
        // caching and make diffing two `gh` invocations pointless.
        let states = Self.roundClosingReviewStates.sorted().joined(separator: ", ")
        let reviewsSelection = viewer.isEmpty ? "" : """

                  reviews(last: 1, author: $viewer, states: [\(states)]) {
                    nodes { state submittedAt }
                  }
            """
        var queryParts: [String] = []
        var args: [String] = ["gh", "api", "graphql"]
        for (i, ref) in refs.enumerated() {
            queryParts.append("""
              pr\(i): repository(owner: $owner\(i), name: $repo\(i)) {
                pullRequest(number: $num\(i)) {
                  number url state mergeable mergeStateStatus reviewDecision isDraft
                  headRefName headRefOid baseRefName
                  isCrossRepository headRepository { nameWithOwner url }
                  mergeCommit { oid }
                  repository { nameWithOwner autoMergeAllowed }
                  labels(first: 20) { nodes { name color } }
                  head: \(Self.reviewingStatusSelection)
                  timelineItems(last: 30, itemTypes: [LABELED_EVENT]) {
                    nodes {
                      ... on LabeledEvent {
                        createdAt
                        actor { login }
                        label { name }
                      }
                    }
                  }
                  statusCheckRollup {
                    state
                    contexts(first: \(Self.rollupContextsPageSize)) {
                      nodes {
                        __typename
                        ... on CheckRun { name conclusion status startedAt completedAt checkSuite { workflowRun { workflow { name } } } }
                        ... on StatusContext { context state createdAt }
                      }
                    }
                  }\(reviewsSelection)
                }
              }
            """)
            args.append(contentsOf: ["-F", "owner\(i)=\(ref.owner)"])
            args.append(contentsOf: ["-F", "repo\(i)=\(ref.repo)"])
            args.append(contentsOf: ["-F", "num\(i)=\(ref.number)"])
        }
        var varDecls: [String] = []
        for i in 0..<refs.count {
            varDecls.append("$owner\(i): String!, $repo\(i): String!, $num\(i): Int!")
        }
        if !viewer.isEmpty {
            varDecls.append("$viewer: String!")
            // `-f`, not `-F`: `-F` type-infers, so an all-digit login would be
            // sent as an Int and fail the `String!` variable.
            args.append(contentsOf: ["-f", "viewer=\(viewer)"])
        }
        let query = """
        query(\(varDecls.joined(separator: ", "))) {
        \(queryParts.joined(separator: "\n"))
        }
        """
        args.insert(contentsOf: ["-f", "query=\(query)"], at: 3)

        let output: String
        do {
            output = try await shellRunner.run(args: args, env: [:], cwd: nil)
        } catch ShellRunnerError.nonZeroExit(_, let stderr) {
            let err = GitHubTaskBackend.classifyGraphQLError(stderr)
            if case .samlRestricted(let blob) = err {
                // One SAML-restricted repo in the batch nullifies only its own
                // `prN` alias; every other alias resolved. Recover those rather
                // than losing state for every stale PR in the cycle (#894).
                return Self.recoverPartialStalePRStates(fromSAMLBlob: blob, refs: refs)
            }
            throw err
        }
        return Self.parseStalePRResponse(output, refs: refs)
    }

    // MARK: - fetchCrowAuthoredCommits

    public func fetchCrowAuthoredCommits(prURL: String, repoSlug: String, prNumber: Int) async throws -> [CommitInfo] {
        let endpoint = "/repos/\(repoSlug)/pulls/\(prNumber)/commits"
        let output = try await shellRunner.run(args: ["gh", "api", endpoint], env: [:], cwd: nil)
        guard let data = output.data(using: .utf8),
              let nodes = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return nodes.compactMap { node -> CommitInfo? in
            guard let commit = node["commit"] as? [String: Any],
                  let message = commit["message"] as? String else { return nil }
            let sha = (node["sha"] as? String) ?? ""
            return CommitInfo(sha: sha, message: message)
        }
    }

    // MARK: - fetchRecentDefaultBranchCommits

    /// Recent default-branch commits for revert detection (#694). Omitting
    /// the `sha` param makes the endpoint list the default branch. Single
    /// page of 100 — reverts are recent by definition, and the caller's
    /// periodic re-scan plus dedupe make coverage incremental on busy repos.
    public func fetchRecentDefaultBranchCommits(repoSlug: String, since: Date) async throws -> [CommitInfo] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let endpoint = "/repos/\(repoSlug)/commits?since=\(formatter.string(from: since))&per_page=100"
        let output = try await shellRunner.run(args: ["gh", "api", endpoint], env: [:], cwd: nil)
        guard let data = output.data(using: .utf8),
              let nodes = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return nodes.compactMap { node -> CommitInfo? in
            guard let commit = node["commit"] as? [String: Any],
                  let message = commit["message"] as? String else { return nil }
            let sha = (node["sha"] as? String) ?? ""
            return CommitInfo(sha: sha, message: message)
        }
    }

    // MARK: - findRecentPRsForBranches

    public func findRecentPRsForBranches(_ candidates: [BranchCandidate]) async throws -> [BranchPRMatch] {
        var parsed: [(idx: Int, cand: BranchCandidate, owner: String, repo: String)] = []
        for (i, c) in candidates.enumerated() {
            let parts = c.repoSlug.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            parsed.append((i, c, String(parts[0]), String(parts[1])))
        }
        guard !parsed.isEmpty else { return [] }

        var queryParts: [String] = []
        var args: [String] = ["gh", "api", "graphql"]
        for p in parsed {
            queryParts.append("""
              pr\(p.idx): repository(owner: $owner\(p.idx), name: $repo\(p.idx)) {
                pullRequests(headRefName: $branch\(p.idx), first: 5, orderBy: {field: UPDATED_AT, direction: DESC}) {
                  nodes { number url state updatedAt headRefName }
                }
              }
            """)
            args.append(contentsOf: ["-F", "owner\(p.idx)=\(p.owner)"])
            args.append(contentsOf: ["-F", "repo\(p.idx)=\(p.repo)"])
            args.append(contentsOf: ["-F", "branch\(p.idx)=\(p.cand.branch)"])
        }
        var varDecls: [String] = []
        for p in parsed {
            varDecls.append("$owner\(p.idx): String!, $repo\(p.idx): String!, $branch\(p.idx): String!")
        }
        let query = """
        query(\(varDecls.joined(separator: ", "))) {
        \(queryParts.joined(separator: "\n"))
        }
        """
        args.insert(contentsOf: ["-f", "query=\(query)"], at: 3)

        let output: String
        do {
            output = try await shellRunner.run(args: args, env: [:], cwd: nil)
        } catch ShellRunnerError.nonZeroExit(_, let stderr) {
            throw GitHubTaskBackend.classifyGraphQLError(stderr)
        }
        return Self.parseRecentPRsResponse(output, parsed: parsed)
    }

    /// Search each repo for PRs whose title/body references `key`. `key` is
    /// either a Jira ticket key (`MAXX-6859`) or a GitHub issue number (`#473`).
    /// One `gh pr list --search` call per candidate (the set is small — sessions
    /// missing a PR link). Best-effort per repo: a failing repo is skipped, not
    /// fatal.
    public func findPRsMatchingKeys(_ candidates: [KeyCandidate]) async throws -> [KeyPRMatch] {
        var out: [KeyPRMatch] = []
        for c in candidates {
            guard c.repoSlug.split(separator: "/", maxSplits: 1).count == 2,
                  !c.key.isEmpty else { continue }
            let output: String
            do {
                output = try await shellRunner.run(
                    "gh", "pr", "list",
                    "--repo", c.repoSlug,
                    "--search", "\(c.key) in:title,body",
                    "--state", "all",
                    "--json", "number,url,state,updatedAt,title,headRefName,body",
                    "--limit", "10"
                )
            } catch {
                continue
            }
            if Self.isGitHubIssueKey(c.key) {
                out.append(contentsOf: Self.parseGitHubIssuePRMatches(output, candidate: c))
            } else {
                out.append(contentsOf: Self.parseKeyPRMatches(output, candidate: c))
            }
        }
        return out
    }

    // MARK: - addMergeLabel / updateBranch

    public func addMergeLabel(prURL: String) async throws {
        // Direct argv (not `sh -c`) eliminates shell interpolation around
        // `prURL`; $TMPDIR cwd so gh doesn't infer the repo from the cwd.
        _ = try await shellRunner.run(
            args: ["gh", "pr", "edit", prURL, "--add-label", "crow:merge"],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
    }

    public func addFullSuiteLabel(prURL: String) async throws {
        let label = CIGateConvention.fullSuiteLabel
        func add() async throws {
            _ = try await shellRunner.run(
                args: ["gh", "pr", "edit", prURL, "--add-label", label], env: [:], cwd: NSTemporaryDirectory())
        }
        do {
            try await add()
        } catch ShellRunnerError.nonZeroExit(_, let output)
            where output.localizedCaseInsensitiveContains("'\(label)' not found") {
            guard let target = ReviewBodyPost.Target(prURL: prURL) else {
                throw ProviderError.commandFailed("addFullSuiteLabel: could not parse \(prURL)")
            }
            do {
                _ = try await shellRunner.run(
                    args: ["gh", "label", "create", label, "--repo", "\(target.host)/\(target.owner)/\(target.repo)",
                           "--color", "0E8A16", "--description", "Run the full CI suite"],
                    env: [:], cwd: NSTemporaryDirectory())
            } catch ShellRunnerError.nonZeroExit(_, let output)
                where output.localizedCaseInsensitiveContains("already exists") {}
            try await add()
        }
    }

    // MARK: - A review is running (CROW-1310, crow#1975)

    // Direct argv from `$TMPDIR`, like `addMergeLabel`: the review clone's cwd
    // is untrusted PR code, so the daemon makes these calls itself, from a temp
    // directory, and never hands them to the review agent.

    public func reviewingStatus(prURL: String) async throws -> ReviewingStatus {
        guard let target = ReviewBodyPost.Target(prURL: prURL) else {
            throw ProviderError.commandFailed("reviewingStatus: could not parse \(prURL)")
        }
        let output = try await shellRunner.run(
            args: [
                "gh", "api", "graphql", "--hostname", target.host,
                "-f", "query=\(Self.reviewingStatusQuery)",
                // `-f`, not `-F`: `-F` would send an all-digit name as an Int.
                "-f", "owner=\(target.owner)", "-f", "name=\(target.repo)", "-F", "number=\(target.number)",
            ],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
        return try Self.parseReviewingStatus(output)
    }

    public func setReviewingStatus(prURL: String, headSHA: String, machine: String, inProgress: Bool) async throws {
        guard let target = ReviewBodyPost.Target(prURL: prURL),
              let sha = ReviewBodyPost.normalizedHeadSHA(headSHA) else {
            throw ProviderError.commandFailed("setReviewingStatus: could not parse \(prURL) at \(headSHA)")
        }
        let description = inProgress ? ReviewingLabel.inProgressDescription : ReviewingLabel.finishedDescription
        _ = try await shellRunner.run(
            args: [
                "gh", "api", "--hostname", target.host,
                "--method", "POST", "repos/\(target.repoSlug)/statuses/\(sha)",
                "-f", "state=success", "-f", "context=\(ReviewingLabel.statusContext)",
                "-f", "description=\(description)",
                "-f", "target_url=\(ReviewingLabel.statusLink(prURL: prURL, machine: machine))",
            ],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
    }

    public func removeReviewingLabel(prURL: String) async throws {
        _ = try await shellRunner.run(
            args: ["gh", "pr", "edit", prURL, "--remove-label", ReviewingLabel.name],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
    }

    public func listOpenReviewingLabels() async throws -> ReviewingLabelListing {
        let output = try await shellRunner.run(
            "gh", "api", "graphql",
            "-f", "query=\(Self.openReviewingLabelsQuery)",
            "-f", "q=\(Self.openReviewingLabelsSearch)"
        )
        return try Self.parseOpenReviewingLabels(output)
    }

    /// One GraphQL read of everything the manual merge gates need, plus the
    /// repository's allowed merge methods (CROW-1598). Runs from `$TMPDIR`
    /// like the merge itself, and goes by owner/repo/number rather than URL.
    public func fetchMergeSnapshot(prURL: String) async throws -> PRMergeSnapshot {
        guard let parsed = Session.parseReviewPR(url: prURL) else {
            throw ProviderError.commandFailed("fetchMergeSnapshot: could not parse \(prURL)")
        }
        let output = try await shellRunner.run(
            args: [
                "gh", "api", "graphql",
                "-f", "query=\(Self.mergeSnapshotQuery)",
                "-f", "owner=\(parsed.owner)",
                "-f", "name=\(parsed.repo)",
                "-F", "number=\(parsed.number)",
            ],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
        return try Self.parseMergeSnapshot(output)
    }

    /// `gh pr merge` with the repo's method, `--delete-branch`, and
    /// `--match-head-commit`, so GitHub itself refuses if the head moved
    /// after the caller's snapshot (CROW-1598). No `--admin`, no `--auto`.
    /// Direct argv from `$TMPDIR`, so gh doesn't infer the repo from the cwd.
    public func merge(prURL: String, method: PRMergeMethod, matchHeadCommit: String) async throws {
        guard Self.isSafeCommitSha(matchHeadCommit) else {
            throw ProviderError.commandFailed("merge: refusing malformed head SHA \(matchHeadCommit)")
        }
        _ = try await shellRunner.run(
            args: ["gh", "pr", "merge", prURL, method.ghFlag, "--delete-branch",
                   "--match-head-commit", matchHeadCommit],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
    }

    /// A hex commit SHA (7–64 characters). Keeps a hostile or garbled value
    /// out of `gh`'s argv, where `--…` would read as a flag.
    nonisolated static func isSafeCommitSha(_ sha: String) -> Bool {
        PRMergeSnapshot.isCommitSha(sha)
    }

    /// One GraphQL read of the base branch's rulesets and classic branch
    /// protection (crow#1972), on the PR's own host.
    public func baseRequiresUpToDateBranch(prURL: String, baseBranch: String) async throws -> Bool? {
        guard let parsed = Session.parseReviewPR(url: prURL),
              let host = URL(string: prURL)?.host, !host.isEmpty, !baseBranch.isEmpty else {
            throw ProviderError.commandFailed("baseRequiresUpToDateBranch: could not parse \(prURL)")
        }
        let output = try await shellRunner.run(
            args: [
                "gh", "api", "graphql", "--hostname", host,
                "-f", "query=\(Self.baseUpToDateRuleQuery)",
                "-f", "owner=\(parsed.owner)",
                "-f", "name=\(parsed.repo)",
                "-f", "ref=refs/heads/\(baseBranch)",
            ],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
        return try Self.parseBaseUpToDateRule(output)
    }

    public func updateBranch(prURL: String) async throws {
        _ = try await shellRunner.run(
            args: ["gh", "pr", "update-branch", prURL],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
    }

    /// Re-request review (CROW-921). Same direct-argv + `$TMPDIR` cwd
    /// convention as `addMergeLabel`: no `sh -c`, so nothing in `prURL` or a
    /// login reaches a shell.
    ///
    /// Logins are additionally filtered through `isSafeReviewerLogin` before
    /// they become argv. Direct argv already rules out shell metacharacters,
    /// but not *flag* injection — a login of `--add-label` would be read by
    /// `gh` as an option, not a value. Throws rather than silently sending a
    /// short list, so the caller can log a real reason instead of recording a
    /// success that re-requested nobody.
    public func requestReviewers(prURL: String, logins: [String]) async throws {
        let safe = logins.filter(Self.isSafeReviewerLogin)
        guard !safe.isEmpty else {
            throw ProviderError.commandFailed(
                "requestReviewers: no usable reviewer logins in \(logins)")
        }
        guard safe.count == logins.count else {
            throw ProviderError.commandFailed(
                "requestReviewers: refusing malformed reviewer login in \(logins)")
        }
        _ = try await shellRunner.run(
            args: ["gh", "pr", "edit", prURL] + safe.flatMap { ["--add-reviewer", $0] },
            env: [:],
            cwd: NSTemporaryDirectory()
        )
    }

    /// A GitHub login: alphanumeric with interior hyphens, 1–39 characters.
    /// Deliberately stricter than GitHub's own rule — anything that can't be a
    /// login is rejected rather than normalized, because the only ways to get
    /// here are a parse bug or a hostile API response, and both deserve an
    /// error. `nonisolated static` so tests share the exact definition.
    nonisolated static func isSafeReviewerLogin(_ login: String) -> Bool {
        guard !login.isEmpty, login.count <= 39 else { return false }
        guard let first = login.first, first.isASCII, first.isLetter || first.isNumber else {
            return false
        }
        return login.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    // MARK: - fetchPRMetadata

    public func fetchPRMetadata(prURL: String) async throws -> PRMetadata {
        let output = try await shellRunner.run(
            "gh", "pr", "view", prURL,
            "--json", "title,headRefName,headRefOid,baseRefName,number,author,additions,deletions"
        )
        guard let metadata = Self.parsePRMetadata(output) else {
            throw ProviderError.commandFailed("fetchPRMetadata: failed to parse `gh pr view` output")
        }
        return metadata
    }

    /// Parse `gh pr view --json title,headRefName,headRefOid,baseRefName,number,author,additions,deletions`.
    /// A missing `additions` or `deletions` reads as an unknown diff size
    /// (crow#1816).
    static func parsePRMetadata(_ output: String) -> PRMetadata? {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return PRMetadata(
            title: (json["title"] as? String) ?? "",
            number: (json["number"] as? Int) ?? 0,
            headRefName: (json["headRefName"] as? String) ?? "",
            headRefOid: (json["headRefOid"] as? String) ?? "",
            baseRefName: (json["baseRefName"] as? String) ?? "",
            author: ((json["author"] as? [String: Any])?["login"] as? String) ?? "",
            additions: json["additions"] as? Int,
            deletions: json["deletions"] as? Int
        )
    }

    /// `gh api user` on the PR's own host: a GitHub Enterprise PR has a
    /// different viewer from github.com. The login's line is marked, because
    /// the runner merges stderr in: a `gh` notice beside a bare login would
    /// read as somebody else's.
    public func viewerLogin(prURL: String) async throws -> String {
        guard let host = URL(string: prURL)?.host, !host.isEmpty else {
            throw ProviderError.commandFailed("viewerLogin: no host in \(prURL)")
        }
        let output = try await shellRunner.run(
            args: ["gh", "api", "--hostname", host, "user", "--jq", "\"\(Self.viewerMark)\" + .login"],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
        let logins = output.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix(Self.viewerMark) }
            .map { $0.dropFirst(Self.viewerMark.count).trimmingCharacters(in: .whitespaces) }
        guard logins.count == 1, let login = logins.first, !login.isEmpty else {
            throw ProviderError.commandFailed("viewerLogin: gh printed no login")
        }
        return login
    }

    private static let viewerMark = "crow-viewer:"

    // MARK: - A review that can't finish (crow#1921)

    public func failPendingSelfReview(
        prURL: String, shas: [String], description: String
    ) async throws -> [String] {
        guard let target = ReviewBodyPost.Target(prURL: prURL) else { return [] }
        // Direct argv from a temp directory, like `addMergeLabel`.
        func gh(_ args: [String]) async throws -> String {
            try await shellRunner.run(args: ["gh"] + args, env: [:], cwd: NSTemporaryDirectory())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let api = ["api", "--hostname", target.host]
        let viewer = try await gh(api + ["user", "--jq", ".login"])
        // The round may have read a commit pushed after it started.
        let head = try await gh(["pr", "view", prURL, "--json", "headRefOid", "--jq", ".headRefOid"])
        var seen: Set<String> = []
        var changed: [String] = []
        for sha in (shas + [head]).compactMap(ReviewBodyPost.normalizedHeadSHA) where seen.insert(sha).inserted {
            // Newest first, so the first `crow/review` is the one that counts.
            let latest = try await gh(api + [
                "repos/\(target.repoSlug)/commits/\(sha)/statuses?per_page=100",
                "--jq", "[.[] | select(.context == \"\(ReviewBodyPost.selfReviewContext)\")][0] "
                    + "| select(. != null) | .state + \" \" + (.creator.login // \"\")",
            ])
            guard !viewer.isEmpty, latest.lowercased() == "pending \(viewer.lowercased())" else { continue }
            _ = try await gh(api + [
                "--method", "POST", "repos/\(target.repoSlug)/statuses/\(sha)",
                "-f", "state=error", "-f", "context=\(ReviewBodyPost.selfReviewContext)",
                "-f", "description=\(description)", "-f", "target_url=\(target.url)",
            ])
            changed.append(sha)
        }
        return changed
    }

    // MARK: - Merge settings (crow#1817)

    /// `gh pr edit --remove-label`, direct argv from `$TMPDIR` like
    /// `addMergeLabel`.
    /// Removing a label the PR doesn't carry is already a no-op on GitHub; the
    /// one failure that also means "nothing to remove" is gh's label lookup,
    /// `'<name>' not found`, when the repo has no such label at all. Every
    /// other failure, such as a PR or repo gh can't resolve, still throws.
    public func removeLabel(prURL: String, name: String) async throws {
        do {
            _ = try await shellRunner.run(
                args: ["gh", "pr", "edit", prURL, "--remove-label", name],
                env: [:],
                cwd: NSTemporaryDirectory()
            )
        } catch ShellRunnerError.nonZeroExit(_, let output) where Self.isMissingLabel(output, name: name) {
            return
        }
    }

    /// gh's error for a label name the repo doesn't have.
    static func isMissingLabel(_ output: String, name: String) -> Bool {
        output.localizedCaseInsensitiveContains("'\(name)' not found")
    }

    /// gh also fails when auto-merge is already off (someone turned it off on
    /// GitHub, or GitHub did). Its message doesn't say which, so a failure
    /// counts only if the PR doesn't read as off.
    public func disableAutoMerge(prURL: String) async throws {
        do {
            _ = try await shellRunner.run(
                args: ["gh", "pr", "merge", prURL, "--disable-auto"],
                env: [:],
                cwd: NSTemporaryDirectory()
            )
        } catch {
            guard (try? await isAutoMergeOff(prURL: prURL)) == true else { throw error }
        }
    }

    public func isAutoMergeOff(prURL: String) async throws -> Bool {
        let output = try await shellRunner.run(
            args: ["gh", "pr", "view", prURL, "--json", "autoMergeRequest", "--jq", ".autoMergeRequest == null"],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    /// `gh pr ready --undo`: back to a draft.
    public func convertToDraft(prURL: String) async throws {
        _ = try await shellRunner.run(
            args: ["gh", "pr", "ready", prURL, "--undo"],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
    }

    /// `--title=<title>` as one argument, so a title that starts with `-`
    /// can't read as a flag.
    public func setPRTitle(prURL: String, title: String) async throws {
        _ = try await shellRunner.run(
            args: ["gh", "pr", "edit", prURL, "--title=\(title)"],
            env: [:],
            cwd: NSTemporaryDirectory()
        )
    }
}
