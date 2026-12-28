import Foundation

/// The prompts Crow types into a session when its PR needs something, kept as
/// Markdown in `Resources/AgentPrompts/` so they can be edited and tried
/// against `evals/field` without building Crow.
///
/// A template is written one sentence per line. ``render(_:_:)`` joins it into
/// the single line a terminal needs (see ``AutoRespondPrompts``), and fills in
/// `{{name}}`. Single braces are the agent's to fill in (`gh api
/// repos/{owner}/{repo}/…`) and stay as they are.
enum AgentPromptTemplate: String, CaseIterable {
    case changesRequested = "changes-requested"
    case checksFailing = "checks-failing"
    case selfReviewFailed = "self-review-failed"
    case rebaseConflicts = "merge-conflicts.rebase"
    case mergeConflicts = "merge-conflicts.merge"

    /// The values a template may name.
    struct Values {
        var url: String
        var number: Int?
        /// Failing check names, when known.
        var failing: [String] = []
        var headSha: String?

        fileprivate var byName: [String: String] {
            let shown = failing.prefix(5).joined(separator: ", ")
            let extra = failing.count > 5 ? " (+\(failing.count - 5) more)" : ""
            return [
                "pr": number.map { "PR #\($0)" } ?? "the PR",
                "url": url,
                "number": number.map(String.init) ?? "<number>",
                "failing": failing.isEmpty ? "" : " Failing checks: \(shown)\(extra).",
                "head": headSha.map { " on \($0.prefix(12))" } ?? "",
            ]
        }
    }

    /// The prompt for `gitlab` or GitHub: one line, ending in a newline.
    func render(gitlab: Bool, _ values: Values) -> String {
        let host = gitlab ? "gitlab" : "github"
        let text = Self.source("\(rawValue).\(host).md") ?? fallback
        return Self.fill(text, values.byName) + "\n"
    }

    /// The template file, as shipped. `self-review-failed` is GitHub only.
    static func source(_ file: String) -> String? {
        guard let dir = Bundle.module.url(forResource: "AgentPrompts", withExtension: nil) else { return nil }
        return try? String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
    }

    /// Joins the lines first, so a value is never reflowed, then fills each
    /// placeholder in one pass, so a value that holds `{{…}}` isn't filled again.
    static func fill(_ text: String, _ values: [String: String]) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.replacing(/\{\{(\w+)\}\}/) { match in
            // A check's name comes from the repo: keep it to one line.
            (values[String(match.1)] ?? String(match.0)).split(whereSeparator: \.isNewline).joined(separator: " ")
        }
    }

    /// Said when the resource is missing from the build.
    private var fallback: String {
        switch self {
        case .changesRequested, .selfReviewFailed:
            "A review of {{pr}} ({{url}}) requested changes. Read it, address every finding, and push."
        case .checksFailing:
            "CI checks are failing on {{pr}} ({{url}}).{{failing}} Find the cause and fix it, or report it."
        case .rebaseConflicts, .mergeConflicts:
            "{{pr}} ({{url}}) has merge conflicts with its base branch. Resolve them and push."
        }
    }
}
