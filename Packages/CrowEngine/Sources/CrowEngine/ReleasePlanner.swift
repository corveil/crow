import CrowCore
import Foundation

/// What a release of a repo would ship: the commit, where the range starts,
/// and every change in between.
public struct ReleaseScope: Equatable, Sendable {
    public var repo: String
    public var commit: String
    /// The tag (or what `since` named) the range starts at, and its commit.
    public var since: String
    public var sinceCommit: String
    /// Oldest first.
    public var changes: [ReleaseChange]
    public var warnings: [String]
}

/// Works out a ``ReleaseScope`` from the repo's local clone and GitHub
/// (crow#2015). It reads, and fetches `origin` into the clone. It never
/// creates or pushes a tag.
///
/// `origin` decides which tags and branches exist, as `ls-remote` lists them. A
/// tag that is only in the clone is not a release, one that was moved counts
/// where `origin` has it, and a branch deleted on `origin` is gone, although a
/// fetch that doesn't prune leaves its `refs/remotes/origin/…` in the clone.
public struct ReleasePlanner: Sendable {
    /// Where a range starts: what it was called, and its commit.
    public struct Start: Equatable, Sendable {
        public var name: String
        public var commit: String

        public init(name: String, commit: String) {
            self.name = name
            self.commit = commit
        }
    }

    public struct IO: Sendable {
        /// The path of a local clone of `owner/name`; nil when there is none.
        public var clone: @Sendable (_ repo: String) async -> String?
        /// `git` in a clone: stdout, or a ``ReleaseError``. A `fetch` is
        /// stopped when its task is cancelled: the fetch gate limits it.
        public var git: @Sendable (_ clone: String, _ args: [String]) async throws -> String
        /// `gh`: stdout, or a ``ReleaseError``.
        public var gh: @Sendable (_ args: [String]) async throws -> String

        public init(
            clone: @escaping @Sendable (String) async -> String?,
            git: @escaping @Sendable (String, [String]) async throws -> String,
            gh: @escaping @Sendable ([String]) async throws -> String
        ) {
            self.clone = clone
            self.git = git
            self.gh = gh
        }
    }

    /// More commits than this in a range is a wrong start, not a release.
    static let maxCommits = 1_000
    /// The tags compared for the nearest one: as many as `git describe` does.
    static let maxTags = 10
    /// Commits asked about in one GraphQL query.
    static let batch = 50

    let io: IO
    let fetchGate: ChildSpawnFetchGate

    /// - Parameter fetchGate: the queue `crowd`'s other fetches of a clone
    ///   wait in.
    public init(io: IO, fetchGate: ChildSpawnFetchGate = .shared) {
        self.io = io
        self.fetchGate = fetchGate
    }

    /// - Parameters:
    ///   - version: a version being planned. Refused when `origin` has its tag.
    ///   - commit: a SHA, a tag or a branch of `origin`; nil: its default
    ///     branch.
    ///   - since: the same, where the range starts; nil: the last tag that
    ///     matches `pattern`.
    ///   - keeping: a start someone chose earlier, used unless `since` names
    ///     another. Its commit counts: a branch it was named by may have moved.
    public func scope(
        repo: String, version: String? = nil, commit: String? = nil, since: String? = nil,
        pattern: String = "v[0-9]*", keeping: Start? = nil
    ) async throws -> ReleaseScope {
        guard let clone = await io.clone(repo) else {
            throw ReleaseError("no clone of \(repo) in any workspace folder: clone it into one first")
        }
        // Listed before the fetch, so what is listed is in the clone.
        let origin = try Origin(try await io.git(clone, ["ls-remote", "--symref", "origin", "HEAD", "refs/heads/*", "refs/tags/*"]))
        if let version, let tagged = origin.tags[version] {
            throw ReleaseError(
                "\(repo) already has the tag \(version), at \(tagged.prefix(12)). A version is tagged once: plan the next one")
        }
        try await fetch(clone)

        var warnings: [String] = []
        let head: String
        if let commit {
            head = try await resolve(commit, in: clone, origin: origin, what: "commit", warnings: &warnings)
        } else {
            // The branch's tip itself: a tag can have the branch's name.
            guard let main = origin.defaultBranch, let tip = origin.branches[main] else {
                throw ReleaseError("origin of \(repo) names no default branch: pass the commit to release")
            }
            guard let sha = await self.commit(tip, in: clone) else {
                throw ReleaseError(
                    "\(main) of origin is at \(tip.prefix(12)), which the fetch didn't bring into \(clone): "
                        + "try again, or check that the clone fetches \(main)")
            }
            head = sha
        }
        if let main = origin.defaultBranch, let tip = origin.branches[main], await isAncestor(head, of: tip, in: clone) {
            // On the default branch.
        } else {
            guard try await isOnABranch(head, in: clone, origin: origin) else {
                throw ReleaseError("\(head.prefix(12)) isn't on any branch of origin: push it first")
            }
            if let main = origin.defaultBranch {
                warnings.append("\(head.prefix(12)) isn't on \(main), the default branch")
            }
        }

        let start: Start
        if let since {
            start = Start(name: since, commit: try await resolve(
                since, in: clone, origin: origin, what: "since", warnings: &warnings))
        } else if let keeping {
            start = keeping
        } else {
            start = try await lastTag(before: head, in: clone, origin: origin, pattern: pattern)
        }
        guard await isAncestor(start.commit, of: head, in: clone) else {
            throw ReleaseError("\(start.name) isn't an ancestor of \(head.prefix(12)), so the changes between them would be wrong")
        }
        let log = try await io.git(
            clone, ["log", "--first-parent", "--reverse", "--format=%H%x09%s", "\(start.commit)..\(head)"])
        let commits = log.split(separator: "\n").compactMap { line -> Commit? in
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 ? Commit(sha: String(parts[0]), subject: String(parts[1])) : nil
        }
        guard commits.count <= Self.maxCommits else {
            throw ReleaseError(
                "\(commits.count) commits since \(start.name) is too many for one release: pass a later start with --since")
        }
        if commits.isEmpty { warnings.append("nothing changed since \(start.name): pass --since to start at an earlier tag") }
        return ReleaseScope(
            repo: repo, commit: head, since: start.name, sinceCommit: start.commit,
            changes: Self.changes(commits, pullRequests: try await pullRequests(commits, repo: repo)),
            warnings: warnings)
    }

    // MARK: - Before a push (crow#2018)

    /// The clone to push from, once `origin` lacks the tag and has `commit` on
    /// a branch.
    struct Tagging: Equatable, Sendable {
        var clone: String
        /// Where `origin` has the tag; nil when it doesn't.
        var tag: String?
        /// Not looked at when the tag is there.
        var onABranch: Bool
    }

    func tagging(_ id: ReleaseID, commit: String) async throws -> Tagging {
        let (clone, origin) = try await tags(id, "refs/heads/*")
        if let tag = origin.tags[id.version] { return Tagging(clone: clone, tag: tag, onABranch: false) }
        // The branch may have gone on since the plan.
        try await fetch(clone)
        return Tagging(clone: clone, tag: nil, onABranch: try await isOnABranch(commit, in: clone, origin: origin))
    }

    /// The commit `origin` has the tag at; nil when it has no such tag.
    func tagOnOrigin(_ id: ReleaseID) async throws -> String? { try await tags(id).origin.tags[id.version] }

    private func tags(_ id: ReleaseID, _ more: String...) async throws -> (clone: String, origin: Origin) {
        guard let clone = await io.clone(id.repo) else {
            throw ReleaseError("no clone of \(id.repo) in any workspace folder")
        }
        let ref = "refs/tags/\(id.version)"
        return (clone, try Origin(try await io.git(clone, ["ls-remote", "origin", ref, ref + "^{}"] + more)))
    }

    // MARK: - git

    /// In the queue `crowd`'s other fetches of this clone wait in: two that
    /// overlap can fail on a ref lock (``ChildSpawnFetchGate``).
    private func fetch(_ clone: String) async throws {
        let git = io.git
        let result = await fetchGate.fetch(["fetch", "origin"], in: clone) { args, clone in
            do {
                return .success(try await git(clone, args))
            } catch {
                return .failure(StartWorkIOError(error.localizedDescription))
            }
        }
        if case .failure(let error) = result {
            throw ReleaseError("git fetch origin failed in \(clone): \(error.description)")
        }
    }

    struct Commit: Equatable, Sendable {
        var sha: String
        var subject: String
    }

    /// What `ls-remote --symref origin HEAD refs/heads/* refs/tags/*` lists.
    struct Origin: Equatable {
        var defaultBranch: String?
        /// The tip of each branch.
        var branches: [String: String] = [:]
        /// The commit of each tag: an annotated tag's own, not the tag object.
        var tags: [String: String] = [:]

        init(_ text: String) throws {
            let tagPrefix = "refs/tags/", branchPrefix = "refs/heads/", headPrefix = "ref: refs/heads/", peeled = "^{}"
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "\t").map(String.init)
                guard parts.count == 2 else { continue }
                if parts[1] == "HEAD", parts[0].hasPrefix(headPrefix) {
                    defaultBranch = String(parts[0].dropFirst(headPrefix.count))
                } else if parts[1].hasPrefix(branchPrefix) {
                    branches[String(parts[1].dropFirst(branchPrefix.count))] = parts[0]
                } else if parts[1].hasPrefix(tagPrefix) {
                    let name = String(parts[1].dropFirst(tagPrefix.count))
                    if name.hasSuffix(peeled) {
                        tags[String(name.dropLast(peeled.count))] = parts[0]
                    } else if tags[name] == nil {
                        tags[name] = parts[0]
                    }
                }
            }
        }
    }

    /// What someone typed: a full SHA, a tag of `origin`, a shorter SHA, or a
    /// branch of `origin`. Never a local branch, which can be behind, or one
    /// `origin` no longer has. A tag wins over a branch of the same name, as in
    /// git, and that is a warning.
    private func resolve(
        _ text: String, in clone: String, origin: Origin, what: String, warnings: inout [String]
    ) async throws -> String {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSHA = (7...40).contains(name.count) && name.allSatisfy { $0.isASCII && $0.isHexDigit }
        if isSHA, name.count == 40, let sha = await commit(name.lowercased(), in: clone) { return sha }
        if let tagged = origin.tags[name] {
            guard let sha = await commit(tagged, in: clone) else {
                throw ReleaseError("the tag \(name) of origin is at \(tagged.prefix(12)), which isn't a commit in \(clone)")
            }
            if let tip = origin.branches[name], tip != sha {
                warnings.append(
                    "\(name) is a tag and a branch of origin, and --\(what) took the tag: write origin/\(name) for the branch")
            }
            return sha
        }
        if isSHA, let sha = await commit(name.lowercased(), in: clone) { return sha }
        let branch = name.hasPrefix("origin/") ? String(name.dropFirst("origin/".count)) : name
        if let tip = origin.branches[branch], let sha = await commit(tip, in: clone) { return sha }
        throw ReleaseError("\(what) '\(text)' isn't a commit, a tag or a branch of origin")
    }

    /// The full SHA of the commit `sha` names in the clone; nil when it has none.
    private func commit(_ sha: String, in clone: String) async -> String? {
        let found = try? await io.git(clone, ["rev-parse", "--verify", "--quiet", "\(sha)^{commit}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return found.flatMap { $0.count >= 40 ? $0 : nil }
    }

    /// The nearest tag of `origin` at or before `head` that matches `pattern`:
    /// the one with the fewest commits after it, as `git describe` has it.
    ///
    /// Not `git describe` itself: it goes by the clone's tags, and a fetch
    /// neither moves a tag the clone has nor, with `--no-tags`, adds one. It
    /// would pass over the right tag and take an older one without a word.
    private func lastTag(
        before head: String, in clone: String, origin: Origin, pattern: String
    ) async throws -> Start {
        var names: [String: String] = [:]
        for (name, commit) in origin.tags where fnmatch(pattern, name, 0) == 0 {
            // Two on one commit start the same range: `v1.0`, not `v1.0-rc.1`.
            if let other = names[commit], (other.count, other) <= (name.count, name) { continue }
            names[commit] = name
        }
        // Newest first, and no commit before one that builds on it. So the
        // nearest is the first, unless a side branch with a tag was merged.
        let tagged = names.isEmpty ? [] : try await io.git(clone, ["rev-list", "--date-order", head])
            .split(separator: "\n").lazy.map(String.init).filter { names[$0] != nil }.prefix(Self.maxTags)
        var nearest: (start: Start, distance: Int)?
        for commit in tagged {
            let count = try await io.git(clone, ["rev-list", "--count", "\(commit)..\(head)"])
            guard let name = names[commit], let distance = Int(count.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw ReleaseError("git can't count the commits after \(commit.prefix(12))")
            }
            if nearest.map({ distance < $0.distance }) ?? true {
                nearest = (Start(name: name, commit: commit), distance)
            }
        }
        guard let nearest else {
            throw ReleaseError(
                "no tag of origin that looks like \(pattern) comes before \(head.prefix(12)): "
                    + "pass --since with the commit or tag of the last release")
        }
        return nearest.start
    }

    /// Whether a branch `origin` has now holds `commit`. A tip that isn't in
    /// the clone, moved since it was listed, is passed over.
    private func isOnABranch(_ commit: String, in clone: String, origin: Origin) async throws -> Bool {
        let tips = Set(origin.branches.values).sorted()
        guard !tips.isEmpty else { return false }
        return try await io.git(
            clone, ["rev-list", "--max-count=1", "--ignore-missing", commit, "--not"] + tips)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isAncestor(_ ancestor: String, of head: String, in clone: String) async -> Bool {
        (try? await io.git(clone, ["merge-base", "--is-ancestor", ancestor, head])) != nil
    }

    // MARK: - GitHub

    struct PullRequest: Equatable, Sendable {
        var number: Int
        var title: String
        var url: String
        var author: String?
        var mergedAt: Date?
        var mergeCommit: String?
    }

    static func query(_ commits: [Commit], repo: String) -> String {
        let parts = repo.split(separator: "/")
        let fields = commits.enumerated().map { index, commit in
            "c\(index):object(oid:\"\(commit.sha)\"){...on Commit{associatedPullRequests(first:10){nodes{"
                + "number title url state mergedAt mergeCommit{oid} author{login} baseRepository{nameWithOwner}}}}}"
        }
        return "query{repository(owner:\"\(parts[0])\",name:\"\(parts[1])\"){nameWithOwner \(fields.joined(separator: " "))}}"
    }

    /// The merged pull requests of the repo that each commit belongs to, as
    /// GitHub knows them. All or nothing: a plan with a change missing or
    /// unnamed is worse than none.
    private func pullRequests(_ commits: [Commit], repo: String) async throws -> [String: [PullRequest]] {
        var found: [String: [PullRequest]] = [:]
        for from in stride(from: 0, to: commits.count, by: Self.batch) {
            let part = Array(commits[from..<min(from + Self.batch, commits.count)])
            let text = try await io.gh(["api", "graphql", "-f", "query=\(Self.query(part, repo: repo))"])
            found.merge(try Self.parse(text, commits: part)) { first, _ in first }
        }
        return found
    }

    static func parse(_ text: String, commits: [Commit]) throws -> [String: [PullRequest]] {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let repository = (json["data"] as? [String: Any])?["repository"] as? [String: Any] else {
            throw ReleaseError("GitHub's answer about the pull requests can't be read")
        }
        let own = (repository["nameWithOwner"] as? String)?.lowercased()
        var found: [String: [PullRequest]] = [:]
        for (index, commit) in commits.enumerated() {
            guard let nodes = ((repository["c\(index)"] as? [String: Any])?["associatedPullRequests"]
                as? [String: Any])?["nodes"] as? [[String: Any]] else {
                throw ReleaseError("GitHub doesn't know the commit \(commit.sha.prefix(12))")
            }
            found[commit.sha] = nodes.compactMap { node in
                guard node["state"] as? String == "MERGED",
                      ((node["baseRepository"] as? [String: Any])?["nameWithOwner"] as? String)?.lowercased() == own,
                      let number = node["number"] as? Int, let title = node["title"] as? String,
                      let url = node["url"] as? String else { return nil }
                return PullRequest(
                    number: number, title: title, url: url,
                    author: (node["author"] as? [String: Any])?["login"] as? String,
                    mergedAt: (node["mergedAt"] as? String).flatMap(SharedISO8601.plain.date(from:)),
                    mergeCommit: (node["mergeCommit"] as? [String: Any])?["oid"] as? String)
            }
        }
        return found
    }

    /// One change per pull request and one per direct commit, oldest first.
    ///
    /// A commit can belong to several pull requests, such as one into a
    /// feature branch and the one that took that branch to `main`. The one
    /// whose merge made this commit wins, then one whose merge is in the
    /// range: a rebased pull request's earlier commits aren't its merge commit.
    static func changes(_ commits: [Commit], pullRequests: [String: [PullRequest]]) -> [ReleaseChange] {
        let range = Set(commits.map(\.sha))
        var changes: [ReleaseChange] = []
        var places: [Int: Int] = [:]
        for commit in commits {
            let candidates = pullRequests[commit.sha] ?? []
            let pr = candidates.first { $0.mergeCommit == commit.sha }
                ?? candidates.first { $0.mergeCommit.map(range.contains) == true }
                ?? candidates.first
            guard let pr else {
                changes.append(ReleaseChange(pr: nil, title: commit.subject, commits: [commit.sha]))
                continue
            }
            if let place = places[pr.number] {
                changes[place].commits.append(commit.sha)
            } else {
                places[pr.number] = changes.count
                changes.append(ReleaseChange(
                    pr: pr.number, title: pr.title, url: pr.url, author: pr.author, mergedAt: pr.mergedAt,
                    commits: [commit.sha]))
            }
        }
        return changes
    }
}

// MARK: - Live

extension ReleasePlanner.IO {
    /// The real `git` and `gh`, each stopped after `limit`, but for a fetch:
    /// the fetch gate has its own limit, and says how to get past it.
    ///
    /// - Parameter workspaceFolders: the folders to look for clones in, read
    ///   on each call so a workspace added later counts.
    public static func live(
        workspaceFolders: @escaping @Sendable () -> [String], limit: Duration = .seconds(60)
    ) -> Self {
        @Sendable func run(_ args: [String], cwd: String?, limited: Bool = true) async throws -> String {
            @Sendable func start() async -> StartWorkSetupRun {
                await StartWorkProcess.run(
                    args, env: ["GIT_TERMINAL_PROMPT": "0", "GH_PROMPT_DISABLED": "1"], cwd: cwd, killOnCancel: true)
            }
            let run = limited ? await StartWorkTimeLimit.run(limit, start) : await start()
            let command = args.first ?? ""
            guard let run else {
                throw ReleaseError("\(command) didn't answer within \(limit.components.seconds)s")
            }
            guard run.exitCode == 0 else {
                throw ReleaseError("\(command) exited \(run.exitCode): \(StartWorkRepoCloner.safeError(run.stderr))")
            }
            return run.stdout
        }
        return Self(
            clone: { repo in
                let clones = workspaceFolders().flatMap { StartWorkCloneScan.scan($0) }
                    .filter { $0.isUsable && $0.remote?.slug == repo && $0.remote.map { isGitHub($0.host) } == true }
                return StartWorkPlacement.preferringFolder(clones).first?.path
            },
            git: { clone, args in
                try await run(["git", "-C", clone] + args, cwd: nil, limited: args.first != "fetch")
            },
            gh: { args in try await run(["gh"] + args, cwd: NSTemporaryDirectory()) })
    }

    /// Whether `remote` is `owner/name` on GitHub.
    static func isGitHubRepo(_ remote: StartWorkRemote?, _ repo: String) -> Bool {
        remote.map { $0.slug == repo && isGitHub($0.host) } ?? false
    }

    /// `github.com`, or an SSH alias of it (`github-work`, `github.com-work`).
    private static func isGitHub(_ host: String) -> Bool {
        host == "github.com" || host.hasSuffix(".github.com") || host.hasPrefix("github.com-")
            || (host.contains("github") && !host.contains("."))
    }
}
