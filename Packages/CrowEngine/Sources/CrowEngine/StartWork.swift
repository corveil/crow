import CrowCore
import Foundation

/// Deterministic `start-work` (crow#1803, part of #1802): what
/// `/crow-workspace <url>` does for a single ticket URL, with no LLM.
///
/// Each step mirrors a section of `skills/crow-workspace/SKILL.md`. This file
/// holds the pure rules: parse the URL, the slug and the names, the PR
/// selection and the unattended comment filter. ``StartWorkPlacement``
/// resolves the workspace and clone, ``StartWorkPrompt`` renders the prompt,
/// and ``StartWorkRunner`` fetches, writes, runs `setup.sh` and retries the
/// known errors.
public enum StartWork {}

// MARK: - Failure

/// A step that stopped `start-work`, in `setup.sh`'s error shape: `step`,
/// `message`, and `partial.session_id` once a session exists.
public struct StartWorkFailure: Error, Equatable, Sendable {
    public var step: String
    public var message: String
    public var sessionID: String?
    /// The workspace step 2 resolved, when the failure came after it. It
    /// reaches the error's `partial.workspace`, so a dispatch fallback
    /// Manager is tagged with it (crow#1806).
    public var workspace: String?
    /// The clone this start made before it failed.
    public var clonedPath: String?

    public init(_ step: String, _ message: String, sessionID: String? = nil, workspace: String? = nil) {
        self.step = step
        self.message = message
        self.sessionID = sessionID
        self.workspace = workspace
    }
}

// MARK: - Step 1: the ticket URL

/// A parsed ticket URL. GitHub and GitLab tickets name their repo; a Jira key
/// names only its project, and the code repo comes from the workspace.
public struct StartWorkTicket: Equatable, Sendable {
    public enum Provider: String, Sendable { case github, gitlab, jira }

    public var provider: Provider
    /// `github.com`, the GitLab host, or the Jira site host (nil for a bare key).
    public var host: String?
    /// GitHub owner, GitLab namespace (`group/sub`), or the Jira project key.
    public var namespace: String
    /// The repo name. Empty for Jira.
    public var repo: String
    /// The issue number, or a Jira key's numeric suffix.
    public var number: Int
    /// The full Jira key (`MAXX-6859`); nil elsewhere.
    public var jiraKey: String?
    /// The canonical ticket URL, what `setup.sh --ticket-url` records. A bare
    /// Jira key has none until a workspace supplies its site.
    public var url: String

    /// `owner/repo` (GitHub) or `group/sub/repo` (GitLab).
    public var repoSlug: String { "\(namespace)/\(repo)" }

    /// The ticket's part of every name: the number, or the lowercased Jira key
    /// (`{repo}-maxx-6859-{slug}`, as the skill does).
    public var nameToken: String { jiraKey?.lowercased() ?? String(number) }

    public init(
        provider: Provider, host: String?, namespace: String, repo: String,
        number: Int, jiraKey: String? = nil, url: String
    ) {
        self.provider = provider
        self.host = host
        self.namespace = namespace
        self.repo = repo
        self.number = number
        self.jiraKey = jiraKey
        self.url = url
    }
}

extension StartWork {
    /// Parse a ticket URL, as the skill's "Provider Detection from URL" table.
    ///
    /// Jira is detected before the loose GitLab match. GitLab is any host in
    /// `gitLabHosts` (the configured workspaces' hosts) or one containing
    /// `gitlab`. Pull request and merge request URLs are refused: `start-work`
    /// takes a ticket, and finds its PR itself.
    public static func parseTicketURL(
        _ raw: String, gitLabHosts: Set<String> = []
    ) throws -> StartWorkTicket {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { throw StartWorkFailure("parse_url", "url is empty") }

        // Jira: a bare `PROJ-123`, or a `/browse/PROJ-123` URL.
        if Validation.isJiraSpec(input), let key = Validation.parseJiraKey(input) {
            if !input.contains("/") {
                return StartWorkTicket(
                    provider: .jira, host: nil, namespace: key.project, repo: "",
                    number: key.number, jiraKey: key.key, url: key.key)
            }
            guard let comps = URLComponents(string: input), let host = comps.host?.lowercased(),
                  ["http", "https"].contains(comps.scheme?.lowercased() ?? "") else {
                throw StartWorkFailure("parse_url", "Not a Jira browse URL: \(input.prefix(200))")
            }
            return StartWorkTicket(
                provider: .jira, host: host, namespace: key.project, repo: "",
                number: key.number, jiraKey: key.key, url: "https://\(host)/browse/\(key.key)")
        }

        guard let comps = URLComponents(string: input),
              ["http", "https"].contains(comps.scheme?.lowercased() ?? ""),
              let host = comps.host?.lowercased(), !host.isEmpty else {
            throw StartWorkFailure(
                "parse_url", "Not a GitHub, GitLab or Jira ticket URL: \(input.prefix(200))")
        }
        let path = comps.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        if host == "github.com" || host == "www.github.com" {
            guard path.count == 4, isSlugPart(path[0]), isSlugPart(path[1]) else {
                throw StartWorkFailure(
                    "parse_url", "Not a GitHub issue URL (https://github.com/OWNER/REPO/issues/N): \(input.prefix(200))")
            }
            if path[2] == "pull" {
                throw StartWorkFailure(
                    "parse_url", "\(input.prefix(200)) is a pull request; start-work takes an issue URL and finds its pull request itself")
            }
            guard path[2] == "issues", let number = Int(path[3]), number > 0 else {
                throw StartWorkFailure(
                    "parse_url", "Not a GitHub issue URL (https://github.com/OWNER/REPO/issues/N): \(input.prefix(200))")
            }
            return StartWorkTicket(
                provider: .github, host: "github.com", namespace: path[0], repo: path[1], number: number,
                url: "https://github.com/\(path[0])/\(path[1])/issues/\(number)")
        }

        let isGitLab = gitLabHosts.contains(host) || host.contains("gitlab")
        if isGitLab, let dash = path.firstIndex(of: "-") {
            let project = Array(path[..<dash])
            let tail = Array(path[(dash + 1)...])
            guard project.count >= 2, project.allSatisfy(isSlugPart), tail.count == 2 else {
                throw StartWorkFailure(
                    "parse_url", "Not a GitLab issue URL (https://HOST/GROUP/REPO/-/issues/N): \(input.prefix(200))")
            }
            if tail[0] == "merge_requests" {
                throw StartWorkFailure(
                    "parse_url", "\(input.prefix(200)) is a merge request; start-work takes an issue URL and finds its merge request itself")
            }
            guard ["issues", "work_items"].contains(tail[0]), let number = Int(tail[1]), number > 0 else {
                throw StartWorkFailure(
                    "parse_url", "Not a GitLab issue URL (https://HOST/GROUP/REPO/-/issues/N): \(input.prefix(200))")
            }
            let namespace = project.dropLast().joined(separator: "/")
            let repo = project[project.count - 1]
            return StartWorkTicket(
                provider: .gitlab, host: host, namespace: namespace, repo: repo, number: number,
                url: "https://\(host)/\(namespace)/\(repo)/-/issues/\(number)")
        }
        throw StartWorkFailure(
            "parse_url", "Not a GitHub, GitLab or Jira ticket URL: \(input.prefix(200))")
    }

    /// One `owner`, `group` or `repo` path part: what GitHub and GitLab allow,
    /// and nothing a shell or a path could misread.
    static func isSlugPart(_ part: String) -> Bool {
        !part.isEmpty && part != "." && part != ".." && !part.hasPrefix("-")
            && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) }
    }
}

// MARK: - Step 6: the slug and the names

extension StartWork {
    /// Words the slug drops. Negations stay: "no", "not" and "without" change
    /// what a title means.
    static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "nor", "so", "of", "to", "in", "on", "at", "by",
        "for", "from", "with", "into", "onto", "over", "via", "as", "is", "are", "was", "were",
        "be", "been", "being", "it", "its", "this", "that", "these", "those", "when", "while",
        "if", "then", "than", "should", "must", "can", "could", "would", "will", "shall", "may",
        "do", "does", "did", "has", "have", "had", "we", "our", "you", "your", "i", "my",
        "they", "their", "there", "here", "which", "who", "what", "where", "why", "how",
    ]

    /// The longest slug, in characters.
    static let slugCap = 40
    /// How many words the slug keeps.
    static let slugWords = 4

    /// The ticket title's slug, by a fixed rule (#1802 replaced the skill's
    /// "2–4 key words"): lowercase it, fold accents, drop apostrophes, treat
    /// every other non-alphanumeric as a word break, drop stopwords, keep the
    /// first 4 words, join them with `-`, and cap at 40 characters on a word
    /// boundary. Characters with no ASCII form are word breaks too, so an
    /// all-CJK title yields "". Empty means "no slug": see ``names(…)``.
    public static func slug(fromTitle title: String) -> String {
        let folded = title
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        var cleaned = ""
        for scalar in folded.unicodeScalars {
            if "'\u{2019}\u{2018}\u{02BC}`".unicodeScalars.contains(scalar) { continue }
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                cleaned.unicodeScalars.append(scalar)
            } else {
                cleaned.append(" ")
            }
        }
        let words = cleaned.split(separator: " ").map(String.init).filter { !stopwords.contains($0) }
        var slug = ""
        for word in words.prefix(slugWords) {
            let next = slug.isEmpty ? word : slug + "-" + word
            if next.count > slugCap { break }
            slug = next
        }
        if slug.isEmpty, let first = words.first {
            slug = String(first.prefix(slugCap))
        }
        return slug
    }

    /// Where the work goes: the worktree folder, its branch, and the session
    /// name, which matches the folder (the skill's Naming Convention).
    public struct Names: Equatable, Sendable {
        public var directory: String
        public var branch: String
        public var sessionName: String
        /// `setup.sh --slug`: the slug, or the directory when there is none.
        public var slugArg: String
        public var worktreePath: String
    }

    /// The names for a ticket.
    ///
    /// - Ticket: `{repo}-{number}-{slug}`, branch `feature/{repo}-{number}-{slug}`.
    ///   Explore adds `-explore` after the number, and an epic's cascade
    ///   `-cascade`. An empty slug falls back to `{repo}-{number}`
    ///   (`{repo}-{number}-explore`).
    /// - Existing PR (not explore): the branch is the PR's `headRefName`,
    ///   unchanged. The folder is that branch with `feature/` stripped and any
    ///   other character a folder name can't carry made `-`, prefixed with
    ///   `{repo}-` unless it already starts with it.
    public static func names(
        repo: String, ticketToken: String, slug: String, explore: Bool, cascade: Bool = false,
        prBranch: String?, devRoot: String, workspace: String
    ) -> Names {
        let repoToken = repo.lowercased()
        let directory: String
        let branch: String
        if let prBranch, !explore, !cascade {
            var tail = prBranch.hasPrefix("feature/") ? String(prBranch.dropFirst("feature/".count)) : prBranch
            tail = String(tail.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "-" })
            while tail.hasPrefix("-") || tail.hasPrefix(".") { tail.removeFirst() }
            if tail.isEmpty { tail = ticketToken }
            directory = tail.lowercased().hasPrefix(repoToken + "-") ? tail : "\(repoToken)-\(tail)"
            branch = prBranch
        } else {
            var base = "\(repoToken)-\(ticketToken)"
            if explore { base += "-explore" }
            if cascade { base += "-cascade" }
            if !slug.isEmpty { base += "-\(slug)" }
            directory = base
            branch = "feature/\(base)"
        }
        let root = devRoot.hasSuffix("/") ? String(devRoot.dropLast()) : devRoot
        return Names(
            directory: directory, branch: branch, sessionName: directory,
            slugArg: slug.isEmpty ? directory : slug,
            worktreePath: "\(root)/\(workspace)/\(directory)")
    }
}

// MARK: - Step 3: the existing PR

/// An open pull request (or merge request) found for the ticket.
public struct StartWorkPR: Equatable, Sendable {
    public var number: Int
    public var title: String
    public var headRefName: String
    public var url: String
    /// The code host says merging it closes this ticket, matched on repo and
    /// number (``StartWorkPRSearch``). A mention in its text doesn't count.
    public var closesTicket: Bool
    /// Its branch is in another repo (a fork), so `origin` doesn't have it.
    public var isFromFork: Bool

    public init(
        number: Int, title: String, headRefName: String, url: String,
        closesTicket: Bool = false, isFromFork: Bool = false
    ) {
        self.number = number
        self.title = title
        self.headRefName = headRefName
        self.url = url
        self.closesTicket = closesTicket
        self.isFromFork = isFromFork
    }
}

extension StartWork {
    /// The skill's Selection Logic: reuse an open PR only when it belongs to
    /// the ticket. It does when the code host says it closes the ticket, or
    /// when its `headRefName` contains the ticket's number. Anything else,
    /// even the only PR found, means a new branch: the search is full text,
    /// so an unrelated PR that says "1935 tests" is a hit too (crow#1940).
    ///
    /// Of several, one that does both wins, then one that closes the ticket,
    /// then one whose branch names it (a number in a branch can be a version).
    /// A fork's PR is never reused: its branch isn't on `origin`, and one from
    /// the fork's `main` would put the session on ours.
    ///
    /// "Contains" is a whole token: `1803` matches `feature/crow-1803-x` but
    /// not `feature/crow-18030-x` or `v1803`. A Jira ticket matches on its
    /// key, case-insensitively, and has no closing link.
    public static func selectPR(_ prs: [StartWorkPR], ticketToken: String) -> StartWorkPR? {
        let own = prs.filter { !$0.isFromFork }
        let closing = own.filter(\.closesTicket)
        func named(_ prs: [StartWorkPR]) -> StartWorkPR? {
            prs.first { branch($0.headRefName, containsToken: ticketToken) }
        }
        return named(closing) ?? closing.first ?? named(own)
    }

    static func branch(_ branch: String, containsToken token: String) -> Bool {
        let haystack = Array(branch.lowercased())
        let needle = Array(token.lowercased())
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        for start in 0...(haystack.count - needle.count) where Array(haystack[start..<start + needle.count]) == needle {
            let before = start == 0 ? nil : haystack[start - 1]
            let afterIndex = start + needle.count
            let after = afterIndex < haystack.count ? haystack[afterIndex] : nil
            let cleanBefore = before.map { !($0.isLetter || $0.isNumber) } ?? true
            let cleanAfter = after.map { !$0.isNumber } ?? true
            if cleanBefore && cleanAfter { return true }
        }
        return false
    }
}

// MARK: - Step 4: comments, filtered when unattended

/// One issue comment, PR comment or review, as fetched.
public struct StartWorkComment: Equatable, Sendable {
    public var login: String
    /// GitHub's `author_association` (`OWNER`, `MEMBER`, `COLLABORATOR`,
    /// `CONTRIBUTOR`, `NONE`, …). Nil on trackers that don't say.
    public var association: String?
    public var createdAt: String
    public var body: String

    public init(login: String, association: String?, createdAt: String, body: String) {
        self.login = login
        self.association = association
        self.createdAt = createdAt
        self.body = body
    }
}

/// What the prompt's comments block holds.
public enum StartWorkComments: Equatable, Sendable {
    /// Comments in order, each shown or withheld.
    case items([Item])
    /// An unattended start on a tracker that doesn't say who its members are
    /// (GitLab, Jira): no comment is embedded.
    case trackerWithheld
    /// The comment read failed; the session re-fetches.
    case fetchFailed

    public enum Item: Equatable, Sendable {
        case shown(StartWorkComment)
        case withheld(login: String, association: String)
    }
}

extension StartWork {
    /// `author_association` values an unattended session trusts.
    public static let trustedAssociations: Set<String> = ["OWNER", "MEMBER", "COLLABORATOR"]

    /// The skill's Unattended mode, step 1: attended, every comment is shown.
    /// Unattended, a comment is shown only when its author is an `OWNER`,
    /// `MEMBER` or `COLLABORATOR`, the ticket's (or PR's) own author, or the
    /// signed-in user; any other comment is withheld, body and all. Comments
    /// with an empty body carry nothing and are dropped first.
    public static func filterComments(
        _ comments: [StartWorkComment], unattended: Bool, author: String?, signedInLogin: String?
    ) -> [StartWorkComments.Item] {
        comments.filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map { comment in
            guard unattended else { return .shown(comment) }
            if isTrusted(comment, author: author, signedInLogin: signedInLogin) { return .shown(comment) }
            return .withheld(login: comment.login, association: comment.association ?? "NONE")
        }
    }

    static func isTrusted(_ comment: StartWorkComment, author: String?, signedInLogin: String?) -> Bool {
        if let association = comment.association?.uppercased(), trustedAssociations.contains(association) {
            return true
        }
        let login = comment.login.lowercased()
        if let author, !author.isEmpty, login == author.lowercased() { return true }
        if let signedInLogin, !signedInLogin.isEmpty, login == signedInLogin.lowercased() { return true }
        return false
    }

    /// A GitHub login safe to put inside the prompt's `--jq` filter: letters,
    /// digits and single hyphens, as GitHub allows (plus `[bot]` apps).
    static func isSafeLogin(_ login: String) -> Bool {
        guard !login.isEmpty, login.count <= 64 else { return false }
        let core = login.hasSuffix("[bot]") ? String(login.dropLast(5)) : login
        return !core.isEmpty && core.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}

// MARK: - Git remotes

/// A clone's `origin`, parsed.
public struct StartWorkRemote: Equatable, Sendable {
    public var host: String
    /// `owner/repo` or `group/sub/repo`, lowercased.
    public var slug: String

    public init(host: String, slug: String) {
        self.host = host
        self.slug = slug
    }

    /// Parse `git@host:o/r.git`, `ssh://git@host[:port]/o/r.git`,
    /// `https://host/o/r(.git)`. Nil for anything else (a local path).
    public static func parse(_ raw: String) -> StartWorkRemote? {
        var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return nil }
        if url.hasSuffix("/") { url.removeLast() }
        if url.hasSuffix(".git") { url.removeLast(4) }
        let host: String
        let path: String
        if let scheme = url.range(of: "://") {
            let rest = url[scheme.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            var authority = String(rest[..<slash])
            if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
            if let colon = authority.firstIndex(of: ":") { authority = String(authority[..<colon]) }
            host = authority
            path = String(rest[rest.index(after: slash)...])
        } else if let colon = url.firstIndex(of: ":"), !url.hasPrefix("/") {
            var authority = String(url[..<colon])
            if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
            host = authority
            path = String(url[url.index(after: colon)...])
        } else {
            return nil
        }
        let parts = path.split(separator: "/").map(String.init)
        guard !host.isEmpty, parts.count >= 2 else { return nil }
        return StartWorkRemote(host: host.lowercased(), slug: parts.joined(separator: "/").lowercased())
    }

    /// The `origin` url from a `.git/config` file's text.
    public static func originURL(fromGitConfig text: String) -> String? {
        var inOrigin = false
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                inOrigin = trimmed.replacingOccurrences(of: " ", with: "") == "[remote\"origin\"]"
                continue
            }
            guard inOrigin, let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            if key == "url" {
                return trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}

// MARK: - JSON helpers

extension StartWork {
    /// Split concatenated JSON values (`gh api --paginate` prints one value per
    /// page, compact or pretty) into their own texts.
    static func splitJSONValues(_ text: String) -> [String] {
        var values: [String] = []
        var current = ""
        var depth = 0
        var inString = false
        var escaped = false
        for ch in text {
            if depth == 0 && !inString {
                if ch == "{" || ch == "[" {
                    depth = 1
                    current = String(ch)
                }
                continue
            }
            current.append(ch)
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
                continue
            }
            switch ch {
            case "\"": inString = true
            case "{", "[": depth += 1
            case "}", "]":
                depth -= 1
                if depth == 0 {
                    values.append(current)
                    current = ""
                }
            default: break
            }
        }
        return values
    }

    /// Every element of every top-level array in `text`, as objects.
    static func jsonObjects(_ text: String) -> [[String: Any]] {
        splitJSONValues(text).flatMap { value -> [[String: Any]] in
            guard let data = value.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) else { return [] }
            if let array = parsed as? [[String: Any]] { return array }
            if let object = parsed as? [String: Any] { return [object] }
            return []
        }
    }

    static func jsonObject(_ text: String) -> [String: Any]? {
        guard let first = splitJSONValues(text).first, let data = first.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
