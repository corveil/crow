import Foundation

/// What Crow saw of a release after it was planned (crow#2016): the tag, the
/// run it started, and what is live. Crow only looks. It never tags, re-runs
/// or cancels.
public struct ReleaseWatch: Codable, Equatable, Sendable {
    /// Where the release is. A new case must raise ``ReleaseRecord/currentSchema``:
    /// an older `crowd` can't read one it doesn't know.
    public enum State: String, Codable, Sendable, CaseIterable {
        /// The tag isn't on GitHub yet.
        case planned
        /// The tag is on GitHub, at a commit other than the planned one: not
        /// this release.
        case taggedElsewhere = "tagged_elsewhere"
        /// Tagged as planned; what the tag starts hasn't shown up yet.
        case tagged
        /// The run is under way, and the deploy (or publish) isn't done.
        case running
        /// Something failed before the deploy job ran: production is unchanged.
        case failedBeforeDeploy = "failed_before_deploy"
        case deployFailed = "deploy_failed"
        case live
        case liveWithFailedCheck = "live_with_failed_check"
        /// For a repo with no deploy: the GitHub release has its files.
        case published
        case publishedWithFailedCheck = "published_with_failed_check"
        case publishFailed = "publish_failed"
        /// The tag starts nothing, and the recipe has no check for what is live.
        case nothingToDeploy = "nothing_to_deploy"
        /// See ``Reason``. Never a failure by itself.
        case cantTell = "cant_tell"
    }

    /// Why Crow can't tell yet. A new case must raise the schema too.
    public enum Reason: String, Codable, Sendable, CaseIterable {
        case githubUnreachable = "github_unreachable"
        case noRecipe = "no_recipe"
        case runNotStarted = "run_not_started"
        case runOverdue = "run_overdue"
        /// The run has no job by the name the recipe gives the deploy.
        case noDeployJob = "no_deploy_job"
        /// The run skipped the deploy job although nothing failed.
        case deploySkipped = "deploy_skipped"
        /// The deploy passed, and the recipe has no way to tell what is live.
        case noLiveCheck = "no_live_check"
        /// The operator hasn't allowed Crow to read the version URL.
        case urlNotAllowed = "url_not_allowed"
        /// A live check doesn't show this version, or couldn't be read.
        case notSeenLive = "not_seen_live"
        /// Nothing failed, but the GitHub release or some of its files are missing.
        case notPublished = "not_published"
    }

    /// The tag as last seen on GitHub.
    public struct Tag: Codable, Equatable, Sendable {
        public var commit: String
        /// When Crow first saw it at this commit.
        public var seenAt: Date

        public init(commit: String, seenAt: Date) {
            self.commit = commit
            self.seenAt = seenAt
        }

        enum CodingKeys: String, CodingKey { case commit, seenAt = "seen_at" }
    }

    /// A job that ended red, other than the deploy.
    public struct RedJob: Codable, Equatable, Sendable {
        public var workflow: String
        public var job: String
        public var conclusion: String
        public var url: String?
        /// Why the recipe expects it to be red; nil when it doesn't. An
        /// expected one never changes the outcome.
        public var known: String?

        public init(workflow: String, job: String, conclusion: String, url: String?, known: String?) {
            self.workflow = workflow
            self.job = job
            self.conclusion = conclusion
            self.url = url
            self.known = known
        }
    }

    /// One change of state.
    public struct Change: Codable, Equatable, Sendable {
        public var at: Date
        public var state: State
        public var reason: Reason?
        public var detail: String

        public init(at: Date, state: State, reason: Reason?, detail: String) {
            self.at = at
            self.state = state
            self.reason = reason
            self.detail = detail
        }
    }

    public private(set) var state: State
    public private(set) var reason: Reason?
    /// When it got into this state.
    public private(set) var since: Date
    /// What Crow saw, in a sentence or two.
    public private(set) var detail: String
    /// Every change of state, oldest first.
    public private(set) var history: [Change]

    public var tag: Tag?
    public var redJobs: [RedJob]
    /// What production answered when it wasn't this version, in words
    /// (crow#2017); nil when nothing could be read.
    public var serving: String?
    /// The version of the recipe it was last judged by: the repo's newest one,
    /// which can be newer than the plan's.
    public var recipeVersion: Int?
    /// Why the last looks failed, while they do.
    public var problem: String?
    /// Crow stopped looking: nothing is left to follow, or it waited long
    /// enough. Not set while `crowd` was only off.
    public var ended: Bool
    /// When someone last asked Crow to follow it again.
    public var resumedAt: Date?

    public init(at now: Date, state: State, reason: Reason? = nil, detail: String) {
        self.state = state
        self.reason = reason
        since = now
        self.detail = detail
        history = [Change(at: now, state: state, reason: reason, detail: detail)]
        redJobs = []
        ended = false
    }

    /// Takes a new state. The history gets a line only when the state or its
    /// reason changed, not for new words about the same one.
    public mutating func move(to state: State, reason: Reason? = nil, detail: String, at now: Date) {
        self.detail = detail
        guard state != self.state || reason != self.reason else { return }
        self.state = state
        self.reason = reason
        since = now
        history.append(Change(at: now, state: state, reason: reason, detail: detail))
    }

    enum CodingKeys: String, CodingKey {
        case state, reason, since, detail, history, tag, redJobs = "red_jobs", serving, recipeVersion = "recipe_version"
        case problem, ended, resumedAt = "resumed_at"
    }
}

/// A read-only check a release needs, in words (crow#2016). Crow keeps the
/// list and runs none of it: a check in the recipe is run because it is there,
/// and any other by the session's agent.
public struct ReleaseRead: Codable, Equatable, Sendable {
    /// `r1`, `r2`, … in this release.
    public var id: String
    public var check: String
    public var fromRecipe: Bool
    /// It wasn't in the plan, so one approval of the plan's reads wouldn't
    /// have covered it.
    public var addedAfterPlan: Bool
    public var at: Date
    public var session: String?

    public init(id: String, check: String, fromRecipe: Bool, addedAfterPlan: Bool, at: Date, session: String? = nil) {
        self.id = id
        self.check = check
        self.fromRecipe = fromRecipe
        self.addedAfterPlan = addedAfterPlan
        self.at = at
        self.session = session
    }

    enum CodingKeys: String, CodingKey {
        case id, check, fromRecipe = "from_recipe", addedAfterPlan = "added_after_plan", at, session
    }
}

extension ReleaseRecord {
    /// Adds the checks the list doesn't have. A plan takes in everything known
    /// by then, so those added late count as planned from then on.
    public mutating func addReads(
        _ checks: [String], fromRecipe: Bool, planned: Bool, at now: Date, session: String? = nil
    ) {
        var list = reads ?? []
        if planned { for index in list.indices { list[index].addedAfterPlan = false } }
        for check in checks where !list.contains(where: { $0.check == check }) {
            list.append(ReleaseRead(
                id: "r\(list.count + 1)", check: check, fromRecipe: fromRecipe, addedAfterPlan: !planned, at: now,
                session: session))
        }
        reads = list
    }
}
