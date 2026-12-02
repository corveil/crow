import Foundation
import Testing
import CrowCore
@testable import CrowEngine

/// CROW-1565 review: the pre-tag migration proves a window by the directory it
/// was started in, and an extra Manager's stored cwd moves out of the shared
/// dev root (CROW-1281) while its pre-tag window keeps running there.
@Suite("Legacy window start directories (CROW-1565)")
struct LegacyStartDirectoriesTests {
    private let devRoot = "/Users/x/devroot"

    @Test func relocatedExtraManagerAlsoAcceptsDevRoot() {
        let extra = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode)
        let identity = ManagerIdentity.directory(devRoot: devRoot, sessionID: extra.id)
        // Relocated in this rebuild: the pre-refresh cwd is the dev root.
        #expect(SessionSurfaceController.legacyStartDirectories(
            cwd: identity, cwdBeforeRefresh: devRoot, session: extra, devRoot: devRoot) == [devRoot])
        // Relocated on an earlier restart: the store already holds the identity dir.
        #expect(SessionSurfaceController.legacyStartDirectories(
            cwd: identity, cwdBeforeRefresh: identity, session: extra, devRoot: devRoot) == [devRoot])
    }

    @Test func primaryManagerAndWorkSessionsGetNoExtraDirectory() {
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: .claudeCode)
        #expect(SessionSurfaceController.legacyStartDirectories(
            cwd: devRoot, cwdBeforeRefresh: devRoot, session: primary, devRoot: devRoot).isEmpty)
        let work = Session(name: "crow-1", kind: .work, agentKind: .claudeCode)
        #expect(SessionSurfaceController.legacyStartDirectories(
            cwd: "/wt/crow-1", cwdBeforeRefresh: "/wt/crow-1", session: work, devRoot: devRoot).isEmpty)
    }

    @Test func extraManagerInItsOwnDirectoryGetsNoDevRoot() {
        // A cwd that is not where relocation sends this Manager (another
        // Manager's identity dir, or a workspace dir) never accepts the root.
        let extra = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode)
        let other = ManagerIdentity.directory(devRoot: devRoot, sessionID: UUID())
        #expect(SessionSurfaceController.legacyStartDirectories(
            cwd: other, cwdBeforeRefresh: other, session: extra, devRoot: devRoot).isEmpty)
        #expect(SessionSurfaceController.legacyStartDirectories(
            cwd: "/Users/x/devroot/corveil", cwdBeforeRefresh: nil, session: extra, devRoot: nil).isEmpty)
    }
}
