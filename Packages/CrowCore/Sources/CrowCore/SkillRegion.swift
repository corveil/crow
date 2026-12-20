import Foundation

/// A block of a bundled skill that Crow renders when it installs the skill
/// (CROW-1814).
///
/// The skill file carries Crow's default text between two HTML-comment
/// markers on their own lines:
///
/// ```
/// <!-- crow:review-verdict-rule -->
/// Verdict rule — …
/// <!-- /crow:review-verdict-rule -->
/// ```
///
/// A copy loaded straight from the repo (the Claude Code plugin) reads the
/// default, with nothing left to fill in. Crow replaces the whole region,
/// markers included, with its own rendering (a workspace's verdict policy, for
/// example), so what it writes is exactly what a `{{…}}` placeholder on that
/// line used to expand to.
public struct SkillRegion: Sendable, Equatable {
    public let name: String

    public init(name: String) {
        self.name = name
    }

    /// The opening marker line, without its newline.
    public var open: String { "<!-- crow:\(name) -->" }

    /// The closing marker line, without its newline.
    public var close: String { "<!-- /crow:\(name) -->" }

    /// The text between the markers in `body` (the default the skill ships),
    /// without the newline before the closing marker. `nil` when `body` holds
    /// no complete region.
    public func content(in body: String) -> String? {
        guard let range = bounds(in: body, from: body.startIndex) else { return nil }
        return String(body[range.content])
    }

    /// Replace every region in `body`, markers included, with `text`. The
    /// newline after the closing marker stays, as the newline after a
    /// placeholder line did. Idempotent: a body with no region passes through
    /// unchanged, and so does an opening marker with no closing one.
    public func replace(in body: String, with text: String) -> String {
        var result = body
        var from = result.startIndex
        while let range = bounds(in: result, from: from) {
            let start = result.distance(from: result.startIndex, to: range.whole.lowerBound)
            result.replaceSubrange(range.whole, with: text)
            from = result.index(result.startIndex, offsetBy: start + text.count)
        }
        return result
    }

    /// The whole region (open marker through close marker) and its content.
    private func bounds(
        in body: String, from: String.Index
    ) -> (whole: Range<String.Index>, content: Range<String.Index>)? {
        guard let openRange = body.range(of: open + "\n", range: from..<body.endIndex),
              let closeRange = body.range(of: "\n" + close, range: openRange.upperBound..<body.endIndex)
        else { return nil }
        return (openRange.lowerBound..<closeRange.upperBound, openRange.upperBound..<closeRange.lowerBound)
    }
}
