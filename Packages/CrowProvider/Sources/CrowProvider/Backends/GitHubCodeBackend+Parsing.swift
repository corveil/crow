import Foundation
import CrowCore

/// GraphQL documents and `PRRecord` parsers for GitHub PRs.
///
/// Extracted from `GitHubCodeBackend` (CROW-1253). Symbols stay on
/// `GitHubCodeBackend` via this extension so `@testable` tests keep
/// `GitHubCodeBackend.parseMonitoredPRsResponse` / `monitoredViewerPRsQuery`
/// / `parsePRNode` and so `listMonitoredPRs` / `prStates` keep calling
/// the same statics. Query shape, `PRRecord` field meaning, SAML
/// degrade-not-fail, and Reviews-board grouping are unchanged.

extension GitHubCodeBackend {
    // MARK: - Recently completed search

    /// The **Recently completed** search (CROW-990) — PRs the viewer reviewed
    /// that merged or closed inside the window.
    ///
    /// `is:closed` covers merged PRs too (GitHub models a merge as a close), so
    /// one qualifier reaches both halves of the group — including the case the
    /// ticket calls out, where you requested changes, the author fixed it, and
    /// *someone else* approved and merged.
    ///
    /// The `closed:` bound is a full ISO-8601 instant, not a `YYYY-MM-DD` date:
    /// a date bound would return up to 48 h of history depending on the hour,
    /// which the serialization-time cutoff would then have to throw away. It is
    /// intentionally still only a *coarse* bound — the authoritative 24 h edge
    /// is `ReviewGroup.classify`, evaluated on each render, so the tail expires
    /// on the clock rather than on the next poll.
    static func completedReviewsQuery(now: Date) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        let since = fmt.string(from: now.addingTimeInterval(-ReviewGroup.recentlyCompletedWindow))
        return "reviewed-by:@me is:closed type:pr closed:>=\(since) sort:updated-desc"
    }

    // MARK: - Reconcile parsers

    /// A GitHub issue-number key is `#` plus digits (`#473`). Distinct from a
    /// Jira key (`MAXX-6859`) so the two post-filters cannot be confused.
    static func isGitHubIssueKey(_ key: String) -> Bool {
        guard key.first == "#" else { return false }
        let digits = key.dropFirst()
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let n = Int(digits) else { return false }
        return n > 0
    }

    /// Parse `gh pr list --json …` output into `KeyPRMatch`es. Post-filters to
    /// PRs where the key actually appears (case-insensitively) in the **title or
    /// head branch** — `gh`'s search can be fuzzy, and a key mentioned only in a
    /// PR's *body* (e.g. "related to MAXX-6854") belongs to a different ticket.
    /// Matching on body attached phantom PRs to sessions whose ticket had none
    /// (#520), so it is deliberately excluded.
    static func parseKeyPRMatches(_ output: String, candidate: KeyCandidate) -> [KeyPRMatch] {
        guard let data = output.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        let needle = candidate.key.lowercased()
        var matches: [KeyPRMatch] = []
        for node in arr {
            guard let number = node["number"] as? Int,
                  let url = node["url"] as? String,
                  let state = node["state"] as? String else { continue }
            let title = (node["title"] as? String ?? "").lowercased()
            let head = (node["headRefName"] as? String ?? "").lowercased()
            guard title.contains(needle) || head.contains(needle) else { continue }
            let updatedAt = IssueDate.parse(node["updatedAt"] as? String)
            matches.append(KeyPRMatch(
                candidate: candidate, number: number, url: url, state: state, updatedAt: updatedAt
            ))
        }
        return matches
    }

    /// Parse `gh pr list --json …` for a GitHub issue-number candidate (`#473`).
    /// Unlike the Jira-key filter, a match in the **body** is the whole point:
    /// Crow's first prompt asks for `Closes #N` there when merging finishes the
    /// ticket. Require a GitHub closing keyword (`close[sd]?` / `fix(e[sd])?` /
    /// `resolve[sd]?`) so a passing "related to #473" does not attach a phantom
    /// PR (#520 analog, CROW-1221). A PR that says `Part of #N` instead isn't
    /// matched: an epic's child PRs say that about the epic too. Its session
    /// finds it by branch, or by the link the agent registers.
    static func parseGitHubIssuePRMatches(_ output: String, candidate: KeyCandidate) -> [KeyPRMatch] {
        guard let issueNumber = Int(candidate.key.dropFirst()), issueNumber > 0,
              let data = output.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var matches: [KeyPRMatch] = []
        for node in arr {
            guard let number = node["number"] as? Int,
                  let url = node["url"] as? String,
                  let state = node["state"] as? String else { continue }
            let title = node["title"] as? String ?? ""
            let body = node["body"] as? String ?? ""
            guard prReferencesGitHubIssue(
                title: title, body: body, repoSlug: candidate.repoSlug, number: issueNumber
            ) else { continue }
            let updatedAt = IssueDate.parse(node["updatedAt"] as? String)
            matches.append(KeyPRMatch(
                candidate: candidate, number: number, url: url, state: state, updatedAt: updatedAt
            ))
        }
        return matches
    }

    /// Whether `title`/`body` reference GitHub issue `number` with a closing
    /// keyword GitHub itself honors: close/closes/closed, fix/fixes/fixed,
    /// resolve/resolves/resolved, optional colon, then `#N`, `owner/repo#N`,
    /// or `https://github.com/owner/repo/issues/N`. Bare `#N` without a keyword
    /// is not enough — that is how "related to #473" attached the wrong PR.
    static func prReferencesGitHubIssue(
        title: String, body: String, repoSlug: String, number: Int
    ) -> Bool {
        let n = String(number)
        let escapedSlug = NSRegularExpression.escapedPattern(for: repoSlug)
        let keyword = #"(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s*"#
        let haystack = title + "\n" + body
        let patterns = [
            keyword + "#\(n)\\b",
            keyword + "https?://github\\.com/\(escapedSlug)/issues/\(n)\\b",
            keyword + "\(escapedSlug)#\(n)\\b",
        ]
        return patterns.contains { haystack.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: - Queries + parsers

    /// The board's monitored-PR fetch is two GraphQL documents, sent
    /// concurrently by `listMonitoredPRs` (CROW-1351). As one document it ran
    /// 7–11 s and 502'd past GitHub's ~10 s budget: fields resolve serially
    /// inside a request, and `mergeable`/`mergeStateStatus` alone put a ~5 s
    /// floor under the viewer half. Split, the slower half finishes in ~5–6 s.
    /// Splitting costs no extra rate limit, because GitHub counts cost per
    /// connection, not per request.
    ///
    /// Neither half selects `timelineItems`: label events on every row were
    /// the slowest part of the searches and feed only the `crow:reviewing`
    /// actor. `reviewingLabelEventsQuery` fetches them for the rows that carry
    /// the label, which is what the `id` on every node is for. The status that
    /// replaced the label (crow#1975) is a direct lookup on the head commit, so
    /// every open row selects it inline. It isn't read from the rollup, whose
    /// page of contexts can be full without it.
    static let monitoredViewerPRsQuery = """
    query {
      viewerPRs: viewer {
        pullRequests(first: 50, states: [OPEN], orderBy: {field: UPDATED_AT, direction: DESC}) {
          nodes {
            id number url state mergeable mergeStateStatus reviewDecision isDraft headRefName headRefOid baseRefName
            isCrossRepository headRepository { nameWithOwner url }
            repository { nameWithOwner autoMergeAllowed }
            labels(first: 20) { nodes { name color } }
            closingIssuesReferences(first: 5) { nodes { number repository { nameWithOwner } } }
            statusCheckRollup {
              state
              contexts(first: \(rollupContextsPageSize)) {
                nodes {
                  __typename
                  ... on CheckRun { name conclusion status startedAt completedAt checkSuite { workflowRun { workflow { name } } } }
                  ... on StatusContext { context state createdAt }
                }
              }
            }
            head: \(reviewingStatusSelection)
            latestReviews(first: 20) { nodes { author { __typename login } state submittedAt commit { oid } } }
            reviewRequests(first: 20) {
              totalCount
              nodes { requestedReviewer { __typename ... on User { login } } }
            }
            commits(last: 30) {
              nodes {
                commit {
                  oid
                  messageHeadline
                  committedDate
                  authoredDate
                  parents(first: 2) { totalCount }
                }
              }
            }
          }
        }
      }
      viewer { login }
      rateLimit { remaining limit resetAt cost }
    }
    """

    static let monitoredReviewSearchesQuery = """
    query($reviewQuery: String!, $reviewedQuery: String!, $completedQuery: String!) {
      reviewPRs: search(type: ISSUE, query: $reviewQuery, first: 50) {
        nodes {
          ... on PullRequest {
            id number title url isDraft updatedAt headRefName headRefOid baseRefName state
            mergedAt closedAt
            author { login }
            repository { nameWithOwner }
            labels(first: 20) { nodes { name color } }
            reviews(last: 20) { nodes { author { login } submittedAt state commit { oid } } }
            head: \(reviewingStatusSelection)
          }
        }
      }
      reviewedPRs: search(type: ISSUE, query: $reviewedQuery, first: 50) {
        nodes {
          ... on PullRequest {
            id number title url isDraft updatedAt headRefName headRefOid baseRefName state
            mergedAt closedAt
            author { login }
            repository { nameWithOwner }
            labels(first: 20) { nodes { name color } }
            reviews(last: 20) { nodes { author { login } submittedAt state commit { oid } } }
            head: \(reviewingStatusSelection)
          }
        }
      }
      completedPRs: search(type: ISSUE, query: $completedQuery, first: 50) {
        nodes {
          ... on PullRequest {
            id number title url isDraft updatedAt headRefName headRefOid baseRefName state
            mergedAt closedAt
            author { login }
            repository { nameWithOwner }
            labels(first: 20) { nodes { name color } }
            reviews(last: 20) { nodes { author { login } submittedAt state commit { oid } } }
          }
        }
      }
      viewer { login }
      rateLimit { remaining limit resetAt cost }
    }
    """

    /// Label events for just the monitored rows that carry `crow:reviewing`,
    /// by node id. `last: 30` is the recent window: the decision takes the
    /// newest matching event, so an add that fell out of it matters only when
    /// thirty other labels were applied after it. `nodes(ids:)` takes at most
    /// 100 ids.
    static let reviewingLabelEventsQuery = """
    query($ids: [ID!]!) {
      nodes(ids: $ids) {
        ... on PullRequest {
          id
          timelineItems(last: 30, itemTypes: [LABELED_EVENT]) {
            nodes {
              ... on LabeledEvent {
                createdAt
                actor { login }
                label { name }
              }
            }
          }
        }
      }
    }
    """

    static let reviewingLabelEventsMaxIDs = 100

    static func parseMonitoredPRsResponse(_ output: String) throws -> MonitoredPRListing {
        guard let dataObj = decodeStrictGraphQLData(output) else {
            throw ProviderError.commandFailed("listMonitoredPRs: failed to parse GraphQL response")
        }
        return parseMonitoredPRsData(dataObj)
    }

    /// One half of the monitored-PR fetch as `gh` returned it. `samlRestricted`
    /// means the output is a SAML error blob, not a clean response.
    struct MonitoredHalf: Sendable {
        let output: String
        let samlRestricted: Bool
    }

    /// Fold both halves into the one `data` object the parsers read.
    ///
    /// A SAML half recovers whatever accessible-org rows GitHub returned
    /// alongside the `errors` entry and degrades to `[:]` when there is no body.
    /// That mirrors `GitHubTaskBackend.recoverPartialIssues`: degrade, don't fail.
    /// A clean half that won't parse throws, because the board must not read a
    /// half it never received as "nothing there".
    ///
    /// The keys are disjoint apart from `viewer` and `rateLimit`. For
    /// `rateLimit`, the lower `remaining` wins, since it is the later reading
    /// of the same budget, and `cost` is summed so it still reports what this
    /// poll spent.
    static func mergeMonitoredHalves(_ halves: [MonitoredHalf]) throws -> [String: Any] {
        var merged: [String: Any] = [:]
        var rateLimit: [String: Any]?
        var totalCost = 0
        for half in halves {
            let dataObj: [String: Any]
            if half.samlRestricted {
                dataObj = GitHubTaskBackend.decodeGraphQLData(half.output) ?? [:]
            } else if let clean = decodeStrictGraphQLData(half.output) {
                dataObj = clean
            } else {
                throw ProviderError.commandFailed("listMonitoredPRs: failed to parse GraphQL response")
            }
            for (key, value) in dataObj where key != "rateLimit" && key != "viewer" {
                merged[key] = value
            }
            if let viewer = dataObj["viewer"] as? [String: Any],
               ((viewer["login"] as? String) ?? "").isEmpty == false {
                merged["viewer"] = viewer
            }
            if let rate = dataObj["rateLimit"] as? [String: Any] {
                totalCost += (rate["cost"] as? Int) ?? 0
                let remaining = (rate["remaining"] as? Int) ?? .max
                let current = (rateLimit?["remaining"] as? Int) ?? .max
                if rateLimit == nil || remaining < current { rateLimit = rate }
            }
        }
        if var rateLimit {
            rateLimit["cost"] = totalCost
            merged["rateLimit"] = rateLimit
        }
        return merged
    }

    static func parseMonitoredPRsData(_ dataObj: [String: Any], samlRestricted: Bool = false) -> MonitoredPRListing {
        let viewerLogin = (dataObj["viewer"] as? [String: Any])?["login"] as? String ?? ""
        let viewerPRs = parseViewerPRs(dataObj["viewerPRs"] as? [String: Any])
        let reviewRequests = parseReviewRequests(
            dataObj["reviewPRs"] as? [String: Any],
            viewerLogin: viewerLogin.isEmpty ? nil : viewerLogin
        )
        let reviewed = parseReviewedPRs(
            open: dataObj["reviewedPRs"] as? [String: Any],
            completed: dataObj["completedPRs"] as? [String: Any],
            viewerLogin: viewerLogin.isEmpty ? nil : viewerLogin
        )
        let rate = GitHubTaskBackend.parseRateLimit(dataObj["rateLimit"] as? [String: Any])
        return MonitoredPRListing(
            viewerPRs: viewerPRs,
            reviewRequests: reviewRequests,
            reviewedPRs: reviewed,
            viewerLogin: viewerLogin,
            rateLimit: rate,
            samlRestricted: samlRestricted
        )
    }

    private static func decodeStrictGraphQLData(_ output: String) -> [String: Any]? {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["data"] as? [String: Any]
    }

    // MARK: - Monitored-row label events (CROW-1351)

    /// Where the monitored rows live in the merged `data` object.
    private static func monitoredNodePaths() -> [[String]] {
        [["viewerPRs", "pullRequests"], ["reviewPRs"], ["reviewedPRs"], ["completedPRs"]]
    }

    /// Node ids of the monitored rows that carry `crow:reviewing` right now.
    /// Deduped (one PR can sit in several searches) and capped at what
    /// `nodes(ids:)` accepts.
    static func reviewingLabelNodeIDs(in dataObj: [String: Any]) -> [String] {
        var seen: Set<String> = []
        var ids: [String] = []
        for path in monitoredNodePaths() {
            for node in LenientJSON.nodes(object(at: path, in: dataObj)) {
                guard let id = node["id"] as? String, !id.isEmpty else { continue }
                let labelled = LenientJSON.nodes(node, "labels").contains {
                    (($0["name"] as? String) ?? "").caseInsensitiveCompare(ReviewingLabel.name) == .orderedSame
                }
                if labelled, seen.insert(id).inserted { ids.append(id) }
            }
        }
        return Array(ids.prefix(reviewingLabelEventsMaxIDs))
    }

    /// `timelineItems` objects from a `reviewingLabelEventsQuery` response,
    /// keyed by node id. Returns `[:]` for a response that won't parse.
    static func parseReviewingLabelTimelines(_ output: String) -> [String: Any] {
        guard let dataObj = decodeStrictGraphQLData(output) else { return [:] }
        var timelines: [String: Any] = [:]
        for node in LenientJSON.objects(dataObj["nodes"]) {
            guard let id = node["id"] as? String, let timeline = node["timelineItems"] else { continue }
            timelines[id] = timeline
        }
        return timelines
    }

    /// Put each fetched `timelineItems` back on its row, so the parsers read
    /// it exactly as they did when the monitored query selected it inline.
    static func injectReviewingLabelTimelines(_ timelines: [String: Any], into dataObj: [String: Any]) -> [String: Any] {
        guard !timelines.isEmpty else { return dataObj }
        var result = dataObj
        for path in monitoredNodePaths() {
            guard var connection = object(at: path, in: result),
                  let nodes = connection["nodes"] as? [Any] else { continue }
            connection["nodes"] = nodes.map { element -> Any in
                guard var node = element as? [String: Any],
                      let id = node["id"] as? String,
                      let timeline = timelines[id] else { return element }
                node["timelineItems"] = timeline
                return node
            }
            result = setting(connection, at: path, in: result)
        }
        return result
    }

    private static func object(at path: [String], in dataObj: [String: Any]) -> [String: Any]? {
        var current: [String: Any]? = dataObj
        for key in path { current = current?[key] as? [String: Any] }
        return current
    }

    private static func setting(_ value: [String: Any], at path: [String], in dataObj: [String: Any]) -> [String: Any] {
        guard let key = path.first else { return value }
        var copy = dataObj
        let child = (dataObj[key] as? [String: Any]) ?? [:]
        copy[key] = setting(value, at: Array(path.dropFirst()), in: child)
        return copy
    }

    static func parseViewerPRs(_ viewerObj: [String: Any]?) -> [PRRecord] {
        // `LenientJSON`, not `as? [[String: Any]]` (#894): GitHub nullifies the
        // individual nodes it won't resolve under SAML enforcement, and the
        // all-or-nothing array cast dropped every accessible PR alongside them.
        LenientJSON.nodes(viewerObj, "pullRequests").compactMap { parsePRNode($0) }
    }

    /// Reduce `statusCheckRollup.contexts` to the latest run of each check
    /// (CROW-1454).
    ///
    /// GitHub lists every check run on the head commit, including the runs of
    /// workflow runs that a re-run or a later trigger (a `ci:full` label event,
    /// say) superseded. Branch protection only counts the latest run per
    /// check, and Crow has to as well: on a `CI Gate` convention PR the old
    /// runs' `CI Gate` reds and cancelled jobs otherwise read as a real,
    /// corroborated failure after the latest run passed.
    ///
    /// - A `CheckRun` is keyed by its workflow name and its own name, so two
    ///   workflows that each have a `Lint` job stay separate. Its time is
    ///   `startedAt`, falling back to `completedAt`. A run with neither hasn't
    ///   started yet, so it counts as the newest: a queued re-run must not lose
    ///   to the completed run it replaces.
    /// - A `StatusContext` is keyed by its context name and timed by `createdAt`.
    /// - On a tie, or with no timestamps at all, the later node wins.
    ///
    /// The kept nodes stay in rollup order.
    static func latestRunPerCheck(_ nodes: [[String: Any]]) -> [[String: Any]] {
        func key(_ ctx: [String: Any], index: Int) -> String {
            if let name = ctx["name"] as? String {
                let suite = ctx["checkSuite"] as? [String: Any]
                let run = suite?["workflowRun"] as? [String: Any]
                let workflow = (run?["workflow"] as? [String: Any])?["name"] as? String ?? ""
                return "check\u{1F}\(workflow)\u{1F}\(name)"
            }
            if let context = ctx["context"] as? String {
                return "status\u{1F}\(context)"
            }
            return "node\u{1F}\(index)"
        }
        func time(_ ctx: [String: Any]) -> Date {
            let raw = (ctx["startedAt"] as? String)
                ?? (ctx["completedAt"] as? String)
                ?? (ctx["createdAt"] as? String)
            return IssueDate.parse(raw) ?? .distantFuture
        }
        var latest: [String: (index: Int, time: Date)] = [:]
        for (index, ctx) in nodes.enumerated() {
            let k = key(ctx, index: index)
            let t = time(ctx)
            if let kept = latest[k], kept.time > t { continue }
            latest[k] = (index, t)
        }
        let keep = Set(latest.values.map(\.index))
        return nodes.indices.filter(keep.contains).map { nodes[$0] }
    }

    /// How many `statusCheckRollup.contexts` the queries fetch. A page this
    /// full may be truncated, so `effectiveChecksState` won't trust it.
    static let rollupContextsPageSize = 100

    /// The PR's checks state, counting only the latest run of each check
    /// (CROW-1675).
    ///
    /// `PullRequest.statusCheckRollup.state` counts superseded runs too. On a
    /// `CI Gate` convention PR the fail-closed gate reds from before `ci:full`
    /// keep it at `FAILURE` after the full suite passed, while the head
    /// commit's own rollup, and branch protection, read `SUCCESS`. Left alone,
    /// `buildPRStatus` reported that PR as "No checks", and the merge gates
    /// that require `SUCCESS` held it back.
    ///
    /// The override is one-way and narrow: a `FAILURE`/`ERROR` rollup becomes
    /// `SUCCESS` only when the latest run of every check has completed and
    /// passed. Every other state passes through unchanged, and so does a page
    /// of contexts that may be truncated, since an unseen check could be red.
    ///
    /// - Parameters:
    ///   - rollupState: GitHub's `statusCheckRollup.state`.
    ///   - latestContexts: the rollup's contexts after `latestRunPerCheck`.
    ///   - fetchedCount: how many contexts the page held before that reduction.
    static func effectiveChecksState(
        rollupState: String,
        latestContexts: [[String: Any]],
        fetchedCount: Int
    ) -> String {
        if onlySaysReviewing(latestContexts) { return "" }
        guard rollupState == "FAILURE" || rollupState == "ERROR",
              !latestContexts.isEmpty,
              fetchedCount < rollupContextsPageSize else { return rollupState }
        let allPassed = latestContexts.allSatisfy { ctx in
            if ctx["name"] is String {                        // CheckRun
                guard (ctx["status"] as? String) == "COMPLETED",
                      let conclusion = ctx["conclusion"] as? String else { return false }
                return passingCheckRunConclusions.contains(conclusion)
            }
            if ctx["context"] is String {                     // StatusContext
                return (ctx["state"] as? String) == "SUCCESS"
            }
            return false                                      // unknown shape: don't guess
        }
        return allPassed ? "SUCCESS" : rollupState
    }

    /// Nothing has reported on the head but Crow's own "a review is running"
    /// (crow#1975). That status is always `success`, so it alone turns the
    /// rollup `SUCCESS`, and the merge gate would read a head no CI has touched
    /// as passing. Shared with crowd's CI queue.
    public static func onlySaysReviewing(_ contexts: [[String: Any]]) -> Bool {
        !contexts.isEmpty && contexts.allSatisfy { ($0["context"] as? String) == ReviewingLabel.statusContext }
    }

    /// The commit each APPROVED node of a `latestReviews` connection was
    /// given on (`commit { oid }`), for a Ship PR's merge gate (crow#1817):
    /// a repo that requires no review keeps an approval through later pushes,
    /// so the gate counts only an approval of the head. Shared with crowd's CI
    /// queue, which reads the same connection.
    public static func approvedCommitOids(_ latestReviewNodes: [[String: Any]]) -> [String] {
        latestReviewNodes
            .filter { ($0["state"] as? String) == "APPROVED" }
            .compactMap { ($0["commit"] as? [String: Any])?["oid"] as? String }
            .filter { !$0.isEmpty }
    }

    /// The people behind the APPROVED nodes of a `latestReviews` connection,
    /// deduped in order (crow#1973). An App's approval (`Bot`) is left out:
    /// its login isn't a user's, and one login `gh` can't resolve would fail
    /// the request for everybody else.
    static func approvedReviewerLogins(_ latestReviewNodes: [[String: Any]]) -> [String] {
        var seen: Set<String> = []
        return latestReviewNodes
            .filter { ($0["state"] as? String) == "APPROVED" }
            .compactMap { $0["author"] as? [String: Any] }
            .filter { ($0["__typename"] as? String) != "Bot" }
            .compactMap { $0["login"] as? String }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// `effectiveChecksState` straight from a `statusCheckRollup` object, for
    /// a reader that needs only the state. `""` when there's no rollup. Shared
    /// with crowd's CI queue and merge train.
    public static func effectiveChecksState(rollup: [String: Any]?) -> String {
        let all = LenientJSON.nodes(rollup, "contexts")
        return effectiveChecksState(
            rollupState: (rollup?["state"] as? String) ?? "",
            latestContexts: latestRunPerCheck(all),
            fetchedCount: all.count
        )
    }

    /// The `CheckRun` conclusions GitHub counts as passing for a required check.
    static let passingCheckRunConclusions: Set<String> = ["SUCCESS", "SKIPPED", "NEUTRAL"]

    static func parsePRNode(_ node: [String: Any]) -> PRRecord? {
        guard let number = node["number"] as? Int,
              let url = node["url"] as? String,
              let state = node["state"] as? String else { return nil }
        let mergeable = (node["mergeable"] as? String) ?? "UNKNOWN"
        let mergeStateStatus = (node["mergeStateStatus"] as? String) ?? "UNKNOWN"
        let reviewDecision = (node["reviewDecision"] as? String) ?? ""
        let isDraft = (node["isDraft"] as? Bool) ?? false
        let headRefName = (node["headRefName"] as? String) ?? ""
        let headRefOid = (node["headRefOid"] as? String) ?? ""
        let baseRefName = (node["baseRefName"] as? String) ?? ""
        let mergeCommitOid = (node["mergeCommit"] as? [String: Any])?["oid"] as? String
        let repoName = (node["repository"] as? [String: Any])?["nameWithOwner"] as? String ?? ""
        // `Repository.autoMergeAllowed` — the repo's "Allow auto-merge" setting.
        // Deliberately NOT defaulted to a Bool: a query that didn't select the
        // field (or a partial SAML recovery) must read as unknown, not as
        // "auto-merge is forbidden", which would strand every PR in the repo
        // (#888). Same manual cast as `repoName` above — `repository` is a plain
        // object, not a connection, so `LenientJSON.nodes` (#896) doesn't apply.
        let repoAutoMergeAllowed = (node["repository"] as? [String: Any])?["autoMergeAllowed"] as? Bool
        // Where the head branch lives (#1590). `headRepository` is null when the
        // fork was deleted, so both strings stay empty and auto-rebase skips the
        // PR rather than fetching a branch from `origin` that isn't there.
        let isCrossRepository = (node["isCrossRepository"] as? Bool) ?? false
        let headRepository = node["headRepository"] as? [String: Any]
        let headRepoNameWithOwner = (headRepository?["nameWithOwner"] as? String) ?? ""
        let headRepoURL = (headRepository?["url"] as? String) ?? ""
        let labels = LenientJSON.nodes(node, "labels")
            .compactMap { labelNode -> LabelInfo? in
                guard let name = labelNode["name"] as? String else { return nil }
                return LabelInfo(name: name, color: labelNode["color"] as? String)
            }
        let linkedNodes = LenientJSON.nodes(node, "closingIssuesReferences")
        let linkedRefs: [LinkedIssueRef] = linkedNodes.compactMap { ref in
            guard let n = ref["number"] as? Int else { return nil }
            let r = (ref["repository"] as? [String: Any])?["nameWithOwner"] as? String ?? ""
            return LinkedIssueRef(number: n, repo: r)
        }
        let rollup = node["statusCheckRollup"] as? [String: Any]
        // The rollup lists every run on the head, superseded ones included, so
        // classify only the latest run of each check (CROW-1454). Otherwise a
        // stale `CI Gate` red and the cancelled jobs of the run it superseded
        // satisfy the CI Gate convention's "real failure" test on a PR whose
        // latest run of everything passed.
        let allContextNodes = LenientJSON.nodes(rollup, "contexts")
        let contextNodes = latestRunPerCheck(allContextNodes)
        // The aggregate counts superseded runs too, so a stale red keeps it at
        // FAILURE after the latest run of everything passed (CROW-1675).
        let checksState = effectiveChecksState(
            rollupState: (rollup?["state"] as? String) ?? "",
            latestContexts: contextNodes,
            fetchedCount: allContextNodes.count
        )
        // The self-review verdict (CROW-1767). `checksState` above keeps
        // counting it, so a pending or failing self-review still holds every
        // gate that requires `SUCCESS`. The classifiers below see only the CI
        // contexts: a failing self-review is answered as a change request, and
        // must not also read as a failing check or a pending CI run.
        let selfReviewNode = contextNodes.last {
            ($0["context"] as? String) == ReviewBodyPost.selfReviewContext
        }
        let selfReviewState = SelfReviewState.from(statusState: selfReviewNode?["state"] as? String)
        let selfReviewAt = IssueDate.parse(selfReviewNode?["createdAt"] as? String)
        let ciContextNodes = contextNodes.filter {
            let context = $0["context"] as? String
            return context != ReviewBodyPost.selfReviewContext && context != ReviewingLabel.statusContext
        }
        let failedCheckNames: [String] = ciContextNodes.compactMap { ctx in
            if let conclusion = ctx["conclusion"] as? String, conclusion == "FAILURE" {
                return ctx["name"] as? String
            }
            if let st = ctx["state"] as? String, st == "FAILURE" || st == "ERROR" {
                return ctx["context"] as? String
            }
            return nil
        }
        // corveil/corveil's label-gated CI convention (ADR 0082, CROW-3716):
        // detect it by the *presence* of a check context named exactly
        // `CI Gate`, so no other repo grows the behaviour. `anyCheckPending`
        // distinguishes a settled run from the in-flight window — the aggregate
        // `checksState` reports FAILURE while a stale gate red coexists with
        // still-running workers, so it can't answer "has the suite settled?".
        let ciGatePresent = contextNodes.contains { ctx in
            (ctx["name"] as? String) == CIGateConvention.checkName
                || (ctx["context"] as? String) == CIGateConvention.checkName
        }
        // Whether that gate is green, for the CI chip (crow#2007).
        let ciGatePassed = contextNodes.contains { ctx in
            let name = (ctx["name"] as? String) ?? (ctx["context"] as? String)
            return name == CIGateConvention.checkName
                && ((ctx["conclusion"] as? String) ?? (ctx["state"] as? String)) == "SUCCESS"
        }
        let anyCheckPending = ciContextNodes.contains { ctx in
            if let status = ctx["status"] as? String {        // CheckRun.status
                return status != "COMPLETED"
            }
            if let st = ctx["state"] as? String {             // StatusContext.state
                return st == "PENDING" || st == "EXPECTED"
            }
            return false
        }
        // Corroboration for a real `CI Gate` red (CROW-3716): any *other* check
        // that reached a terminal non-success conclusion — including a gated job
        // that timed out or was cancelled, which never lands in
        // `failedCheckNames` (FAILURE-only). A lone `CI Gate` red with no such
        // sibling is the stale pre-label conclusion, not a failure to chase.
        let hasNonGateTerminalNonSuccess = ciContextNodes.contains { ctx in
            let name = (ctx["name"] as? String) ?? (ctx["context"] as? String)
            if name == CIGateConvention.checkName { return false }
            if let conclusion = ctx["conclusion"] as? String {   // CheckRun
                return CIGateConvention.terminalNonSuccessConclusions.contains(conclusion)
            }
            if let st = ctx["state"] as? String {                // StatusContext
                return st == "FAILURE" || st == "ERROR"
            }
            return false
        }
        let latestReviewNodes = LenientJSON.nodes(node, "latestReviews")
        let reviewStates = latestReviewNodes.compactMap { $0["state"] as? String }
        // Stateless "needs refine" rule (CROW-508): the latest CHANGES_REQUESTED
        // submission timestamp anchors "since when does the agent owe a
        // response?". `latestReviews(first: 20)` is intentionally broad
        // enough to cover several reviewers' latest reviews without paginating
        // — GitHub orders that connection by reviewer, not by recency, so a
        // narrow window could omit the CR we need.
        //
        // Parse with `IssueDate.parse` (tolerant of both fractional and
        // non-fractional). GitHub's GraphQL `DateTime` scalar emits
        // non-fractional ISO-8601 (`2026-06-15T01:28:17Z`), and an
        // `ISO8601DateFormatter` configured with `.withFractionalSeconds`
        // returns nil for that shape — silently disabling the rule.
        let lastChangesRequestedAt = latestReviewNodes
            .filter { ($0["state"] as? String) == "CHANGES_REQUESTED" }
            .compactMap { IssueDate.parse($0["submittedAt"] as? String) }
            .max()
        // Stateless "needs refine" rule (CROW-508): the latest non-merge,
        // non-rebase commit timestamp anchors "has the agent substantively
        // responded since the review?". A merge commit (parent count >= 2)
        // or a commit whose subject starts with `Merge branch|remote-tracking|
        // pull request` is excluded so the GitHub "Update branch" button
        // (default merge mode) and routine merges from main can't trick the
        // rule into thinking the agent pushed a fix.
        //
        // `authoredDate`, NOT `committedDate` (CROW-921). A real `git rebase`
        // (or "Update with rebase" on the Update-branch dropdown) replays the
        // existing feature commits with their *committer* date rewritten to
        // ~now. Those commits aren't merge commits, so under the old
        // committer-date rule they advanced `lastSubstantiveCommitAt` and the
        // needs-refine rule read a rebase as "the agent pushed a fix" — the
        // false negative that let CROW-921's PR park in CHANGES_REQUESTED
        // forever. `authoredDate` survives a rebase untouched, costs nothing
        // extra (same GraphQL node), and is cheaper than the tree-equality
        // check CROW-508 deferred.
        //
        // Accepted gap: `git commit --amend` and `git cherry-pick` ALSO
        // preserve `authoredDate` while rewriting `committedDate`, so a fix
        // delivered by amending is indistinguishable from a rebase using
        // dates alone (telling them apart needs the deferred tree check).
        // Both failure directions are the safe ones — needs-refine keeps
        // nudging the agent (bounded by its cooldown) and the CROW-921
        // re-request watcher stays quiet, so nobody pings a human reviewer
        // with a no-op review round.
        let commitNodes = LenientJSON.nodes(node, "commits")
        let lastSubstantiveCommitAt = commitNodes
            .compactMap { node -> Date? in
                guard let commit = node["commit"] as? [String: Any] else { return nil }
                let parents = (commit["parents"] as? [String: Any])?["totalCount"] as? Int ?? 1
                if parents >= 2 { return nil }
                let message = (commit["messageHeadline"] as? String) ?? ""
                if Self.isMergeCommitMessage(message) { return nil }
                return IssueDate.parse(commit["authoredDate"] as? String)
            }
            .max()
        // Who is blocking the PR right now, for the CROW-921 re-request
        // watcher. `latestReviews` is one review per author, so filtering to
        // CHANGES_REQUESTED yields exactly the reviewers whose verdict still
        // stands. Deduped but order-stable so the log and the `gh` argv read
        // the same way twice.
        var seenLogins: Set<String> = []
        let changesRequestedReviewerLogins = latestReviewNodes
            .filter { ($0["state"] as? String) == "CHANGES_REQUESTED" }
            .compactMap { ($0["author"] as? [String: Any])?["login"] as? String }
            .filter { !$0.isEmpty && seenLogins.insert($0).inserted }
        // Whether anyone has already been asked to look again, and who.
        //
        // Review requests are **per reviewer**: when A submits a review the
        // host clears only A's request, so a PR can carry a CHANGES_REQUESTED
        // verdict from A while B's original request is still pending. A
        // PR-wide "is anything pending" boolean therefore cannot decide
        // anything — an unrelated pending reviewer would read as "the ball is
        // with the reviewer" and silence both halves of the loop for a PR
        // whose findings nobody has addressed (review of #930).
        //
        // So carry both: the User logins (Teams have no login and are
        // deliberately not folded in — a team slug could collide with a user
        // login, and the intersection below is against review *authors*, who
        // are always Users), plus `totalCount` for the "anything at all"
        // question, which is the only thing a Team request can answer.
        // `PRStatus.changesRequestedReviewerIsPending` combines them.
        let reviewRequestsObj = node["reviewRequests"] as? [String: Any]
        let pendingReviewerLogins = LenientJSON.nodes(node, "reviewRequests")
            .compactMap { ($0["requestedReviewer"] as? [String: Any])?["login"] as? String }
            .filter { !$0.isEmpty }
        let hasPendingReviewRequest = ((reviewRequestsObj?["totalCount"] as? Int) ?? 0) > 0
        // Both connections present (even empty) means the lists above are
        // authoritative. The stale-PR query selects neither (CROW-1763).
        let reviewsFetched = node["latestReviews"] is [String: Any] && reviewRequestsObj != nil
        // The viewer's own latest verdict, from the `reviews(author:, states:)`
        // selection the stale-PR query adds (CROW-945). Absent on every other
        // path, which leaves this nil — "not fetched", never "no review".
        //
        // The state filter is redundant against today's query (which already
        // filters server-side) and kept anyway: it is the assertion that only a
        // verdict closes a round, so a future selection-set edit that widened
        // or dropped `states:` would degrade to "no timestamp" rather than
        // silently start closing rounds on a COMMENTED review.
        let viewerLastReviewedAt = LenientJSON.nodes(node, "reviews")
            .filter { Self.roundClosingReviewStates.contains(($0["state"] as? String) ?? "") }
            .compactMap { IssueDate.parse($0["submittedAt"] as? String) }
            .max()
        return PRRecord(
            number: number,
            url: url,
            state: state,
            mergeable: mergeable,
            mergeStateStatus: mergeStateStatus,
            reviewDecision: reviewDecision,
            isDraft: isDraft,
            headRefName: headRefName,
            headRefOid: headRefOid,
            baseRefName: baseRefName,
            repoNameWithOwner: repoName,
            labels: labels,
            linkedIssueReferences: linkedRefs,
            checksState: checksState,
            failedCheckNames: failedCheckNames,
            latestReviewStates: reviewStates,
            approvedCommitOids: Self.approvedCommitOids(latestReviewNodes),
            approvedReviewerLogins: Self.approvedReviewerLogins(latestReviewNodes),
            lastChangesRequestedAt: lastChangesRequestedAt,
            lastSubstantiveCommitAt: lastSubstantiveCommitAt,
            changesRequestedReviewerLogins: changesRequestedReviewerLogins,
            pendingReviewerLogins: pendingReviewerLogins,
            hasPendingReviewRequest: hasPendingReviewRequest,
            reviewsFetched: reviewsFetched,
            viewerLastReviewedAt: viewerLastReviewedAt,
            mergeCommitOid: mergeCommitOid,
            repoAutoMergeAllowed: repoAutoMergeAllowed,
            ciGatePresent: ciGatePresent,
            anyCheckPending: anyCheckPending,
            hasNonGateTerminalNonSuccess: hasNonGateTerminalNonSuccess,
            ciGatePassed: ciGatePassed,
            reviewingBy: reviewingBy(from: node, labels: labels),
            reviewingStatus: runningReview(onHeadOf: node),
            isCrossRepository: isCrossRepository,
            headRepoNameWithOwner: headRepoNameWithOwner,
            headRepoURL: headRepoURL,
            selfReviewState: selfReviewState,
            selfReviewAt: selfReviewAt
        )
    }

    /// Decide whether a commit subject line indicates a rebase/merge that
    /// should NOT advance "agent substantively responded since review".
    /// Match anchored to the start of the line; the prefix list mirrors what
    /// `git merge` / GitHub's "Update branch" button produce. Public so
    /// `parsePRNode` and unit tests share the same definition.
    nonisolated static func isMergeCommitMessage(_ headline: String) -> Bool {
        let trimmed = headline.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("Merge branch ")
            || trimmed.hasPrefix("Merge remote-tracking ")
            || trimmed.hasPrefix("Merge pull request ")
    }

    /// Review states that constitute a *verdict* and therefore close a review
    /// round. COMMENTED and PENDING are excluded on purpose: `crow-review-pr`
    /// mandates `--request-changes`/`--approve` and forbids `--comment`, so a
    /// comment is notes without a decision and the round stays open. PENDING is
    /// an unsubmitted draft and carries no `submittedAt` at all.
    ///
    /// Shared by the two paths that answer "has the viewer closed this round?" —
    /// `parseReviewRequests` (the `review-requested:@me` search) and
    /// `parsePRNode` (the stale-PR query, which also passes these to GraphQL as
    /// `states:`). One definition so the two can't drift into disagreeing about
    /// what closes a round. Both feed `decideReviewCompletions`, which
    /// auto-completes a review session — hence the narrowness.
    static let roundClosingReviewStates: Set<String> = ["APPROVED", "CHANGES_REQUESTED", "DISMISSED"]

    /// Every review state the **board** routes on — a strict superset that adds
    /// COMMENTED (CROW-990).
    ///
    /// The two sets answer different questions and must stay separate. "Is my
    /// review round over?" excludes a comment; "who owes the next move?" does
    /// not — a PR you left comments on is parked with its author, and narrowing
    /// this to `roundClosingReviewStates` is precisely what left three such PRs
    /// in no group at all. Widening `roundClosingReviewStates` instead would
    /// make a `--comment` review auto-complete a live review session, which
    /// CROW-945 deliberately forbids.
    static let boardVerdictReviewStates: Set<String> = roundClosingReviewStates.union(["COMMENTED"])

    /// - Parameter acceptedStates: which review states count as the viewer's
    ///   last word. Defaults to the round-closing set because the requested
    ///   queue's `viewerLastReviewedAt` feeds `decideReviewCompletions`; the
    ///   board-only `reviewed-by:@me` paths widen it.
    static func parseReviewRequests(
        _ searchObj: [String: Any]?,
        viewerLogin: String?,
        acceptedStates: Set<String> = roundClosingReviewStates
    ) -> [ReviewRequest] {
        let nodes = LenientJSON.nodes(searchObj)
        var requests: [ReviewRequest] = []
        for node in nodes {
            guard let number = node["number"] as? Int,
                  let title = node["title"] as? String,
                  let url = node["url"] as? String else { continue }
            let repoName = (node["repository"] as? [String: Any])?["nameWithOwner"] as? String ?? ""
            let authorLogin = (node["author"] as? [String: Any])?["login"] as? String ?? ""
            let isDraft = (node["isDraft"] as? Bool) ?? false
            let headBranch = (node["headRefName"] as? String) ?? ""
            let headRefOid = node["headRefOid"] as? String
            let baseBranch = (node["baseRefName"] as? String) ?? ""
            let updatedAt = IssueDate.parse(node["updatedAt"] as? String)
            let prState = node["state"] as? String
            // `mergedAt` first: a merged PR carries both, and the merge is the
            // event the Recently completed window measures from.
            let completedAt = IssueDate.parse(node["mergedAt"] as? String)
                ?? IssueDate.parse(node["closedAt"] as? String)
            let labels = LenientJSON.nodes(node, "labels")
                .compactMap { labelNode -> LabelInfo? in
                    guard let name = labelNode["name"] as? String else { return nil }
                    return LabelInfo(name: name, color: labelNode["color"] as? String)
                }
            var viewerLastReviewedAt: Date?
            var viewerLastReviewState: ReviewVerdict?
            var viewerLastReviewedHeadSha: String?
            if let viewerLogin {
                for review in LenientJSON.nodes(node, "reviews") {
                    guard let author = (review["author"] as? [String: Any])?["login"] as? String,
                          author == viewerLogin,
                          let state = review["state"] as? String,
                          acceptedStates.contains(state),
                          let submittedAt = IssueDate.parse(review["submittedAt"] as? String) else { continue }
                    if viewerLastReviewedAt == nil || submittedAt > viewerLastReviewedAt! {
                        viewerLastReviewedAt = submittedAt
                        // Decoded from the same node as the timestamp, so the
                        // pair can never disagree about which review won. Both
                        // accepted-state sets are subsets of `ReviewVerdict`'s
                        // raw values, so this never fails — but a `nil` here
                        // would leave a timestamp with no verdict, so drop the
                        // timestamp too rather than emit a half record the
                        // board would misclassify.
                        viewerLastReviewState = ReviewVerdict(rawValue: state)
                        if viewerLastReviewState == nil { viewerLastReviewedAt = nil }
                        // The head this review was submitted against (CROW-997).
                        // Assigned unconditionally inside the winner branch — an
                        // absent `commit` must *clear* a previous round's SHA,
                        // not leave it behind, or the board would compare the
                        // current head against a review two rounds old and read
                        // "author pushed" as "nothing new".
                        viewerLastReviewedHeadSha = (review["commit"] as? [String: Any])?["oid"] as? String
                    }
                }
            }
            let running = runningReview(onHeadOf: node)
            requests.append(ReviewRequest(
                id: "github:\(repoName)#\(number)",
                prNumber: number,
                title: title,
                url: url,
                repo: repoName,
                author: authorLogin,
                headBranch: headBranch,
                baseBranch: baseBranch,
                isDraft: isDraft,
                requestedAt: updatedAt,
                labels: labels,
                provider: .github,
                headRefOid: headRefOid,
                viewerLastReviewedAt: viewerLastReviewedAt,
                viewerLastReviewState: viewerLastReviewState,
                viewerLastReviewedHeadSha: viewerLastReviewedHeadSha,
                reviewingBy: running?.reviewer(of: url) ?? reviewingBy(from: node, labels: labels),
                reviewingStatus: running,
                state: prState,
                completedAt: completedAt
            ))
        }
        return requests.sorted { ($0.requestedAt ?? .distantPast) > ($1.requestedAt ?? .distantPast) }
    }

    /// The `reviewed-by:@me` half of the board — PRs that have already **left**
    /// the requested queue (CROW-982, widened by CROW-990).
    ///
    /// Two searches in, one list out. `open` is `state:open` (PRs parked with
    /// their author, or approved and not yet merged); `completed` is the
    /// closed-since window (merged or closed). They are merged here rather than
    /// carried separately because every consumer downstream wants the same
    /// thing — "PRs I reviewed that nothing is asking me about" — and
    /// `ReviewGroup.classify` already reads the lifecycle state off each row to
    /// decide which heading it belongs under.
    ///
    /// **No verdict filter.** CROW-982 kept only approvals here, on the
    /// reasoning that a changes-requested PR would already be in the requested
    /// queue. It isn't: GitHub clears the pending request on submit, so that
    /// filter didn't dedupe those rows, it deleted them — eight live PRs
    /// visible nowhere in Crow. Routing is `classify`'s job now, and it is the
    /// only place that decides.
    ///
    /// The 24 h cutoff is deliberately *not* applied here: it belongs at
    /// serialization time so the window tracks the clock rather than the poll.
    static func parseReviewedPRs(
        open: [String: Any]?,
        completed: [String: Any]?,
        viewerLogin: String?
    ) -> [ReviewRequest] {
        // No login means the `viewer { login }` selection failed (a degraded or
        // SAML-partial response). Every verdict would parse as nil, so every row
        // would classify into no group anyway — return early and make the "not
        // fetched" case explicit rather than incidental.
        guard let viewerLogin, !viewerLogin.isEmpty else { return [] }
        let openRows = parseReviewRequests(open, viewerLogin: viewerLogin, acceptedStates: boardVerdictReviewStates)
        let completedRows = parseReviewRequests(completed, viewerLogin: viewerLogin, acceptedStates: boardVerdictReviewStates)
        // `state:open` and `is:closed` are mutually exclusive within one index
        // snapshot, so an overlap should be impossible — but a PR rendering
        // twice is a visible bug and this costs one dictionary, so the completed
        // row wins by construction rather than by trusting GitHub's indexer.
        var byURL: [String: ReviewRequest] = [:]
        for row in openRows { byURL[row.url] = row }
        for row in completedRows { byURL[row.url] = row }
        return byURL.values.sorted { ($0.requestedAt ?? .distantPast) > ($1.requestedAt ?? .distantPast) }
    }

    static func parseStalePRResponse(_ output: String, refs: [PRRef]) -> [PRRef: PRRecord] {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any] else { return [:] }
        return parseStalePRData(dataObj, refs: refs)
    }

    /// Parse an already-decoded GraphQL `data` object into per-ref records.
    ///
    /// Split out of `parseStalePRResponse` so the SAML partial-recovery path can
    /// feed it `GitHubTaskBackend.decodeGraphQLData`'s output — that helper peels
    /// the trailing `gh:` error line off the merged stdout+stderr blob, which a
    /// plain `JSONSerialization` pass on the raw blob cannot do.
    ///
    /// Per-ref nulls are already tolerated: GitHub nullifies the whole `prN`
    /// alias for a repo the token can't reach, and `dataObj["pr\(i)"] as?
    /// [String: Any]` yields nil for `NSNull`, so that ref is simply absent.
    static func parseStalePRData(_ dataObj: [String: Any], refs: [PRRef]) -> [PRRef: PRRecord] {
        var out: [PRRef: PRRecord] = [:]
        for (i, ref) in refs.enumerated() {
            guard let repoObj = dataObj["pr\(i)"] as? [String: Any],
                  let prObj = repoObj["pullRequest"] as? [String: Any],
                  let rec = parsePRNode(prObj) else { continue }
            out[ref] = rec
        }
        return out
    }

    /// Recover the accessible-repo PR states GitHub returned alongside a SAML
    /// `errors` entry. Symmetric with `mergeMonitoredHalves`: `prStates`
    /// batches every stale ref into one aliased query, so one SAML-restricted
    /// repo made `gh` exit non-zero and took every *other* ref's state down
    /// with it (#894). GitHub nullifies only the offending `prN` alias and
    /// resolves the rest; recover those.
    ///
    /// Returns `[:]` when no body is recoverable — the caller treats that
    /// identically to "no stale states", and this never throws.
    static func recoverPartialStalePRStates(fromSAMLBlob blob: String, refs: [PRRef]) -> [PRRef: PRRecord] {
        guard let dataObj = GitHubTaskBackend.decodeGraphQLData(blob) else { return [:] }
        return parseStalePRData(dataObj, refs: refs)
    }

    static func parseRecentPRsResponse(
        _ output: String,
        parsed: [(idx: Int, cand: BranchCandidate, owner: String, repo: String)]
    ) -> [BranchPRMatch] {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any] else { return [] }
        var matches: [BranchPRMatch] = []
        for p in parsed {
            let repoObj = dataObj["pr\(p.idx)"] as? [String: Any]
            for node in LenientJSON.nodes(repoObj, "pullRequests") {
                guard let number = node["number"] as? Int,
                      let url = node["url"] as? String,
                      let state = node["state"] as? String else { continue }
                let updatedAt = IssueDate.parse(node["updatedAt"] as? String)
                matches.append(BranchPRMatch(
                    candidate: p.cand,
                    number: number,
                    url: url,
                    state: state,
                    updatedAt: updatedAt
                ))
            }
        }
        return matches
    }

    // MARK: - A review is running (CROW-1310, crow#1975)

    /// The head commit's `crow/reviewing` status, as a selection on a
    /// `PullRequest`'s own `commits` field.
    static let reviewingStatusSelection = """
    commits(last: 1) { nodes { commit { oid status { context(name: "\(ReviewingLabel.statusContext)") { context description targetUrl creator { login } } } } } }
    """

    static let reviewingStatusQuery = """
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        pullRequest(number: $number) { head: \(reviewingStatusSelection) }
      }
    }
    """

    /// The head commit under `reviewingStatusSelection`'s `head` alias.
    private static func headCommit(_ node: [String: Any]) -> [String: Any]? {
        LenientJSON.nodes(node, "head").last?["commit"] as? [String: Any]
    }

    /// The review that commit's status says is running.
    private static func runningReview(onHeadOf node: [String: Any]) -> ReviewingLabel.Running? {
        let status = (headCommit(node)?["status"] as? [String: Any])?["context"] as? [String: Any]
        return ReviewingLabel.Running(
            context: status?["context"] as? String,
            description: status?["description"] as? String,
            creator: (status?["creator"] as? [String: Any])?["login"] as? String,
            link: status?["targetUrl"] as? String)
    }

    static func parseReviewingStatus(_ output: String) throws -> ReviewingStatus {
        guard let dataObj = decodeStrictGraphQLData(output),
              let pr = (dataObj["repository"] as? [String: Any])?["pullRequest"] as? [String: Any],
              let sha = headCommit(pr)?["oid"] as? String else {
            throw ProviderError.commandFailed("reviewingStatus: no head commit in the GraphQL response")
        }
        return ReviewingStatus(headSHA: sha, running: runningReview(onHeadOf: pr))
    }

    static let openReviewingLabelsSearch = #"label:"crow:reviewing" is:open"#

    static let openReviewingLabelsQuery = """
    query($q: String!) {
      viewer { login }
      search(type: ISSUE, query: $q, first: 100) {
        nodes {
          ... on PullRequest {
            url
            labels(first: 50) { nodes { name } }
            timelineItems(last: 30, itemTypes: [LABELED_EVENT]) {
              nodes {
                ... on LabeledEvent {
                  createdAt
                  actor { login }
                  label { name }
                }
              }
            }
          }
        }
      }
    }
    """

    /// Login of the latest `crow:reviewing` add, but only when that label is
    /// on the PR now. A leftover `LabeledEvent` after a hand removal must not
    /// keep advertising a review that has ended.
    static func reviewingBy(from node: [String: Any], labels: [LabelInfo]) -> String? {
        guard labels.contains(where: {
            $0.name.caseInsensitiveCompare(ReviewingLabel.name) == .orderedSame
        }) else { return nil }
        return ReviewingLabel.latestActor(in: labeledEvents(from: node))
    }

    static func labeledEvents(from node: [String: Any]) -> [ReviewingLabel.Event] {
        LenientJSON.nodes(node, "timelineItems").compactMap { item in
            guard let name = (item["label"] as? [String: Any])?["name"] as? String else { return nil }
            let actor = (item["actor"] as? [String: Any])?["login"] as? String
            return ReviewingLabel.Event(
                label: name,
                actor: actor,
                createdAt: IssueDate.parse(item["createdAt"] as? String)
            )
        }
    }

    static func parseOpenReviewingLabels(_ output: String) throws -> ReviewingLabelListing {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any] else {
            throw ProviderError.commandFailed("listOpenReviewingLabels: failed to parse GraphQL response")
        }
        let viewer = (dataObj["viewer"] as? [String: Any])?["login"] as? String ?? ""
        let candidates = LenientJSON.nodes(dataObj["search"] as? [String: Any]).compactMap { node -> ReviewingLabel.Candidate? in
            guard let url = node["url"] as? String, !url.isEmpty else { return nil }
            return ReviewingLabel.Candidate(
                url: url,
                latestActor: ReviewingLabel.latestActor(in: labeledEvents(from: node)),
                hasFullSuiteLabel: CIGateConvention.hasFullSuiteLabel(
                    LenientJSON.nodes(node, "labels").compactMap { ($0["name"] as? String).map { LabelInfo(name: $0) } })
            )
        }
        return ReviewingLabelListing(viewerLogin: viewer, candidates: candidates)
    }
}

// MARK: - Manual merge snapshot (CROW-1598)

extension GitHubCodeBackend {
    /// What the operator's **Merge PR** click needs to decide, read fresh:
    /// the PR's gates, its head, and the repository's allowed merge methods.
    static let mergeSnapshotQuery = """
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        squashMergeAllowed mergeCommitAllowed rebaseMergeAllowed autoMergeAllowed nameWithOwner
        pullRequest(number: $number) {
          number url title state isDraft mergeable mergeStateStatus reviewDecision
          headRefName headRefOid
          labels(first: 50) { nodes { name } }
          statusCheckRollup {
            state
            contexts(first: \(rollupContextsPageSize)) {
              nodes {
                __typename
                ... on CheckRun { name conclusion status startedAt completedAt checkSuite { workflowRun { workflow { name } } } }
                ... on StatusContext { context state createdAt }
              }
            }
          }
          latestReviews(first: 20) { nodes { state } }
          reviewAuthors: latestReviews(first: 20) { nodes { author { login } state commit { oid } } }
          reviewRequests(first: 20) {
            totalCount
            nodes { requestedReviewer { __typename ... on User { login } } }
          }
        }
      }
    }
    """

    /// Everything that can require a base branch's PRs to be up to date
    /// (crow#1972). `branchProtectionRule` is null both when there is no
    /// classic rule and when the viewer may not read it; `refUpdateRule`, which
    /// anyone with read access gets, tells the two apart.
    static let baseUpToDateRuleQuery = """
    query($owner: String!, $name: String!, $ref: String!) {
      repository(owner: $owner, name: $name) {
        ref(qualifiedName: $ref) {
          branchProtectionRule { requiresStatusChecks requiresStrictStatusChecks }
          refUpdateRule { requiredStatusCheckContexts }
          rules(first: 100) {
            totalCount
            nodes { type parameters { ... on RequiredStatusChecksParameters { strictRequiredStatusChecksPolicy } } }
          }
        }
      }
    }
    """

    /// `true` when a ruleset or classic protection asks for it, `false` only
    /// when both were read and neither does, `nil` when part of the answer is
    /// missing: no such ref, classic protection the viewer can't read, or a
    /// rule that came back null or past the first page.
    static func parseBaseUpToDateRule(_ output: String) throws -> Bool? {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any] else {
            throw ProviderError.commandFailed("baseRequiresUpToDateBranch: failed to parse GraphQL response")
        }
        guard let ref = (dataObj["repository"] as? [String: Any])?["ref"] as? [String: Any] else { return nil }

        let rules = ref["rules"] as? [String: Any]
        let ruleNodes = LenientJSON.nodes(rules)
        let statusCheckRules = ruleNodes.filter { ($0["type"] as? String) == "REQUIRED_STATUS_CHECKS" }
        let strictFlags = statusCheckRules.map {
            ($0["parameters"] as? [String: Any])?["strictRequiredStatusChecksPolicy"] as? Bool
        }
        let classic = ref["branchProtectionRule"] as? [String: Any]
        let classicStrict = classic.map {
            ($0["requiresStatusChecks"] as? Bool ?? true) && ($0["requiresStrictStatusChecks"] as? Bool ?? false)
        }
        if strictFlags.contains(true) || classicStrict == true { return true }

        guard let total = rules?["totalCount"] as? Int, total == ruleNodes.count,
              !strictFlags.contains(nil) else { return nil }
        // A key that is missing altogether was not read; null means no rule.
        let classicReadable = classic != nil || ref["refUpdateRule"] is NSNull
        return classicReadable ? false : nil
    }

    static func parseMergeSnapshot(_ output: String) throws -> PRMergeSnapshot {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any],
              let repo = dataObj["repository"] as? [String: Any] else {
            throw ProviderError.commandFailed("fetchMergeSnapshot: failed to parse GraphQL response")
        }
        guard let pr = repo["pullRequest"] as? [String: Any] else {
            throw ProviderError.commandFailed("fetchMergeSnapshot: pull request not in response")
        }
        var allowed: Set<PRMergeMethod> = []
        if repo["squashMergeAllowed"] as? Bool == true { allowed.insert(.squash) }
        if repo["mergeCommitAllowed"] as? Bool == true { allowed.insert(.merge) }
        if repo["rebaseMergeAllowed"] as? Bool == true { allowed.insert(.rebase) }
        // The per-reviewer reads the merge gate's merge-without-review path
        // needs (crow#1817), parsed as the board poll parses them
        // (`parsePRNode`): standing change requests, pending requests, and
        // whether both connections came back at all.
        // `reviewAuthors` is `latestReviews` again with each author, under an
        // alias so the plain `latestReviews` read stays as it was.
        let latestReviewNodes = LenientJSON.nodes(pr, "reviewAuthors")
        var seenLogins: Set<String> = []
        let changesRequestedReviewerLogins = latestReviewNodes
            .filter { ($0["state"] as? String) == "CHANGES_REQUESTED" }
            .compactMap { ($0["author"] as? [String: Any])?["login"] as? String }
            .filter { !$0.isEmpty && seenLogins.insert($0).inserted }
        let reviewRequestsObj = pr["reviewRequests"] as? [String: Any]
        let pendingReviewerLogins = LenientJSON.nodes(pr, "reviewRequests")
            .compactMap { ($0["requestedReviewer"] as? [String: Any])?["login"] as? String }
            .filter { !$0.isEmpty }
        let rollup = pr["statusCheckRollup"] as? [String: Any]
        let selfReviewNode = latestRunPerCheck(LenientJSON.nodes(rollup, "contexts")).last {
            ($0["context"] as? String) == ReviewBodyPost.selfReviewContext
        }
        return PRMergeSnapshot(
            number: (pr["number"] as? Int) ?? 0,
            url: (pr["url"] as? String) ?? "",
            state: (pr["state"] as? String) ?? "",
            isDraft: (pr["isDraft"] as? Bool) ?? false,
            mergeable: (pr["mergeable"] as? String) ?? "UNKNOWN",
            mergeStateStatus: (pr["mergeStateStatus"] as? String) ?? "UNKNOWN",
            reviewDecision: (pr["reviewDecision"] as? String) ?? "",
            latestReviewStates: LenientJSON.nodes(pr, "latestReviews").compactMap { $0["state"] as? String },
            approvedCommitOids: approvedCommitOids(latestReviewNodes),
            // Latest run per check, like the board's read (CROW-1675): a stale
            // superseded red must not refuse a merge GitHub would accept.
            checksState: effectiveChecksState(rollup: pr["statusCheckRollup"] as? [String: Any]),
            headRefOid: (pr["headRefOid"] as? String) ?? "",
            headRefName: (pr["headRefName"] as? String) ?? "",
            allowedMergeMethods: allowed,
            title: (pr["title"] as? String) ?? "",
            repoNameWithOwner: (repo["nameWithOwner"] as? String) ?? "",
            labels: LenientJSON.nodes(pr, "labels").compactMap { $0["name"] as? String },
            changesRequestedReviewerLogins: changesRequestedReviewerLogins,
            pendingReviewerLogins: pendingReviewerLogins,
            hasPendingReviewRequest: ((reviewRequestsObj?["totalCount"] as? Int) ?? 0) > 0,
            reviewsFetched: pr["latestReviews"] is [String: Any] && pr["reviewAuthors"] is [String: Any]
                && reviewRequestsObj != nil,
            selfReviewState: SelfReviewState.from(statusState: selfReviewNode?["state"] as? String),
            repoAutoMergeAllowed: repo["autoMergeAllowed"] as? Bool
        )
    }
}
