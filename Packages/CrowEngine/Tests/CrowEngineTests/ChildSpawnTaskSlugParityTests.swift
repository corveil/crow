import Foundation
import Testing
@testable import CrowEngine

/// crow#1834: the web draft names the session a start will make (to tell its
/// own session from another start's) with a port of `ChildSpawn.taskSlug`,
/// `quickSpawnTaskSlug` in quick-spawn.js. Both are checked against one file,
/// `Packages/CrowDaemon/web-tests/fixtures/task-slugs.json`, here and in
/// quick-spawn.test.js, so a change to crowd's rule that the port misses fails
/// one of them.
@Suite("Spawn child: task slugs match the web draft's (crow#1834)")
struct ChildSpawnTaskSlugParityTests {
    private struct Fixture: Decodable {
        struct Case: Decodable { let task: String; let slug: String }
        let cases: [Case]
    }

    @Test func everyFixtureTaskGetsItsSlug() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent(
            "Packages/CrowDaemon/web-tests/fixtures/task-slugs.json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        #expect(fixture.cases.count >= 10)
        for item in fixture.cases {
            #expect(ChildSpawn.taskSlug(item.task) == item.slug, "\(item.task)")
        }
    }
}
