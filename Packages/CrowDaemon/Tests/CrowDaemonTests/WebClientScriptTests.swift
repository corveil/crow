import Foundation
import Testing
@testable import CrowDaemon

/// Drift guards over the classic client scripts in `Resources/web` that no jsdom
/// test covers: the shared context-menu closer, the shared-browser purge, and
/// duplicate top-level function names. They came from the notification center's
/// reviews (PR #910) and outlived it.
@Suite struct WebClientScriptTests {
    /// Walk up to `Resources/web/<name>` and read it (the assets are `.copy`d, so
    /// the repo copy is the source of truth). Mirrors `WebTerminalAssetTests`.
    private static func webAsset(_ name: String) throws -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var found: URL?
        for _ in 0..<10 {
            let candidate = dir.appendingPathComponent(
                "Sources/CrowDaemon/Resources/web/\(name)")
            if FileManager.default.fileExists(atPath: candidate.path) {
                found = candidate
                break
            }
            dir = dir.deletingLastPathComponent()
        }
        let url = try #require(found, "could not locate Resources/web/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Every classic client script in `index.html` order (CROW-1155). Function
    /// greps follow the split; a collision across files is the same silent-win
    /// bug as two `function foo(` in the old monolith.
    private static func webClientJS(includingSettings: Bool = false) throws -> String {
        let names = includingSettings
            ? StaticAssets.uiJavaScriptFiles
            : StaticAssets.uiJavaScriptFiles.filter { $0 != "settings.js" && !$0.hasPrefix("settings-") }
        return try names.map { try webAsset($0) }.joined(separator: "\n")
    }

    /// The body of a top-level `function <name>(` … `\n}` block, so an assertion
    /// is about one handler rather than the whole file. Same shape as
    /// `WebTerminalAssetTests.functionBody`.
    private static func functionBody(_ name: String, in source: String) throws -> Substring {
        let start = try #require(source.range(of: "function \(name)("), "no \(name)")
        let rest = source[start.upperBound...]
        let end = try #require(rest.range(of: "\n}\n"), "unterminated \(name)")
        return rest[..<end.lowerBound]
    }

    /// The outside-click closer must be removable, not
    /// `{ once: true }`. A click inside a menu that stopPropagations never reaches
    /// document, so a once-listener stays armed with no menu on screen and the
    /// next open's click bubbles up and tears the fresh menu straight down. Every
    /// menu opener must arm through the shared helper, and closeContextMenu must
    /// remove the handle — so no site is left on the leaky pattern.
    @Test func outsideClickCloserIsRemovableNotOnce() throws {
        let source = try Self.webClientJS()
        #expect(
            !source.contains("closeContextMenu, { once: true }"),
            "no menu may arm the outside-click close as a leaky { once: true } listener")
        #expect(
            try Self.functionBody("closeContextMenu", in: source)
                .contains("removeEventListener('click', _ctxMenuCloser)"),
            "closeContextMenu must remove the armed outside-click listener")
        // Every left-click/anchored menu opener arms through the one helper.
        let arms = source.components(separatedBy: "armContextMenuClose();").count - 1
        #expect(arms >= 6, "all menu openers must arm via armContextMenuClose(); found \(arms)")
    }

    /// The sidebar cache holds session names, so both auth boundaries (logout
    /// and cookie death) must drop it, or the next user of a shared browser reads
    /// the previous user's workspace.
    @Test func authBoundariesPurgeTheSidebarCache() throws {
        let source = try Self.webClientJS()
        #expect(try Self.functionBody("clearSidebarCache", in: source).contains("removeItem(SIDEBAR_CACHE_KEY)"))
        for name in ["handleAuthOnDisconnect", "logOutOfWebSession"] {
            #expect(
                try Self.functionBody(name, in: source).contains("clearSidebarCache()"),
                "\(name) must purge the sidebar cache")
        }
    }

    /// The client is loaded as classic <script>s, so two top-level
    /// `function foo(` declarations in one scope don't error — the LATER one
    /// silently wins for every call. A second `relTime` once shipped that way.
    /// Guard the whole class: assert no duplicate top-level
    /// function names. (A per-function assertion can't catch it — `functionBody`
    /// matches the first declaration, i.e. the dead one.)
    @Test func noDuplicateTopLevelFunctionNames() throws {
        let source = try Self.webClientJS(includingSettings: true)
        var counts: [String: Int] = [:]
        for rawLine in source.split(separator: "\n", omittingEmptySubsequences: false) {
            // Top-level declarations start at column 0 — nested/method functions and
            // function expressions are indented or preceded by `= `/`(`.
            for prefix in ["function ", "async function "] where rawLine.hasPrefix(prefix) {
                let after = rawLine.dropFirst(prefix.count)
                guard let paren = after.firstIndex(of: "(") else { break }
                let name = after[..<paren]
                if !name.isEmpty,
                   name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }) {
                    counts[String(name), default: 0] += 1
                }
                break
            }
        }
        let dups = counts.filter { $0.value > 1 }.keys.sorted()
        #expect(
            dups.isEmpty,
            "duplicate top-level function name(s) across classic client scripts — in a classic <script> the later declaration silently wins for every call: \(dups)")
    }
}
