import Foundation
import Testing

/// crow#1875 review round 5: a Manager created with no `--runtime` takes the
/// Manager default. Before crowd's first host check answers, that default
/// waits for the check where it decides the runtime (a Codex Manager on the
/// SDK); otherwise "not checked yet" would read as "can't start", and the
/// Manager would get a terminal in place of the SDK its default names, which
/// only a `set-runtime` by hand would change (crow#1874).
///
/// `createManagerSession` itself is synchronous, so the wait is the caller's.
/// Each call in crowd and the engine therefore passes `runtime:` (it chose
/// one) or `sdkHost:` (it waited), or goes through
/// `createManagerSessionOnTheDefaultRuntime`, which does both. This reads the
/// sources, so a new caller that does neither fails here.
@Suite("Every Manager creation passes a runtime or a host check (crow#1875)")
struct ManagerCreationHostCheckTests {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    struct Call: CustomStringConvertible {
        let file: String
        let line: Int
        let arguments: String
        var description: String { "\(file):\(line)" }
    }

    /// Every `createManagerSession(` call (not its declarations) in `dirs`,
    /// with its argument list up to the matching `)`.
    static func calls(in dirs: [String]) throws -> [Call] {
        var out: [Call] = []
        let fm = FileManager.default
        for dir in dirs {
            let base = root.appendingPathComponent(dir)
            guard let files = fm.enumerator(atPath: base.path) else { continue }
            for case let relative as String in files where relative.hasSuffix(".swift") {
                let text = try String(contentsOf: base.appendingPathComponent(relative), encoding: .utf8)
                var search = text.startIndex..<text.endIndex
                while let hit = text.range(of: "createManagerSession(", range: search) {
                    search = hit.upperBound..<text.endIndex
                    let before = text[text.startIndex..<hit.lowerBound]
                    if before.hasSuffix("func ") { continue }
                    var depth = 1
                    var end = hit.upperBound
                    while end < text.endIndex, depth > 0 {
                        if text[end] == "(" { depth += 1 } else if text[end] == ")" { depth -= 1 }
                        end = text.index(after: end)
                    }
                    let line = before.filter { $0 == "\n" }.count + 1
                    out.append(Call(file: "\(dir)/\(relative)", line: line, arguments: String(text[hit.upperBound..<end])))
                }
            }
        }
        return out
    }

    @Test func everyCallPassesARuntimeOrAHostCheck() throws {
        let calls = try Self.calls(in: [
            "Packages/CrowDaemon/Sources/CrowDaemon", "Packages/CrowEngine/Sources/CrowEngine",
        ])
        // crowd's create-manager and start-work fallback, the job scheduler's
        // Manager job, and the engine's facade and default-runtime helper.
        #expect(calls.count >= 5, "found \(calls)")
        let unchecked = calls.filter { !$0.arguments.contains("runtime:") && !$0.arguments.contains("sdkHost:") }
        #expect(unchecked.isEmpty, """
            These create a Manager on the default runtime without waiting for crowd's first host check. \
            Pass `sdkHost:` from `sdkHostForNewManager(agentKind:)`, or call \
            `createManagerSessionOnTheDefaultRuntime`: \(unchecked)
            """)
    }
}
