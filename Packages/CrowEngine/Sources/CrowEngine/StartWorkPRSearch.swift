import Foundation

/// Step 3's candidates: the open PRs (MRs) that may be the ticket's
/// (crow#1940). Two reads, merged:
///
/// - the ones whose text has the ticket's number or key, for the branch-name
///   rule. Unrelated PRs match too, so it reads every hit, not the first few.
/// - the ones the code host itself says close the ticket, asked of the issue,
///   so nothing in the text search can hide one. Jira has no such link.
enum StartWorkPRSearch {
    typealias Output = Result<String, StartWorkIOError>

    static let closersQuery = """
        query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){nameWithOwner \
        issue(number:$number){closedByPullRequestsReferences(first:100,includeClosedPrs:false){nodes{\
        number title headRefName url state isCrossRepository repository{nameWithOwner}}}}}}
        """

    static func openPRs(
        code: StartWorkCodeRepo, ticket: StartWorkTicket,
        gh: @Sendable (_ args: [String]) async -> Output,
        glab: @Sendable (_ host: String, _ args: [String]) async -> Output
    ) async -> Result<[StartWorkPR], StartWorkIOError> {
        let search = ticket.jiraKey ?? String(ticket.number)
        let hits: Result<[StartWorkPR], StartWorkIOError>
        let closers: Result<[StartWorkPR], StartWorkIOError>
        switch code.provider {
        case .github:
            // 1000 is all GitHub's search returns; `gh` pages up to it.
            async let found = gh([
                "pr", "list", "--repo", code.slug, "--search", search, "--state", "open",
                "--json", "number,title,headRefName,url,isCrossRepository", "--limit", "1000",
            ])
            if ticket.provider == .github {
                closers = await gh([
                    "api", "graphql", "-f", "query=\(closersQuery)", "-f", "owner=\(ticket.namespace)",
                    "-f", "name=\(ticket.repo)", "-F", "number=\(ticket.number)",
                ]).flatMap { text in
                    githubClosers(text).map { .success($0) } ?? .failure(StartWorkIOError("unreadable response"))
                }
            } else {
                closers = .success([])
            }
            hits = await found.map(githubPRList)
        case .gitlab:
            let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
            let project = "projects/\(code.slug.addingPercentEncoding(withAllowedCharacters: unreserved) ?? code.slug)"
            let query = search.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? search
            hits = await glab(code.host, [
                "api", "\(project)/merge_requests?state=opened&search=\(query)&per_page=100", "--paginate",
            ]).map(gitlabMRList)
            if ticket.provider == .gitlab {
                closers = await glab(code.host, [
                    "api", "\(project)/issues/\(ticket.number)/closed_by?per_page=100", "--paginate",
                ]).map { gitlabClosers($0, slug: code.slug) }
            } else {
                closers = .success([])
            }
        }
        return hits.flatMap { hits in
            closers.map { closers in
                let closing = Set(closers.map(\.number))
                return closers + hits.filter { !closing.contains($0.number) }
            }
        }
    }

    // MARK: Parsers

    static func githubPRList(_ text: String) -> [StartWorkPR] {
        StartWork.jsonObjects(text).compactMap(githubPR)
    }

    /// The issue's open closing PRs in its own repo: a PR elsewhere can close
    /// it too, but its branch isn't in this clone. Nil when unreadable.
    static func githubClosers(_ text: String) -> [StartWorkPR]? {
        guard let data = StartWork.jsonObject(text)?["data"] as? [String: Any],
              let repository = data["repository"] as? [String: Any],
              // GitHub's own name for the repo, so a renamed one still matches.
              let slug = repository["nameWithOwner"] as? String,
              let issue = repository["issue"] as? [String: Any],
              let references = issue["closedByPullRequestsReferences"] as? [String: Any],
              let nodes = references["nodes"] as? [Any] else { return nil }
        return nodes.compactMap { node in
            guard let object = node as? [String: Any], object["state"] as? String == "OPEN",
                  let owner = (object["repository"] as? [String: Any])?["nameWithOwner"] as? String,
                  owner.lowercased() == slug.lowercased(), var pr = githubPR(object) else { return nil }
            pr.closesTicket = true
            return pr
        }
    }

    static func gitlabMRList(_ text: String) -> [StartWorkPR] {
        StartWork.jsonObjects(text).compactMap(gitlabMR)
    }

    /// The issue's open closing MRs in project `slug`. GitLab's `closed_by`
    /// lists every state, and MRs of other projects.
    static func gitlabClosers(_ text: String, slug: String) -> [StartWorkPR] {
        StartWork.jsonObjects(text).compactMap { object in
            guard object["state"] as? String == "opened", var mr = gitlabMR(object),
                  URLComponents(string: mr.url)?.path.lowercased()
                    == "/\(slug.lowercased())/-/merge_requests/\(mr.number)" else { return nil }
            mr.closesTicket = true
            return mr
        }
    }

    private static func githubPR(_ object: [String: Any]) -> StartWorkPR? {
        guard let number = object["number"] as? Int, let head = object["headRefName"] as? String,
              let url = object["url"] as? String else { return nil }
        return StartWorkPR(
            number: number, title: object["title"] as? String ?? "", headRefName: head, url: url,
            isFromFork: object["isCrossRepository"] as? Bool ?? false)
    }

    private static func gitlabMR(_ object: [String: Any]) -> StartWorkPR? {
        guard let number = object["iid"] as? Int, let head = object["source_branch"] as? String,
              let url = object["web_url"] as? String else { return nil }
        let source = object["source_project_id"] as? Int, target = object["target_project_id"] as? Int
        return StartWorkPR(
            number: number, title: object["title"] as? String ?? "", headRefName: head, url: url,
            isFromFork: target != nil && source != target)
    }
}
