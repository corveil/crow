import Foundation
import CrowCore
import CrowPersistence
import CrowProvider

/// Auto-complete + auto-cleanup, extracted from `IssueTracker` (CROW-1094).
/// Syncs In-Review status, completes finished work/review sessions on positive
/// evidence of closure, and reaps expired completed/archived sessions. All
/// completion decisions are pure `nonisolated static` functions for unit
/// testing; the instance methods only read `appState` and fire its completion
/// callbacks. `public` because `reviewKickoffAction` / `ReviewKickoffAction`
/// are the cross-module review-kickoff decision consumed by `ReviewsPayload`
/// and `SessionService` (re-exposed under the old `IssueTracker.` spelling).
@MainActor
public final class SessionCompletionController {
    private unowned let owner: IssueTracker
    private var appState: AppState { owner.appState }

    /// Local alias mirroring `IssueTracker.ViewerPR` (both are `PRRecord`).
    typealias ViewerPR = PRRecord

    init(owner: IssueTracker) { self.owner = owner }

    // MARK: - Auto-Complete (piggyback)

    /// Sync active sessions whose linked ticket has "In Review" project status to .inReview session status.
    func syncInReviewSessions(issues: [AssignedIssue]) {
        let inReviewURLs = Set(issues.filter { $0.projectStatus == .inReview }.map(\.url))

        for session in appState.activeSessions {
            guard let ticketURL = session.effectiveTicketURL(from: appState.links(for: session.id)) else { continue }
            if inReviewURLs.contains(ticketURL) {
                print("[IssueTracker] Session '\(session.name)' — ticket is In Review on project board, updating session status")
                appState.onSetSessionInReview?(session.id)
            }
        }
    }

    /// Decision returned by `decideSessionCompletions` — carries both the
    /// session to complete and a short reason used in the log line emitted
    /// by the adapter.
    struct CompletionDecision: Equatable {
        let sessionID: UUID
        let reason: String
    }

    /// The reasons `decideSessionCompletions` gives for a PR that merged or
    /// closed. A child's parent hears of either (crow#1831).
    nonisolated static let prMergedReason = "PR merged"
    nonisolated static let prClosedReason = "PR closed"

    /// Result of a completion-decision pass. `floorGuardTriggered` is `true`
    /// when the decider refused to complete any ticketed session because the
    /// fetched open-issue set was empty while candidate sessions had ticket
    /// URLs — a strong indicator that the underlying GraphQL response was
    /// partial or errored. `completions` can still hold PR-only sessions
    /// (#1815), which the guard doesn't cover. Surfaced so the adapter can
    /// log a warning and tests can assert the guard fired.
    struct CompletionResult: Equatable {
        let completions: [CompletionDecision]
        let floorGuardTriggered: Bool
        /// Sessions whose own evidence would complete them but that still
        /// have live children (crow#1830). Not completed this cycle.
        var held: [HeldCompletion] = []
    }

    /// A completion held back for live children (crow#1830): what would have
    /// completed the session, and how many of its children are still live.
    struct HeldCompletion: Equatable {
        let sessionID: UUID
        let reason: String
        let liveChildren: Int
    }

    /// Decide which candidate sessions should be auto-completed based on
    /// the current refresh payload. Requires positive evidence of closure:
    /// a PR-linked session needs its PR in `prsByURL` with state `MERGED`
    /// or `CLOSED`; an issue-only session needs its ticket URL in
    /// `closedIssueURLs`. Missing-from-open is no longer sufficient.
    ///
    /// A session is ticketed when `set-ticket` wrote `ticketURL` **or** when
    /// it has an `add-link --type ticket` row (CROW-1244). The two stores are
    /// the same product concept; auto-complete used to ignore the link.
    ///
    /// A session with no ticket but a `pr` link completes on that PR alone
    /// (#1815), under the same MERGED/CLOSED and `prDataComplete` rules: a PR
    /// opened before a ticket was linked, a `/crow-workspace` run on a PR with
    /// no closing issue, and the ticketless child sessions that carry extra
    /// PRs. Review sessions are left out: `decideReviewCompletions` owns them.
    /// A session with neither a ticket nor a PR never completes here.
    ///
    /// `prDataComplete` is `false` when the stale-PR follow-up errored
    /// (rate-limited, non-zero exit, parse failure). In that case, PR-linked
    /// completions are skipped entirely to avoid completing on stale data.
    ///
    /// The floor guard counts ticketed candidates only, and holds back only
    /// ticketed completions. An empty open-issue set says nothing about PR
    /// data, so PR-only sessions neither trip it nor wait on it; `prDataComplete`
    /// is their integrity check.
    ///
    /// `childrenByParentID` holds each session's children (crow#1830), as
    /// ``SessionChildren/byParent(_:)`` reads them while `threads.children` is
    /// on; empty (the default) while it is off. A session that would complete
    /// but has a live child (``ChildSpawn/isLive(_:)``: not completed, not
    /// archived) goes to `held` instead: a finished parent with live child
    /// work is not done. Nothing about the hold is stored, so the first cycle
    /// after its last child completes or is archived completes it, as long as
    /// its own evidence still holds then. A closed ticket can drop out of
    /// `closedIssueURLs` (issues closed since yesterday) during a long hold;
    /// the adapter remembers the ticket a hold was decided on, reads one it
    /// hasn't seen closed, and passes both back in `closedIssueURLs`
    /// (``issueURLsToLookUp(candidateSessions:linksBySessionID:openIssueURLs:closedIssueURLs:childrenByParentID:)``).
    nonisolated static func decideSessionCompletions(
        candidateSessions: [Session],
        linksBySessionID: [UUID: [SessionLink]],
        openIssueURLs: Set<String>,
        closedIssueURLs: Set<String>,
        prsByURL: [String: ViewerPR],
        prDataComplete: Bool,
        childrenByParentID: [UUID: [Session]] = [:]
    ) -> CompletionResult {
        func ticketURL(for session: Session) -> String? {
            session.effectiveTicketURL(from: linksBySessionID[session.id] ?? [])
        }
        func prLink(for session: Session) -> SessionLink? {
            (linksBySessionID[session.id] ?? []).first(where: { $0.linkType == .pr })
        }
        /// A MERGED or CLOSED PR, read only from complete PR data.
        func prDecision(for session: Session, prLink: SessionLink) -> CompletionDecision? {
            guard prDataComplete, let pr = prsByURL[prLink.url] else { return nil }
            switch pr.state {
            case "MERGED": return CompletionDecision(sessionID: session.id, reason: prMergedReason)
            case "CLOSED": return CompletionDecision(sessionID: session.id, reason: prClosedReason)
            default: return nil
            }
        }

        // Floor guard: if we have ticketed candidates but openIssueURLs is
        // empty, the consolidated query likely returned partial data. Skip
        // the ticketed completions this cycle. This is belt-and-suspenders —
        // the positive-evidence rules below already refuse to complete
        // without a MERGED/CLOSED PR or a closedIssueURLs hit — but the guard
        // catches future regressions that reintroduce an absence-based path.
        let floorGuardTriggered = openIssueURLs.isEmpty
            && candidateSessions.contains { ticketURL(for: $0) != nil }

        var decisions: [CompletionDecision] = []
        for session in candidateSessions {
            guard let ticketURL = ticketURL(for: session) else {
                // PR-only (#1815). No ticket, so no open-issue check and no
                // floor guard: the PR's own state is the whole decision.
                if session.kind != .review, let link = prLink(for: session),
                   let decision = prDecision(for: session, prLink: link) {
                    decisions.append(decision)
                }
                continue
            }
            if floorGuardTriggered { continue }
            if openIssueURLs.contains(ticketURL) { continue }

            if let link = prLink(for: session) {
                if let decision = prDecision(for: session, prLink: link) {
                    decisions.append(decision)
                }
                continue
            }

            if session.provider == .github || session.provider == nil {
                if closedIssueURLs.contains(ticketURL) {
                    decisions.append(CompletionDecision(sessionID: session.id, reason: "issue closed"))
                }
            }
        }

        // The children hold (crow#1830): a decision for a session with a live
        // child waits for that child.
        var completions: [CompletionDecision] = []
        var held: [HeldCompletion] = []
        for decision in decisions {
            let live = (childrenByParentID[decision.sessionID] ?? [])
                .filter { $0.id != decision.sessionID && ChildSpawn.isLive($0) }.count
            if live > 0 {
                held.append(HeldCompletion(sessionID: decision.sessionID, reason: decision.reason, liveChildren: live))
            } else {
                completions.append(decision)
            }
        }
        return CompletionResult(completions: completions, floorGuardTriggered: floorGuardTriggered, held: held)
    }

    /// The GitHub tickets the adapter reads directly this cycle (crow#1830):
    /// those of ticket-only sessions with children, while the ticket is
    /// neither open nor in `closedIssueURLs`. A parent can be held on its
    /// closed ticket for days, past the closed-issue search's window (issues
    /// closed since yesterday, first 50), and the decider needs the ticket in
    /// `closedIssueURLs` to complete it once nothing holds it. The adapter
    /// remembers the ticket a hold was decided on; this read finds one whose
    /// hold began before crowd did (a restart). It reads while children are
    /// still live, so the evidence is in hand before the last child goes,
    /// whether it completes, is archived or is deleted. Empty without
    /// `childrenByParentID` (the flag off), and under the floor guard.
    nonisolated static func issueURLsToLookUp(
        candidateSessions: [Session],
        linksBySessionID: [UUID: [SessionLink]],
        openIssueURLs: Set<String>,
        closedIssueURLs: Set<String>,
        childrenByParentID: [UUID: [Session]]
    ) -> Set<String> {
        guard !childrenByParentID.isEmpty, !openIssueURLs.isEmpty else { return [] }
        var urls: Set<String> = []
        for session in candidateSessions {
            let links = linksBySessionID[session.id] ?? []
            guard let ticketURL = session.effectiveTicketURL(from: links),
                  !openIssueURLs.contains(ticketURL), !closedIssueURLs.contains(ticketURL),
                  !links.contains(where: { $0.linkType == .pr }),
                  session.provider == .github || session.provider == nil
            else { continue }
            guard (childrenByParentID[session.id] ?? []).contains(where: { $0.id != session.id }) else { continue }
            urls.insert(ticketURL)
        }
        return urls
    }

    /// The reviewer-side auto-kickoff decision for a single review request,
    /// mirroring the legacy `AppDelegate.onReviewRequestsRefreshed` guard
    /// (retired in the headless-engine migration, ADR 0008). Pure so the
    /// daemon's imperative shell (repo-pattern filter, SHA fingerprint dedup,
    /// clone serializer) stays thin and this branch is unit-testable.
    ///
    /// - `.create`: no session exists for this PR yet — spawn a review session.
    /// - `.reReview`: a linked session exists but the PR head advanced past the
    ///   SHA it last reviewed (author pushed / force-pushed after a first pass).
    ///   The stale session is completed and a fresh one spun up against the new
    ///   head (CROW-290 keys each head as its own round; CROW-406's
    ///   `existingByPR` guards the clone window). Carries the stale session ID
    ///   so the caller tears it down before enqueuing.
    /// - `.skip`: a session already covers this PR at the current head.
    public enum ReviewKickoffAction: Equatable {
        case skip
        case create
        case reReview(staleSessionID: UUID)
    }

    /// - Parameters:
    ///   - reviewSessionID: the `ReviewRequest`'s cross-referenced session, or
    ///     nil until `IssueTracker` repopulates it (lags the actual session by
    ///     up to one refresh).
    ///   - headRefOid: the PR's current head SHA (nil when unfetched — never
    ///     re-reviews on a missing head).
    ///   - linkedSession: the session resolved from `reviewSessionID`.
    ///   - existingByPRSessionID: `AppState.existingReviewSession(forPRURL:)` —
    ///     the authoritative link-based lookup that catches an in-flight kickoff
    ///     before `reviewSessionID` is written back.
    nonisolated public static func reviewKickoffAction(
        reviewSessionID: UUID?,
        headRefOid: String?,
        linkedSession: Session?,
        existingByPRSessionID: UUID?
    ) -> ReviewKickoffAction {
        // B-fallback: linked session exists but its last-reviewed head is
        // stale relative to the PR's current head → re-review the new head.
        let shaAdvanced = linkedSession != nil
            && headRefOid != nil
            && linkedSession?.lastReviewedHeadSha != headRefOid
        if shaAdvanced, let staleID = reviewSessionID {
            return .reReview(staleSessionID: staleID)
        }
        // Create only when nothing already covers this PR (belt-and-suspenders:
        // the lagging `reviewSessionID` cross-ref plus the authoritative
        // link-based lookup, so the ~10s clone window can't double-kick).
        if reviewSessionID == nil && existingByPRSessionID == nil {
            return .create
        }
        return .skip
    }

    /// Decide which review sessions should be auto-completed. Four rules:
    ///   1. Viewer has submitted a formal review (APPROVED / CHANGES_REQUESTED
    ///      / DISMISSED) at a time strictly after `session.createdAt`. This
    ///      closes the round so that an author's subsequent `/refine` +
    ///      re-request lands as a fresh review request with no linked
    ///      session, letting the kickoff guard re-fire (CROW-290).
    ///   2. PR is MERGED — terminal state, always complete.
    ///   3. PR is CLOSED — terminal state, always complete.
    ///   4. Self-review verdict (CROW-1770): the viewer wrote the PR, its base
    ///      repo opts in through `selfReviewRepos`, and its `crow/review` status
    ///      on the head this session reviewed is `success` or `failure`, set
    ///      after the session was created. See "Rule 4" below.
    /// Rules 2 + 3 require the PR to be present in `prsByURL` with the
    /// matching state and `prDataComplete == true` so the old "missing
    /// from open review queue == done" rule isn't reintroduced under
    /// partial fetches.
    ///
    /// Rule 1 reads **two** sources and fires on the later of them (CROW-945).
    /// `reviewRequestsByPRURL` alone could not work: it is built from the
    /// `review-requested:@me` search, and GitHub clears the pending request the
    /// instant the viewer submits a review, so the PR leaves that search at
    /// exactly the moment the round should close. A rule sourced only from it
    /// could fire only by winning a race against GitHub's search index — which
    /// is why, in practice, review rounds never closed at all. `prsByURL`
    /// carries the same verdict read off the PR itself, which survives the
    /// request being consumed.
    ///
    /// Rule 1 is deliberately **not** gated on `prDataComplete`, including its
    /// new `prsByURL` branch. That flag exists to stop *absence* being read as
    /// evidence; rule 1 is *presence*-based — a degraded fetch yields no entry,
    /// hence a nil timestamp, hence no decision. Gating it would make the fix
    /// silently miss on any cycle where an unrelated provider errored, which is
    /// the same over-conservatism that leaves rounds open.
    ///
    /// Rule 4 exists because a self-review can't satisfy rule 1: GitHub
    /// refuses a verdict from the PR's author, so the review posts as
    /// COMMENTED and records its verdict as the `crow/review` commit status
    /// (CROW-1766). COMMENTED stays out of rule 1 everywhere (CROW-945), so
    /// rule 4 reads the status instead, and only for a round that rule 1
    /// can't close. It is presence-based like rule 1 and not gated on
    /// `prDataComplete`: a degraded fetch reads `.missing`, which closes
    /// nothing. It requires:
    ///   - the viewer to be the PR's author (`session.reviewAuthor` equals
    ///     `viewerLogin`), and the PR not to be in the requested-of-me queue.
    ///     An opted-in repo also holds other people's PRs, and their Crow
    ///     posts `crow/review` too; a review requested of you there must
    ///     still close on your own verdict (rule 1), not on theirs. An unknown
    ///     viewer or author closes nothing.
    ///   - the PR's base repo to be on a `selfReviewRepos` list.
    ///   - the PR's current head to be the one this session reviewed
    ///     (`lastReviewedHeadSha`, or the in-place re-review's
    ///     `lastReRequestedHeadSha`). A status belongs to one commit, and a
    ///     push during the review leaves the new head with no verdict from this
    ///     round; the kickoff's head-advance re-review handles that head.
    ///   - the status to postdate the session (`selfReviewAt`), like rule 1's
    ///     timestamp. A head can still carry an earlier round's verdict when a
    ///     new review of it starts (`crow start-review` by hand), and that
    ///     verdict must not close the new round before its agent sets
    ///     `pending`.
    ///
    /// - Parameters:
    ///   - selfReviews: `AppConfig.selfReviews(repoSlug:)`, the repo opt-in.
    ///     Defaults to no repo, which leaves rule 4 off.
    ///   - viewerLogin: the `gh` viewer's login this cycle. Empty (the default,
    ///     and a degraded fetch) leaves rule 4 off.
    nonisolated static func decideReviewCompletions(
        reviewSessions: [Session],
        linksBySessionID: [UUID: [SessionLink]],
        openReviewPRURLs: Set<String>,
        prsByURL: [String: ViewerPR],
        reviewRequestsByPRURL: [String: ReviewRequest],
        prDataComplete: Bool,
        selfReviews: (String) -> Bool = { _ in false },
        viewerLogin: String = ""
    ) -> [CompletionDecision] {
        var decisions: [CompletionDecision] = []
        for session in reviewSessions {
            let sessionLinks = linksBySessionID[session.id] ?? []
            guard let prLink = sessionLinks.first(where: { $0.linkType == .pr }) else { continue }

            // Rule 1: viewer-submitted review after the session was created.
            let reviewedAt = [
                reviewRequestsByPRURL[prLink.url]?.viewerLastReviewedAt,
                prsByURL[prLink.url]?.viewerLastReviewedAt,
            ].compactMap { $0 }.max()
            if let reviewedAt, reviewedAt > session.createdAt {
                decisions.append(CompletionDecision(sessionID: session.id, reason: "viewer submitted review"))
                continue
            }

            // Rule 4: a self-review verdict on the reviewed head.
            if !openReviewPRURLs.contains(prLink.url),
               let pr = prsByURL[prLink.url],
               Self.selfReviewClosesRound(
                   session: session, pr: pr, viewerLogin: viewerLogin, selfReviews: selfReviews) {
                decisions.append(CompletionDecision(
                    sessionID: session.id, reason: "self-review verdict \(pr.selfReviewState.rawValue)"))
                continue
            }

            // Rules 2 + 3 — terminal PR states. Require complete data.
            guard prDataComplete else { continue }
            if openReviewPRURLs.contains(prLink.url) { continue }
            guard let pr = prsByURL[prLink.url] else { continue }
            switch pr.state {
            case "MERGED":
                decisions.append(CompletionDecision(sessionID: session.id, reason: "PR merged"))
            case "CLOSED":
                decisions.append(CompletionDecision(sessionID: session.id, reason: "PR closed"))
            default:
                break
            }
        }
        return decisions
    }

    /// Whether `pr`'s `crow/review` status closes `session`'s round (rule 4 of
    /// ``decideReviewCompletions(reviewSessions:linksBySessionID:openReviewPRURLs:prsByURL:reviewRequestsByPRURL:prDataComplete:selfReviews:viewerLogin:)``),
    /// the requested-queue check aside.
    nonisolated static func selfReviewClosesRound(
        session: Session, pr: ViewerPR, viewerLogin: String, selfReviews: (String) -> Bool
    ) -> Bool {
        guard !viewerLogin.isEmpty, let author = session.reviewAuthor,
              author.caseInsensitiveCompare(viewerLogin) == .orderedSame,
              pr.selfReviewState == .passing || pr.selfReviewState == .failing,
              let setAt = pr.selfReviewAt, setAt > session.createdAt,
              !pr.headRefOid.isEmpty,
              pr.headRefOid == session.lastReviewedHeadSha || pr.headRefOid == session.lastReRequestedHeadSha
        else { return false }
        let repo = pr.repoNameWithOwner.isEmpty
            ? (SelfReviewKickoff.gitHubPR(url: pr.url)?.repo ?? "") : pr.repoNameWithOwner
        return selfReviews(repo)
    }

    /// The sessions held for live children on the last cycle (crow#1830), so
    /// a hold is logged when it starts, not on every poll it lasts.
    private var heldForChildren: Set<UUID> = []

    /// Tickets known closed (crow#1830): the one a hold was decided on, and
    /// any a direct read found closed. They count as closed until their
    /// session completes or the ticket shows up open, so a parent released
    /// after its ticket left the closed-issue search completes however its
    /// last child went (completed, archived or deleted), or with the flag
    /// turned off.
    private(set) var knownClosedIssueURLs: Set<String> = []
    /// When each ticket was last read, so an open one is read once per
    /// ``issueLookupInterval``, not on every poll.
    private var issueLookedUpAt: [String: Date] = [:]
    /// The read in flight, if any. Tests await it.
    private(set) var issueLookup: Task<Void, Never>?
    static let issueLookupInterval: TimeInterval = 10 * 60

    /// How a parent's tickets are read: each URL's state, `open` or
    /// `closed`, and nothing for one that couldn't be read. Tests replace it.
    lazy var issueStateLookup: @MainActor ([String]) async -> [String: String] = { [unowned self] urls in
        let providerManager = self.owner.providerManager
        return await Task.detached {
            await Self.readIssueStates(urls: urls, providerManager: providerManager)
        }.value
    }

    /// `gh issue view --json state` for each GitHub issue URL.
    nonisolated static func readIssueStates(urls: [String], providerManager: ProviderManager) async -> [String: String] {
        var states: [String: String] = [:]
        for url in urls {
            guard let backend = providerManager.taskBackend(forURL: url) as? GitHubTaskBackend else { continue }
            do {
                if let state = try await backend.issueState(url: url) { states[url] = state }
            } catch {
                print("[IssueTracker] couldn't read the state of \(url): \(error.localizedDescription.prefix(200))")
            }
        }
        return states
    }

    /// Read the tickets that are due, off the main actor, and remember the
    /// closed ones for the next cycle. One read at a time.
    private func lookUpIssues(_ urls: Set<String>, now: Date) {
        issueLookedUpAt = issueLookedUpAt.filter { urls.contains($0.key) }
        guard issueLookup == nil else { return }
        let due = urls.filter { url in
            issueLookedUpAt[url].map { now.timeIntervalSince($0) >= Self.issueLookupInterval } ?? true
        }.sorted()
        guard !due.isEmpty else { return }
        for url in due { issueLookedUpAt[url] = now }
        print("[IssueTracker] reading \(due.count) ticket(s) of sessions with children: \(due.joined(separator: ", "))")
        issueLookup = Task { [weak self] in
            guard let self else { return }
            let states = await self.issueStateLookup(due)
            self.knownClosedIssueURLs.formUnion(states.filter { $0.value == "closed" }.keys)
            self.issueLookup = nil
        }
    }

    /// Complete active sessions whose ticket closed or whose PR merged or
    /// closed (a session with no ticket goes by its PR alone, #1815).
    /// Delegates to `decideSessionCompletions` so the decision logic is
    /// covered by unit tests without a shell/Process abstraction.
    ///
    /// With `threads.children` on in `config` (crow#1830), a session with a
    /// live child is held until its last child completes or is archived. A
    /// ticket a hold was decided on, or a parent's ticket a direct read found
    /// closed, counts as closed after it leaves `closedIssueURLs`.
    func autoCompleteFinishedSessions(
        openIssues: [AssignedIssue],
        closedIssueURLs: Set<String>,
        viewerPRs: [ViewerPR],
        prDataComplete: Bool,
        config: AppConfig = AppConfig(),
        now: Date = Date()
    ) {
        let openIssueURLs = Set(openIssues.map(\.url))
        let prsByURL = Dictionary(viewerPRs.map { ($0.url, $0) }, uniquingKeysWith: IssueTracker.mergePRRecords)

        let candidateSessions = appState.sessions.filter {
            !$0.isManager &&
            ($0.status == .active || $0.status == .paused || $0.status == .inReview)
        }
        var linksBySessionID: [UUID: [SessionLink]] = [:]
        for session in candidateSessions {
            linksBySessionID[session.id] = appState.links(for: session.id)
        }

        let childrenByParentID = SessionChildren.isOn(config) ? SessionChildren.byParent(appState.sessions) : [:]
        // A ticket known closed (crow#1830) counts until its session is done
        // or it shows up open again.
        func ticket(_ id: UUID, _ session: Session) -> String? {
            session.effectiveTicketURL(from: linksBySessionID[id] ?? [])
        }
        let candidateTickets = Set(candidateSessions.compactMap { ticket($0.id, $0) })
        knownClosedIssueURLs = knownClosedIssueURLs.intersection(candidateTickets).subtracting(openIssueURLs)
        let closedEvidence = closedIssueURLs.union(knownClosedIssueURLs)

        let result = Self.decideSessionCompletions(
            candidateSessions: candidateSessions,
            linksBySessionID: linksBySessionID,
            openIssueURLs: openIssueURLs,
            closedIssueURLs: closedEvidence,
            prsByURL: prsByURL,
            prDataComplete: prDataComplete,
            childrenByParentID: childrenByParentID
        )
        // The ticket a hold was decided on stays evidence after the search
        // drops it.
        let sessionsByID = Dictionary(uniqueKeysWithValues: candidateSessions.map { ($0.id, $0) })
        for hold in result.held {
            if let session = sessionsByID[hold.sessionID], let url = ticket(hold.sessionID, session),
               closedIssueURLs.contains(url) {
                knownClosedIssueURLs.insert(url)
            }
        }
        lookUpIssues(Self.issueURLsToLookUp(
            candidateSessions: candidateSessions,
            linksBySessionID: linksBySessionID,
            openIssueURLs: openIssueURLs,
            closedIssueURLs: closedEvidence,
            childrenByParentID: childrenByParentID
        ), now: now)

        let sessionNames = Dictionary(appState.sessions.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        for hold in result.held where !heldForChildren.contains(hold.sessionID) {
            let name = sessionNames[hold.sessionID] ?? hold.sessionID.uuidString
            let children = hold.liveChildren == 1 ? "1 live child" : "\(hold.liveChildren) live children"
            print("[IssueTracker] Session '\(name)' — \(hold.reason), not completing it: it has \(children)")
        }
        heldForChildren = Set(result.held.map(\.sessionID))

        // Only ticketed completions are held back; PR-only ones (#1815) in
        // `result.completions` still go through.
        if result.floorGuardTriggered {
            let count = candidateSessions.filter {
                $0.effectiveTicketURL(from: linksBySessionID[$0.id] ?? []) != nil
            }.count
            print("[IssueTracker] skipping ticketed auto-complete — openIssues empty with \(count) ticketed candidate sessions (likely partial fetch)")
        }

        for decision in result.completions {
            let name = sessionsByID[decision.sessionID]?.name ?? decision.sessionID.uuidString
            print("[IssueTracker] Session '\(name)' — \(decision.reason), marking completed")
            // A child's parent hears its PR merged or closed (crow#1831).
            if decision.reason == Self.prMergedReason || decision.reason == Self.prClosedReason,
               let onPRFinished = owner.onSessionPRFinished {
                let url = linksBySessionID[decision.sessionID]?.first(where: { $0.linkType == .pr })?.url
                onPRFinished(decision.sessionID, decision.reason == Self.prMergedReason, url.flatMap { prsByURL[$0]?.number })
            }
            appState.onCompleteSession?(decision.sessionID)
        }
    }

    /// Auto-complete review sessions whose round is over: a verdict, a
    /// self-review verdict, or a merged or closed PR. Delegates to `decideReviewCompletions` for testability.
    ///
    /// The candidate filter matches `AppState.reviewSessions` (which excludes
    /// only `.completed`/`.archived`), `collectStalePRURLs`, and
    /// `autoCompleteFinishedSessions` — deliberately, because those are the
    /// statuses that keep a session shadowing its PR. Filtering to `.active`
    /// alone (as this did before CROW-945) left a `.paused` or `.inReview`
    /// review session visible to `existingReviewSession(forPRURL:)` forever
    /// with no rule anywhere able to complete it, so the PR could never start
    /// another round.
    func autoCompleteFinishedReviews(
        openReviewPRURLs: Set<String>,
        prsByURL: [String: ViewerPR],
        reviewRequestsByPRURL: [String: ReviewRequest],
        prDataComplete: Bool,
        selfReviews: (String) -> Bool,
        viewerLogin: String
    ) {
        let activeReviews = appState.sessions.filter {
            $0.kind == .review
                && ($0.status == .active || $0.status == .paused || $0.status == .inReview)
        }
        var linksBySessionID: [UUID: [SessionLink]] = [:]
        for session in activeReviews {
            linksBySessionID[session.id] = appState.links(for: session.id)
        }

        let decisions = Self.decideReviewCompletions(
            reviewSessions: activeReviews,
            linksBySessionID: linksBySessionID,
            openReviewPRURLs: openReviewPRURLs,
            prsByURL: prsByURL,
            reviewRequestsByPRURL: reviewRequestsByPRURL,
            prDataComplete: prDataComplete,
            selfReviews: selfReviews,
            viewerLogin: viewerLogin
        )

        let sessionsByID = Dictionary(uniqueKeysWithValues: activeReviews.map { ($0.id, $0) })
        for decision in decisions {
            let name = sessionsByID[decision.sessionID]?.name ?? decision.sessionID.uuidString
            print("[IssueTracker] Review session '\(name)' — \(decision.reason), marking completed")
            appState.onCompleteSession?(decision.sessionID)
        }
    }

    // MARK: - Auto-Settle (crow#1827)

    /// Settle the open sessions that have sat idle for 7 days with nothing
    /// pending (``SessionSettlement/decideAutoSettle(_:now:)``), while the
    /// `threads.settle` trial flag is on. Runs in the same pass as
    /// auto-complete and cleanup, after both, so a session whose PR just
    /// merged completes instead. Completion and cleanup don't read settled at
    /// all.
    ///
    /// An SDK session's state is read only once crowd publishes it: before
    /// that its last run's end is unknown, and a busy session would read as
    /// idle since its creation.
    func autoSettleIdleSessions(config: AppConfig, now: Date = Date()) {
        guard ExperimentFlags.isOn(.threadsSettle, session: nil, in: config) else { return }
        let heldPrompts = owner.heldPromptSessionsProvider()
        let publishing = appState.runtimeStatusPublishing
        let candidates = appState.sessions.filter { session in
            (session.status == .active || session.status == .paused || session.status == .inReview)
                && session.settledAt == nil
                && (publishing || session.agentRuntime != .sdk)
        }
        let inputs = candidates.map {
            SessionSettlement.inputs(for: $0, appState: appState, heldPrompts: heldPrompts)
        }
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        for id in SessionSettlement.decideAutoSettle(inputs, now: now) {
            let name = byID[id]?.name ?? id.uuidString
            print("[IssueTracker] Session '\(name)' — idle for 7 days with nothing pending, settling it")
            owner.onAutoSettle?(id)
        }
    }

    // MARK: - Auto-Cleanup

    /// Protected session IDs that must never be deleted by auto-cleanup.
    /// Includes the manager session and all fixed-UUID virtual tab sessions.
    nonisolated static let protectedSessionIDs: Set<UUID> = [
        AppState.managerSessionID,
        AppState.ticketBoardSessionID,
        AppState.reviewBoardSessionID,
        AppState.scorecardSessionID,
    ]

    /// Pure decision function: returns session IDs eligible for auto-cleanup.
    /// A session is eligible when its status is `.completed` or `.archived`,
    /// its `updatedAt` is older than the retention cutoff, and its ID is not
    /// in the protected set. Being settled (crow#1827) is not a status, so a
    /// settled session that is still active, paused or in review is never
    /// eligible, however long ago it was settled.
    nonisolated static func sessionsEligibleForCleanup(
        sessions: [Session],
        retentionHours: Int,
        now: Date = Date()
    ) -> [UUID] {
        let cutoff = now.addingTimeInterval(-Double(retentionHours) * 3600)
        return sessions.compactMap { session in
            guard !protectedSessionIDs.contains(session.id) else { return nil }
            guard !session.isManager else { return nil }
            guard !session.locked else { return nil }
            guard session.status == .completed || session.status == .archived else { return nil }
            guard session.updatedAt < cutoff else { return nil }
            return session.id
        }
    }

    /// Delete completed/archived sessions that have exceeded their retention
    /// window. Errors are logged per-session by the `onDeleteSession` callback
    /// and do not abort subsequent deletions.
    func autoCleanupExpiredSessions(config: AppConfig) async {
        guard config.cleanup.enabled else { return }

        let eligible = Self.sessionsEligibleForCleanup(
            sessions: appState.sessions,
            retentionHours: config.cleanup.retentionHours
        )
        guard !eligible.isEmpty else { return }

        let sessionsByID = Dictionary(uniqueKeysWithValues: appState.sessions.map { ($0.id, $0) })
        for sessionID in eligible {
            let name = sessionsByID[sessionID]?.name ?? sessionID.uuidString
            print("[IssueTracker] Auto-cleanup: deleting session '\(name)' (retention: \(config.cleanup.retentionHours)h)")
            await owner.onDeleteSession?(sessionID)
        }
    }
}

// MARK: - IssueTracker compatibility surface (CROW-1094)
//
// Preserves the `IssueTracker.<symbol>` spelling that existing tests and
// cross-module callers (`ReviewsPayload`, `SessionService`) already use, so the
// extraction is API- and behavior-preserving. All logic lives on
// `SessionCompletionController`; these forward to it.
extension IssueTracker {
    typealias CompletionDecision = SessionCompletionController.CompletionDecision
    public typealias ReviewKickoffAction = SessionCompletionController.ReviewKickoffAction

    nonisolated public static func reviewKickoffAction(
        reviewSessionID: UUID?,
        headRefOid: String?,
        linkedSession: Session?,
        existingByPRSessionID: UUID?
    ) -> ReviewKickoffAction {
        SessionCompletionController.reviewKickoffAction(
            reviewSessionID: reviewSessionID,
            headRefOid: headRefOid,
            linkedSession: linkedSession,
            existingByPRSessionID: existingByPRSessionID)
    }

    nonisolated static func decideSessionCompletions(
        candidateSessions: [Session],
        linksBySessionID: [UUID: [SessionLink]],
        openIssueURLs: Set<String>,
        closedIssueURLs: Set<String>,
        prsByURL: [String: ViewerPR],
        prDataComplete: Bool,
        childrenByParentID: [UUID: [Session]] = [:]
    ) -> SessionCompletionController.CompletionResult {
        SessionCompletionController.decideSessionCompletions(
            candidateSessions: candidateSessions,
            linksBySessionID: linksBySessionID,
            openIssueURLs: openIssueURLs,
            closedIssueURLs: closedIssueURLs,
            prsByURL: prsByURL,
            prDataComplete: prDataComplete,
            childrenByParentID: childrenByParentID)
    }

    nonisolated static func decideReviewCompletions(
        reviewSessions: [Session],
        linksBySessionID: [UUID: [SessionLink]],
        openReviewPRURLs: Set<String>,
        prsByURL: [String: ViewerPR],
        reviewRequestsByPRURL: [String: ReviewRequest],
        prDataComplete: Bool,
        selfReviews: (String) -> Bool = { _ in false },
        viewerLogin: String = ""
    ) -> [CompletionDecision] {
        SessionCompletionController.decideReviewCompletions(
            reviewSessions: reviewSessions,
            linksBySessionID: linksBySessionID,
            openReviewPRURLs: openReviewPRURLs,
            prsByURL: prsByURL,
            reviewRequestsByPRURL: reviewRequestsByPRURL,
            prDataComplete: prDataComplete,
            selfReviews: selfReviews,
            viewerLogin: viewerLogin)
    }

    nonisolated static func sessionsEligibleForCleanup(
        sessions: [Session],
        retentionHours: Int,
        now: Date = Date()
    ) -> [UUID] {
        SessionCompletionController.sessionsEligibleForCleanup(
            sessions: sessions, retentionHours: retentionHours, now: now)
    }
}
