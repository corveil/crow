import CrowCore
import Foundation

/// A main clone found in a workspace folder: `{devRoot}/{workspace}/{name}`
/// with a `.git` directory (a linked worktree has a `.git` file, and is not
/// a clone).
public struct StartWorkClone: Equatable, Sendable {
    public var name: String
    public var path: String
    /// Its `origin`, or nil when unreadable.
    public var remote: StartWorkRemote?

    public init(name: String, path: String, remote: StartWorkRemote?) {
        self.name = name
        self.path = path
        self.remote = remote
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
    /// - Parameter clones: each workspace's clones, by workspace id.
    public static func resolve(
        ticket: StartWorkTicket, config: AppConfig, devRoot: String,
        clones: [UUID: [StartWorkClone]]
    ) throws -> StartWorkPlacement {
        guard !config.workspaces.isEmpty else {
            throw StartWorkFailure(
                "resolve_workspace", "No workspaces are configured. Add one with `crow workspace add --name NAME`.")
        }
        if ticket.provider == .jira {
            return try resolveJira(ticket: ticket, config: config, clones: clones)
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

        if let claimed = config.workspace(forRepoSlug: slug),
           let clone = clones[claimed.id]?.first(where: { matches($0, in: claimed) }) {
            return placement(claimed, clone)
        }
        let hits = config.workspaces.flatMap { workspace in
            (clones[workspace.id] ?? []).filter { matches($0, in: workspace) }.map { (workspace, $0) }
        }
        if hits.count == 1 { return placement(hits[0].0, hits[0].1) }
        if hits.count > 1 {
            if let preferred = ManagerWorkspaceTag.resolvedDefault(in: config),
               let hit = hits.first(where: { $0.0.id == preferred.id }) {
                return placement(hit.0, hit.1)
            }
            throw StartWorkFailure(
                "resolve_workspace",
                "\(ticket.repoSlug) has clones in several workspaces (\(hits.map(\.1.path).joined(separator: ", "))) "
                    + "and none claims it. Add it to one workspace's repos, or set `crow defaults set --manager-workspace NAME`.")
        }
        let looked = config.workspaces.map(\.name).joined(separator: ", ")
        throw StartWorkFailure(
            "resolve_workspace",
            "No clone of \(ticket.repoSlug) in any workspace folder under \(devRoot) (looked in: \(looked)). "
                + "Clone it into a workspace folder first.")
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
        let own = clones[workspace.id] ?? []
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
