import CrowCore
import Foundation

/// A main clone a workspace folder leads to: `{devRoot}/{workspace}/{name}`
/// itself, with a `.git` directory; or the main clone of the linked
/// worktrees in that folder (each with a `.git` file), wherever it sits
/// (crow#1861).
public struct StartWorkClone: Equatable, Sendable {
    /// How the workspace folder leads to the clone.
    public enum Found: Equatable, Sendable {
        /// The clone sits in the workspace folder.
        case inFolder
        /// The clone sits elsewhere; these linked worktrees in the folder
        /// point to it.
        case throughWorktrees([String])
        /// These linked worktrees in the folder have a `.git` file that is
        /// unreadable or names a clone that can't be read. Never matched:
        /// kept so the `resolve_workspace` error can say where they point.
        case unreadable(worktrees: [String])
    }

    /// The clone's folder name (`--repo`). For an unreadable entry, the name
    /// of the folder its worktrees point to, or the worktree's own when its
    /// `.git` file says nothing.
    public var name: String
    /// The clone's path (`--repo-path`): the real path for one found through
    /// worktrees.
    public var path: String
    /// Its `origin`, or nil when unreadable.
    public var remote: StartWorkRemote?
    public var found: Found

    public init(name: String, path: String, remote: StartWorkRemote?, found: Found = .inFolder) {
        self.name = name
        self.path = path
        self.remote = remote
        self.found = found
    }

    /// Whether start-work may use it: false for an `unreadable` entry.
    public var isUsable: Bool {
        if case .unreadable = found { return false }
        return true
    }

    public var isInFolder: Bool { found == .inFolder }

    /// The worktrees in the workspace folder that lead to it; empty for a
    /// clone in the folder.
    public var worktrees: [String] {
        switch found {
        case .inFolder: return []
        case .throughWorktrees(let paths), .unreadable(let paths): return paths
        }
    }
}

/// The repo the code lands in: the ticket's own for GitHub and GitLab, the
/// workspace's clone for Jira.
public struct StartWorkCodeRepo: Equatable, Sendable {
    public enum Provider: String, Sendable { case github, gitlab }
    public var provider: Provider
    /// `github.com` or the GitLab host.
    public var host: String
    /// `owner/repo` or `group/sub/repo`.
    public var slug: String

    public init(provider: Provider, host: String, slug: String) {
        self.provider = provider
        self.host = host
        self.slug = slug
    }

    public var cli: String { provider == .github ? "gh" : "glab" }
}

/// Step 2: where a ticket's work goes.
public struct StartWorkPlacement: Equatable, Sendable {
    public var workspace: WorkspaceInfo
    public var clone: StartWorkClone
    public var code: StartWorkCodeRepo
    /// The ticket, with a bare Jira key's URL filled in from the workspace's site.
    public var ticket: StartWorkTicket

    /// Resolve the workspace and the local clone, in ``ManagerWorkspaceTag``'s
    /// order: the workspace that claims the repo (an exact `owner/repo` before
    /// a glob, `AppConfig.workspace(forRepoSlug:)`) when it holds a clone of
    /// it; else the one workspace whose folder holds a clone (by its `origin`;
    /// by folder name when `origin` is unreadable); of several,
    /// `defaults.managerWorkspace`. Anything else is a `resolve_workspace`
    /// error naming what was found: Crow never guesses.
    ///
    /// GitHub matches a clone by `origin` slug (the URL's host is always
    /// `github.com`). GitLab also needs `origin`'s host to be the URL's (or,
    /// with `origin` unreadable, the workspace's `host`), and its API host is
    /// the clone's, never the URL's: a lookalike `gitlab*` URL for the same
    /// slug must not bind a private clone and aim `glab` elsewhere.
    ///
    /// Jira: the workspace whose `jiraProjectKey` matches the key's project,
    /// else whose `jiraSite` matches the URL's host, else the only Jira
    /// workspace; its code repo is its only clone, or the only clone its
    /// `alwaysInclude` names. The REST host is always that workspace's
    /// `jiraSite`, as `BoardPoller.jiraConfig` pins it, because the request
    /// carries the Settings → Automation credential: a browse URL on any other
    /// host is refused, and a workspace with no site can't be fetched.
    ///
    /// A workspace folder leads to a clone either by holding it or by holding
    /// linked worktrees of it (crow#1861). Within one workspace a clone in
    /// the folder wins over one found through worktrees; across workspaces
    /// the order above is unchanged. A clone found through worktrees must
    /// sit under `devRoot`, as `crow add-worktree` requires of `repo_path`:
    /// one outside it is never matched, and the error names it before
    /// `setup.sh` could create a worktree that `add-worktree` then refuses.
    ///
    /// - Parameter clones: each workspace's clones, by workspace id, as
    ///   `StartWorkCloneScan.scan` lists them (unreadable entries included).
    public static func resolve(
        ticket: StartWorkTicket, config: AppConfig, devRoot: String,
        clones: [UUID: [StartWorkClone]]
    ) throws -> StartWorkPlacement {
        switch try locate(ticket: ticket, config: config, devRoot: devRoot, clones: clones) {
        case .placed(let placement): return placement
        case .noClone(let failure): throw failure
        }
    }

    /// What ``resolve(ticket:config:devRoot:clones:)`` found. `noClone` is the
    /// one refusal `start-work` can do something about: no trace of the repo
    /// in any workspace folder. Every other one is thrown.
    public enum Location {
        case placed(StartWorkPlacement)
        case noClone(StartWorkFailure)
    }

    public static func locate(
        ticket: StartWorkTicket, config: AppConfig, devRoot: String,
        clones allClones: [UUID: [StartWorkClone]]
    ) throws -> Location {
        var clones: [UUID: [StartWorkClone]] = [:]
        var outsideRoot: [UUID: [StartWorkClone]] = [:]
        for (id, list) in allClones {
            for clone in list where clone.isUsable {
                if let inside = Self.underDevRoot(clone, devRoot: devRoot) {
                    clones[id, default: []].append(inside)
                } else {
                    outsideRoot[id, default: []].append(clone)
                }
            }
        }
        guard !config.workspaces.isEmpty else {
            throw StartWorkFailure(
                "resolve_workspace", "No workspaces are configured. Add one with `crow workspace add --name NAME`.")
        }
        if ticket.provider == .jira {
            return .placed(try resolveJira(ticket: ticket, config: config, clones: clones))
        }
        let slug = ticket.repoSlug.lowercased()
        let isGitLab = ticket.provider == .gitlab
        func workspaceHost(_ workspace: WorkspaceInfo) -> String? {
            workspace.host.map(siteHost).flatMap { $0.isEmpty ? nil : $0 }
        }
        func matches(_ clone: StartWorkClone, in workspace: WorkspaceInfo) -> Bool {
            if let remote = clone.remote {
                guard remote.slug == slug else { return false }
                if isGitLab { return remote.host == ticket.host }
                return remote.host == ticket.host || workspace.provider == ticket.provider.rawValue
            }
            guard clone.name.lowercased() == ticket.repo.lowercased() else { return false }
            if isGitLab {
                return workspace.provider == "gitlab" && workspaceHost(workspace) == ticket.host
            }
            return true
        }
        func placement(_ workspace: WorkspaceInfo, _ clone: StartWorkClone) -> StartWorkPlacement {
            // The API host comes from what matched locally, never the URL
            // alone: for GitLab both are required to agree by `matches`.
            let code = isGitLab
                ? StartWorkCodeRepo(
                    provider: .gitlab, host: clone.remote?.host ?? workspaceHost(workspace) ?? "", slug: ticket.repoSlug)
                : StartWorkCodeRepo(provider: .github, host: "github.com", slug: ticket.repoSlug)
            return StartWorkPlacement(workspace: workspace, clone: clone, code: code, ticket: ticket)
        }

        // A workspace's matching clones: those in its folder, else those
        // found through its worktrees.
        func matching(in workspace: WorkspaceInfo) -> [StartWorkClone] {
            Self.preferringFolder((clones[workspace.id] ?? []).filter { matches($0, in: workspace) })
        }

        if let claimed = config.workspace(forRepoSlug: slug), let clone = matching(in: claimed).first {
            return .placed(placement(claimed, clone))
        }
        let hits = config.workspaces.flatMap { workspace in
            matching(in: workspace).map { (workspace, $0) }
        }
        if hits.count == 1 { return .placed(placement(hits[0].0, hits[0].1)) }
        if hits.count > 1 {
            if let preferred = ManagerWorkspaceTag.resolvedDefault(in: config),
               let hit = hits.first(where: { $0.0.id == preferred.id }) {
                return .placed(placement(hit.0, hit.1))
            }
            throw StartWorkFailure(
                "resolve_workspace",
                "\(ticket.repoSlug) has clones in several workspaces (\(hits.map(\.1.path).joined(separator: ", "))) "
                    + "and none claims it. Add it to one workspace's repos, or set `crow defaults set --manager-workspace NAME`.")
        }
        // Worktrees of the repo whose clone sits outside devRoot: Crow can't
        // add worktrees of it, so say so before setup.sh would try.
        let outside = config.workspaces.flatMap { workspace in
            (outsideRoot[workspace.id] ?? []).filter { matches($0, in: workspace) }.map { (workspace, $0) }
        }
        if !outside.isEmpty {
            let parts = outside.map { workspace, clone in
                "\(workspace.name) has worktrees of \(ticket.repoSlug) (\(Self.list(clone.worktrees))) whose clone \(clone.path) is outside \(devRoot)"
            }
            throw StartWorkFailure(
                "resolve_workspace",
                parts.joined(separator: "; ") + ". Crow only adds worktrees of clones under \(devRoot): move the clone "
                    + "there, then run `git worktree repair <worktree>` from its new place.")
        }
        // Worktrees of the repo whose clone can't be read: say where they
        // point, never "clone it", which would split them across two clones.
        let repo = ticket.repo.lowercased()
        let broken = config.workspaces.flatMap { workspace in
            (allClones[workspace.id] ?? []).compactMap { entry -> (WorkspaceInfo, StartWorkClone, [String])? in
                guard case .unreadable(let worktrees) = entry.found else { return nil }
                let named = entry.name.lowercased() == repo
                    || worktrees.contains { Self.isWorktreeName(($0 as NSString).lastPathComponent, ofRepo: repo) }
                return named ? (workspace, entry, worktrees) : nil
            }
        }
        if !broken.isEmpty {
            let parts = broken.map { workspace, entry, worktrees in
                "\(workspace.name) has worktrees of \(ticket.repoSlug) (\(Self.list(worktrees))) whose clone \(entry.path) could not be read"
            }
            throw StartWorkFailure(
                "resolve_workspace",
                parts.joined(separator: "; ") + ". Restore that clone (if it moved, run `git worktree repair <worktree>` from its new place); "
                    + "don't clone the repo again, which would split its worktrees across two clones.")
        }
        let looked = config.workspaces.map(\.name).joined(separator: ", ")
        return .noClone(StartWorkFailure(
            "resolve_workspace",
            "No clone of \(ticket.repoSlug) in any workspace folder under \(devRoot), and no worktree of one "
                + "(looked in: \(looked)). Clone it into a workspace folder first, or, if it is already cloned "
                + "elsewhere, add a worktree of that clone to a workspace folder."))
    }

    /// The one workspace that claims a GitHub repo, where `start-work` may
    /// clone it. Nil when none or several do (an exact name doesn't beat a
    /// glob here: a clone is only made where there is no doubt), or when the
    /// one that does keeps its code on GitLab.
    static func onlyClaimant(ofGitHubRepo slug: String, config: AppConfig) -> WorkspaceInfo? {
        let claims = config.workspaces.filter {
            repoMatchesPatterns(slug, patterns: $0.alwaysInclude + $0.autoReviewRepos)
        }
        guard claims.count == 1, claims[0].provider == StartWorkCodeRepo.Provider.github.rawValue else { return nil }
        return claims[0]
    }

    /// The `origin` slugs of the clones that may be a GitHub repo under an
    /// older name: every usable clone on github.com. In a GitHub workspace an
    /// SSH alias counts (`github-work`, `github.com-work`, `ssh.github.com`),
    /// but never another host: its repos' names are not GitHub's to be told.
    static func gitHubSlugs(of clones: [UUID: [StartWorkClone]], config: AppConfig) -> Set<String> {
        var slugs: Set<String> = []
        for workspace in config.workspaces {
            for clone in clones[workspace.id] ?? [] where clone.isUsable {
                guard let remote = clone.remote, isGitHub(remote.host, in: workspace),
                      StartWorkRepoNames.isAskable(remote.slug) else { continue }
                slugs.insert(remote.slug)
            }
        }
        return slugs
    }

    private static func isGitHub(_ host: String, in workspace: WorkspaceInfo) -> Bool {
        if host == "github.com" { return true }
        guard workspace.provider == StartWorkCodeRepo.Provider.github.rawValue else { return false }
        return !host.contains(".") || host.hasPrefix("github.com-") || host.hasSuffix(".github.com")
    }

    /// `clones` with each GitHub `origin` in `oldNames` read as `slug`, so the
    /// usual rules place a renamed repo's clone. Only in memory: the clone's
    /// own `origin` stays as it is.
    static func reading(
        _ oldNames: Set<String>, as slug: String, in clones: [UUID: [StartWorkClone]], config: AppConfig
    ) -> [UUID: [StartWorkClone]] {
        var clones = clones
        for workspace in config.workspaces {
            clones[workspace.id] = clones[workspace.id]?.map { clone in
                guard let remote = clone.remote, oldNames.contains(remote.slug), isGitHub(remote.host, in: workspace)
                else { return clone }
                var renamed = clone
                renamed.remote = StartWorkRemote(host: remote.host, slug: slug)
                return renamed
            }
        }
        return clones
    }

    /// Clones in the workspace folder when there are any, else the rest:
    /// a folder clone wins over one found through worktrees (crow#1861).
    static func preferringFolder(_ clones: [StartWorkClone]) -> [StartWorkClone] {
        let inFolder = clones.filter(\.isInFolder)
        return inFolder.isEmpty ? clones : inFolder
    }

    /// The clone with its path under `devRoot` as `devRoot` spells it (a
    /// real path under a symlinked `devRoot` is re-expressed), or nil when
    /// it is outside: `crow add-worktree` refuses such a `repo_path`
    /// (`Validation.isPathWithinRoot`).
    static func underDevRoot(_ clone: StartWorkClone, devRoot: String) -> StartWorkClone? {
        if Validation.isPathWithinRoot(clone.path, root: devRoot) { return clone }
        var root = devRoot
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        let realRoot = StartWorkCloneScan.realPath(root)
        guard realRoot != root, clone.path.hasPrefix(realRoot + "/") else { return nil }
        var inside = clone
        inside.path = root + clone.path.dropFirst(realRoot.count)
        return Validation.isPathWithinRoot(inside.path, root: devRoot) ? inside : nil
    }

    /// Whether a worktree folder name is Crow's `{repo}-{number}-…` for this
    /// repo: `{repo}-` then a digit, so `api-gateway-1-a` is not `api`'s.
    static func isWorktreeName(_ name: String, ofRepo repo: String) -> Bool {
        let name = name.lowercased(), prefix = repo.lowercased() + "-"
        guard name.hasPrefix(prefix) else { return false }
        return name.dropFirst(prefix.count).first.map { $0.isASCII && $0.isNumber } == true
    }

    /// Up to three paths, then a count of the rest.
    private static func list(_ paths: [String]) -> String {
        let shown = paths.prefix(3).joined(separator: ", ")
        return paths.count > 3 ? "\(shown) and \(paths.count - 3) more" : shown
    }

    private static func resolveJira(
        ticket: StartWorkTicket, config: AppConfig, clones: [UUID: [StartWorkClone]]
    ) throws -> StartWorkPlacement {
        let candidates = config.workspaces.filter { $0.derivedTaskProvider == "jira" }
        guard !candidates.isEmpty else {
            throw StartWorkFailure("resolve_workspace", "No workspace uses Jira for tasks, so \(ticket.jiraKey ?? ticket.url) has nowhere to go.")
        }
        let byKey = candidates.first { $0.jiraProjectKey?.uppercased() == ticket.namespace.uppercased() }
        let bySite = ticket.host.flatMap { host in
            candidates.first { ws in
                guard let site = ws.jiraSite, !site.isEmpty else { return false }
                return siteHost(site) == host
            }
        }
        guard let workspace = byKey ?? bySite ?? (candidates.count == 1 ? candidates[0] : nil) else {
            throw StartWorkFailure(
                "resolve_workspace",
                "Several workspaces use Jira (\(candidates.map(\.name).joined(separator: ", "))) and none names project \(ticket.namespace) or this site.")
        }
        // The site comes from the workspace, never the URL: the fetch carries
        // the Automation credential.
        guard let site = workspace.jiraSite.map(siteHost), !site.isEmpty else {
            throw StartWorkFailure(
                "resolve_workspace", "Workspace \(workspace.name) has no Jira site set, so \(ticket.jiraKey ?? "") can't be fetched.")
        }
        if let host = ticket.host, host != site {
            throw StartWorkFailure(
                "resolve_workspace",
                "\(ticket.url) is on \(host), but workspace \(workspace.name)'s Jira site is \(site); start-work only reads Jira from the configured site.")
        }
        var ticket = ticket
        ticket.host = site
        ticket.url = "https://\(site)/browse/\(ticket.jiraKey ?? "")"
        let own = preferringFolder(clones[workspace.id] ?? [])
        let named = own.filter { clone in
            workspace.alwaysInclude.contains { pattern in
                !pattern.contains("*") && pattern.lowercased() == clone.remote?.slug
            }
        }
        guard let clone = own.count == 1 ? own.first : (named.count == 1 ? named.first : nil) else {
            throw StartWorkFailure(
                "resolve_workspace",
                "Jira workspace \(workspace.name) has \(own.count) clones (\(own.map(\.name).joined(separator: ", "))) "
                    + "and its repos don't name exactly one of them, so the code repo for \(ticket.jiraKey ?? "") is ambiguous.")
        }
        guard let remote = clone.remote else {
            throw StartWorkFailure("resolve_workspace", "\(clone.path) has no readable origin remote.")
        }
        let provider: StartWorkCodeRepo.Provider = workspace.provider == "gitlab" ? .gitlab : .github
        return StartWorkPlacement(
            workspace: workspace, clone: clone,
            code: StartWorkCodeRepo(provider: provider, host: remote.host, slug: remote.slug), ticket: ticket)
    }

    static func siteHost(_ site: String) -> String {
        let trimmed = site.trimmingCharacters(in: .whitespaces)
        let bare = trimmed.range(of: "://").map { String(trimmed[$0.upperBound...]) } ?? trimmed
        return String(bare.prefix { $0 != "/" }).lowercased()
    }
}

extension StartWork {
    /// Step 5: a repo's description, the first line of its `CLAUDE.md` (else
    /// `README.md`) that is not blank and not a heading. Table-safe: `|`
    /// escaped, one line, at most 200 characters.
    public static func repoDescription(claudeMD: String?, readme: String?) -> String {
        for text in [claudeMD, readme].compactMap({ $0 }) {
            for line in text.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                let capped = trimmed.count > 200 ? String(trimmed.prefix(199)) + "…" : trimmed
                return capped.replacingOccurrences(of: "|", with: "\\|")
            }
        }
        return ""
    }

    /// Step 5: the matched workspace's own `customInstructions`, nil when
    /// absent or blank. Never `defaults`, never another workspace's.
    public static func customInstructions(for workspace: WorkspaceInfo) -> String? {
        guard let text = workspace.customInstructions,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}
