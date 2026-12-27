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
/// `origin` decides which tags exist: a tag that is only in the clone is not a
/// release, and one that was moved counts where `origin` has it.
public struct ReleasePlanner: Sendable {
    public struct IO: Sendable {
        /// The path of a local clone of `owner/name`; nil when there is none.
        public var clone: @Sendable (_ repo: String) async -> String?
        /// `git` in a clone: stdout, or a ``ReleaseError``.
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
    /// Commits asked about in one GraphQL query.
    static let batch = 50

    let io: IO

    public init(io: IO) {
        self.io = io
    }

    /// - Parameters:
    ///   - version: a version being planned. Refused when `origin` has its tag.
    ///   - commit: a SHA, a tag or a branch of `origin`; nil: its default
    ///     branch.
    ///   - since: the same, where the range starts; nil: the last tag that
    ///     matches `pattern`.
    ///   - fallbackSince: the start to use when no tag matches.
    public func scope(
        repo: String, version: String? = nil, commit: String? = nil, since: String? = nil,
        pattern: String = "v[0-9]*", fallbackSince: String? = nil
    ) async throws -> ReleaseScope {
        guard let clone = await io.clone(repo) else {
            throw ReleaseError("no clone of \(repo) in any workspace folder: clone it into one first")
        }
        // The tags before the fetch, so every tag listed is in the clone.
        let origin = try Origin(try await io.git(clone, ["ls-remote", "--symref", "origin", "HEAD", "refs/tags/*"]))
        if let version, let tagged = origin.tags[version] {
            throw ReleaseError(
                "\(repo) already has the tag \(version), at \(tagged.prefix(12)). A version is tagged once: plan the next one")
        }
        do {
            _ = try await io.git(clone, ["fetch", "--quiet", "origin"])
        } catch let error as ReleaseError where error.description.contains("lock") {
            // Another session is fetching the same clone and holds a ref lock.
            _ = try await io.git(clone, ["fetch", "--quiet", "origin"])
        }

        var warnings: [String] = []
        guard let target = commit ?? origin.defaultBranch else {
            throw ReleaseError("origin of \(repo) names no default branch: pass the commit to release")
        }
        let head = try await resolve(target, in: clone, origin: origin, what: "commit")
        let containing = try await io.git(
            clone, ["for-each-ref", "--contains", head, "--format=%(refname)", "refs/remotes/origin"])
            .split(separator: "\n").map(String.init)
        guard !containing.isEmpty else {
            throw ReleaseError("\(head.prefix(12)) isn't on any branch of origin: push it first")
        }
        if let main = origin.defaultBranch, !containing.contains("refs/remotes/origin/\(main)") {
            warnings.append("\(head.prefix(12)) isn't on \(main), the default branch")
        }

        let start = try await self.start(
            since, before: head, in: clone, origin: origin, pattern: pattern, fallback: fallbackSince)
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
        if commits.isEmpty { warnings.append("nothing changed since \(start.name)") }
        return ReleaseScope(
            repo: repo, commit: head, since: start.name, sinceCommit: start.commit,
            changes: Self.changes(commits, pullRequests: try await pullRequests(commits, repo: repo)),
            warnings: warnings)
    }

    // MARK: - git

    struct Commit: Equatable, Sendable {
        var sha: String
        var subject: String
    }

    /// What `ls-remote --symref origin HEAD refs/tags/*` lists.
    struct Origin: Equatable {
        var defaultBranch: String?
        /// The commit of each tag: an annotated tag's own, not the tag object.
        var tags: [String: String] = [:]

        init(_ text: String) throws {
            let tagPrefix = "refs/tags/", headPrefix = "ref: refs/heads/", peeled = "^{}"
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "\t").map(String.init)
                guard parts.count == 2 else { continue }
                if parts[1] == "HEAD", parts[0].hasPrefix(headPrefix) {
                    defaultBranch = String(parts[0].dropFirst(headPrefix.count))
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

    /// A tag of `origin`, a SHA, or a branch of `origin`: never a local
    /// branch, which can be behind.
    private func resolve(_ text: String, in clone: String, origin: Origin, what: String) async throws -> String {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSHA = (7...40).contains(name.count) && name.allSatisfy { $0.isASCII && $0.isHexDigit }
        var candidates: [String] = []
        if let tagged = origin.tags[name] { candidates.append(tagged) }
        if isSHA { candidates.append(name.lowercased()) }
        let branch = name.hasPrefix("origin/") ? String(name.dropFirst("origin/".count)) : name
        if !branch.isEmpty, branch.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-/+".contains($0)) }) {
            candidates.append("refs/remotes/origin/\(branch)")
        }
        for candidate in candidates {
            if let sha = try? await io.git(clone, ["rev-parse", "--verify", "--quiet", "\(candidate)^{commit}"])
                .trimmingCharacters(in: .whitespacesAndNewlines), sha.count >= 40 {
                return sha
            }
        }
        throw ReleaseError("\(what) '\(text)' isn't a commit, a tag or a branch of origin")
    }

    private func start(
        _ since: String?, before head: String, in clone: String, origin: Origin, pattern: String, fallback: String?
    ) async throws -> (name: String, commit: String) {
        if let since { return (since, try await resolve(since, in: clone, origin: origin, what: "since")) }
        // A tag only in the clone was never released: look past it.
        var excluded: [String] = []
        while excluded.count <= 100 {
            let args = ["describe", "--tags", "--abbrev=0", "--match", pattern]
                + excluded.flatMap { ["--exclude", $0] } + [head]
            guard let tag = try? await io.git(clone, args).trimmingCharacters(in: .whitespacesAndNewlines),
                  !tag.isEmpty else { break }
            if origin.tags[tag] != nil {
                return (tag, try await resolve(tag, in: clone, origin: origin, what: "tag"))
            }
            excluded.append(tag)
        }
        if let fallback { return (fallback, try await resolve(fallback, in: clone, origin: origin, what: "since")) }
        throw ReleaseError(
            "no tag of origin that looks like \(pattern) comes before \(head.prefix(12)): "
                + "pass --since with the commit or tag of the last release")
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
    /// The real `git` and `gh`, each stopped after `limit`.
    ///
    /// - Parameter workspaceFolders: the folders to look for clones in, read
    ///   on each call so a workspace added later counts.
    public static func live(
        workspaceFolders: @escaping @Sendable () -> [String], limit: Duration = .seconds(60)
    ) -> Self {
        @Sendable func run(_ args: [String], cwd: String?) async throws -> String {
            let run = await StartWorkTimeLimit.run(limit) {
                await StartWorkProcess.run(
                    args, env: ["GIT_TERMINAL_PROMPT": "0", "GH_PROMPT_DISABLED": "1"], cwd: cwd, killOnCancel: true)
            }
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
            git: { clone, args in try await run(["git", "-C", clone] + args, cwd: nil) },
            gh: { args in try await run(["gh"] + args, cwd: NSTemporaryDirectory()) })
    }

    /// `github.com`, or an SSH alias of it (`github-work`, `github.com-work`).
    private static func isGitHub(_ host: String) -> Bool {
        host == "github.com" || host.hasSuffix(".github.com") || host.hasPrefix("github.com-")
            || (host.contains("github") && !host.contains("."))
    }
}
