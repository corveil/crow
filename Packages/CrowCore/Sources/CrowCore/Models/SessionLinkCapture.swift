import Foundation

/// Secondary links an SDK session's own replies point at (crow#1757).
///
/// When an `assistant_message` completes, crowd takes the http(s) URLs that
/// stand on their own line, or are the target of a markdown link, and keeps
/// them as the session's secondary links. Everything here is pure: the
/// extraction from one message's text, and the merge into the session's
/// links with its dedupe and cap. `SecondaryLinkCaptureService` in
/// CrowEngine applies the merge to `AppState` and `store.json`.
///
/// Deliberately narrow, so the list stays the pages a person would open:
/// nothing inside a fenced code block or an inline code span, no images
/// (`![alt](url)` is a badge or a screenshot), and no URL in the middle of a
/// sentence. Tool output is never scanned at all: the caller passes only
/// assistant messages, so the URLs in `curl` and `gh` output never land here.
public enum SessionLinkCapture {
    /// A link found in a message: the URL, and its markdown link text or,
    /// without one, its host and path.
    public struct Candidate: Equatable, Sendable {
        public var label: String
        public var url: String

        public init(label: String, url: String) {
            self.label = label
            self.url = url
        }
    }

    /// The most secondary links one session keeps. Past it, the oldest one
    /// that isn't pinned is dropped.
    public static let maxSecondaryLinks = 50
    /// A URL longer than this is not a page anyone posts by hand.
    static let maxURLLength = 2048
    /// A label longer than this is cut, with an ellipsis.
    static let maxLabelLength = 80

    // MARK: - Extraction

    /// The links in one assistant message, in order of first appearance,
    /// each URL once.
    public static func candidates(inAssistantText text: String) -> [Candidate] {
        var out: [Candidate] = []
        var seen = Set<String>()
        func add(_ candidate: Candidate) {
            let key = dedupeKey(candidate.url)
            guard seen.insert(key).inserted else { return }
            out.append(candidate)
        }
        var fence: Substring?
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // A fenced code block runs from a ``` or ~~~ line to the next line
            // that starts with the same fence.
            if let open = fence {
                if line.hasPrefix(open) { fence = nil }
                continue
            }
            if line.hasPrefix("```") { fence = "```"; continue }
            if line.hasPrefix("~~~") { fence = "~~~"; continue }
            // An indented code block: four spaces or a tab.
            if rawLine.hasPrefix("    ") || rawLine.hasPrefix("\t") { continue }

            let prose = removingInlineCode(line)
            let markdown = markdownLinks(in: prose)
            for link in markdown { add(link) }
            if markdown.isEmpty, let url = standaloneURL(prose) {
                add(Candidate(label: fallbackLabel(url), url: url))
            }
        }
        return out
    }

    /// A line that is nothing but a URL, give or take a list marker, a
    /// blockquote, emphasis, angle brackets and trailing punctuation.
    static func standaloneURL(_ line: String) -> String? {
        var s = Substring(line)
        // Blockquote and list markers: "> ", "- ", "* ", "+ ", "1. ", "1) ".
        while true {
            let before = s
            s = s.drop(while: { $0 == " " })
            if s.hasPrefix(">") { s = s.dropFirst() }
            for marker in ["- ", "* ", "+ "] where s.hasPrefix(marker) { s = s.dropFirst(marker.count) }
            if let digitsEnd = s.firstIndex(where: { !$0.isNumber }), digitsEnd != s.startIndex {
                let rest = s[digitsEnd...]
                if rest.hasPrefix(". ") || rest.hasPrefix(") ") { s = rest.dropFirst(2) }
            }
            if s == before { break }
        }
        var t = String(s).trimmingCharacters(in: .whitespaces)
        // Emphasis around the whole URL: **url**, *url*, _url_.
        for wrap in ["**", "__", "*", "_"] where t.hasPrefix(wrap) && t.hasSuffix(wrap) && t.count > wrap.count * 2 {
            t = String(t.dropFirst(wrap.count).dropLast(wrap.count))
        }
        if t.hasPrefix("<") && t.hasSuffix(">") { t = String(t.dropFirst().dropLast()) }
        while let last = t.last, ".,;:!?".contains(last) { t.removeLast() }
        // A closing parenthesis is part of the URL only when it has a match.
        while t.hasSuffix(")"), t.filter({ $0 == ")" }).count > t.filter({ $0 == "(" }).count {
            t.removeLast()
        }
        guard !t.contains(where: { $0.isWhitespace }) else { return nil }
        return validURL(t)
    }

    /// `[text](url)` links whose target is http(s). Images (`![alt](url)`)
    /// are skipped. A title after the URL (`[a](url "title")`) is dropped.
    static func markdownLinks(in line: String) -> [Candidate] {
        var out: [Candidate] = []
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            guard chars[i] == "[" else { i += 1; continue }
            let isImage = i > 0 && chars[i - 1] == "!"
            // The matching "]", allowing one level of nested brackets.
            var depth = 0
            var close: Int?
            var j = i
            while j < chars.count {
                if chars[j] == "[" { depth += 1 }
                if chars[j] == "]" { depth -= 1; if depth == 0 { close = j; break } }
                j += 1
            }
            guard let close, close + 1 < chars.count, chars[close + 1] == "(" else { i += 1; continue }
            // The matching ")", allowing balanced parentheses in the URL.
            var parens = 0
            var end: Int?
            var k = close + 1
            while k < chars.count {
                if chars[k] == "(" { parens += 1 }
                if chars[k] == ")" { parens -= 1; if parens == 0 { end = k; break } }
                k += 1
            }
            guard let end else { i += 1; continue }
            let text = String(chars[(i + 1)..<close])
            var target = String(chars[(close + 2)..<end]).trimmingCharacters(in: .whitespaces)
            if let space = target.firstIndex(where: { $0.isWhitespace }) { target = String(target[..<space]) }
            if target.hasPrefix("<") && target.hasSuffix(">") { target = String(target.dropFirst().dropLast()) }
            if !isImage, let url = validURL(target) {
                let label = cleanLabel(text)
                out.append(Candidate(label: label.isEmpty ? fallbackLabel(url) : truncated(label), url: url))
            }
            i = end + 1
        }
        return out
    }

    /// The line with every `inline code` span cut out.
    static func removingInlineCode(_ line: String) -> String {
        guard line.contains("`") else { return line }
        var out = ""
        var inCode = false
        for ch in line {
            if ch == "`" { inCode.toggle(); continue }
            if !inCode { out.append(ch) }
        }
        return out
    }

    /// The URL when it is an absolute http(s) URL with a host, else nil.
    static func validURL(_ raw: String) -> String? {
        let lower = raw.lowercased()
        guard !raw.isEmpty, raw.count <= maxURLLength,
              lower.hasPrefix("http://") || lower.hasPrefix("https://"),
              let components = URLComponents(string: raw),
              let host = components.host, !host.isEmpty
        else { return nil }
        return raw
    }

    /// Host and path, without the scheme, query or fragment: what a link
    /// without its own text is called.
    public static func fallbackLabel(_ url: String) -> String {
        guard let components = URLComponents(string: url), let host = components.host else {
            return truncated(url)
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        return truncated(host + path)
    }

    static func cleanLabel(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func truncated(_ s: String) -> String {
        s.count <= maxLabelLength ? s : String(s.prefix(maxLabelLength - 1)) + "…"
    }

    /// The form two URLs are compared in: scheme and host lowercased, the
    /// fragment and any trailing slash dropped.
    public static func dedupeKey(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed), components.host != nil else {
            return trimmed
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        var key = components.string ?? trimmed
        while key.hasSuffix("/") { key.removeLast() }
        return key
    }

    // MARK: - Merge

    /// What merging a message's candidates into a session's links did.
    public struct MergeResult: Sendable {
        /// The session's links after the merge, in the order they were added.
        public var links: [SessionLink]
        public var added: [SessionLink]
        /// Ids of the secondary links dropped to keep the cap.
        public var dropped: [UUID]
    }

    /// Add each candidate whose URL the session doesn't already have as a
    /// link of either kind, or as its ticket, as a secondary `custom` link.
    /// Then drop the oldest secondary links that aren't pinned until no more
    /// than `cap` are left.
    public static func merge(
        _ candidates: [Candidate],
        into links: [SessionLink],
        sessionID: UUID,
        ticketURL: String? = nil,
        cap: Int = maxSecondaryLinks
    ) -> MergeResult {
        var known = Set(links.map { dedupeKey($0.url) })
        if let ticketURL, !ticketURL.isEmpty { known.insert(dedupeKey(ticketURL)) }
        var result = links
        var added: [SessionLink] = []
        for candidate in candidates where known.insert(dedupeKey(candidate.url)).inserted {
            let link = SessionLink(
                sessionID: sessionID, label: candidate.label, url: candidate.url,
                linkType: .custom, role: .secondary)
            result.append(link)
            added.append(link)
        }
        let dropped = overCap(result, cap: cap)
        if !dropped.isEmpty {
            let gone = Set(dropped)
            result.removeAll { gone.contains($0.id) }
            added.removeAll { gone.contains($0.id) }
        }
        return MergeResult(links: result, added: added, dropped: dropped)
    }

    /// Ids of the oldest unpinned secondary links past `cap`. Pinned links
    /// are never dropped, so a session that pinned more than `cap` keeps them.
    public static func overCap(_ links: [SessionLink], cap: Int = maxSecondaryLinks) -> [UUID] {
        let secondary = links.filter(\.isSecondary)
        var excess = secondary.count - cap
        guard excess > 0 else { return [] }
        var out: [UUID] = []
        for link in secondary where !link.isPinned {
            guard excess > 0 else { break }
            out.append(link.id)
            excess -= 1
        }
        return out
    }
}
