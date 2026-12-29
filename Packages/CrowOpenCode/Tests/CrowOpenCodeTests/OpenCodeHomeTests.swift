import Foundation
import Testing
@testable import CrowOpenCode

@Suite struct OpenCodeHomeTests {
    @Test func defaultsToLocalShareWhenXDGUnset() {
        let dir = OpenCodeHome.dataDir(environment: [:])
        #expect(dir.hasSuffix("/.local/share/opencode"))
        #expect(!dir.hasPrefix("~")) // tilde expanded
    }

    @Test func honorsXDGDataHome() {
        let env = ["XDG_DATA_HOME": "/custom/xdg"]
        #expect(OpenCodeHome.dataDir(environment: env) == "/custom/xdg/opencode")
        #expect(OpenCodeHome.databasePath(environment: env) == "/custom/xdg/opencode/opencode.db")
    }

    @Test func emptyXDGDataHomeTreatedAsUnset() {
        // An empty `XDG_DATA_HOME=` must fall through to ~/.local/share, never a
        // relative `opencode` path (XDG spec + parity with LaunchScaffold).
        let dir = OpenCodeHome.dataDir(environment: ["XDG_DATA_HOME": ""])
        #expect(dir.hasSuffix("/.local/share/opencode"))
    }

    @Test func databasePathComposesUnderDataDir() {
        let env = ["XDG_DATA_HOME": "/x"]
        #expect(OpenCodeHome.databasePath(environment: env)
                == (OpenCodeHome.dataDir(environment: env) as NSString).appendingPathComponent("opencode.db"))
    }

    // MARK: Crow's own database (crow#2038)

    @Test func crowsDatabaseIsWhereTheRunnerPutsIt() throws {
        #expect(OpenCodeHome.crowDatabasePath(environment: ["HOME": "/home/jane", "XDG_DATA_HOME": "/home/jane/data"])
                == "/home/jane/.local/share/crow/opencode/crow.db")
        #expect(OpenCodeHome.crowDatabasePath(environment: ["HOME": "/home/jane", "CROW_OPENCODE_DATA": "/elsewhere"])
                == "/elsewhere/crow.db")
        // Relative: the runner ignores it, and so does this.
        #expect(OpenCodeHome.crowDatabasePath(environment: ["HOME": "/home/jane", "CROW_OPENCODE_DATA": "here"])
                == "/home/jane/.local/share/crow/opencode/crow.db")
        #expect(OpenCodeHome.crowDatabasePath(environment: [:]).hasPrefix("/"))

        // The runner's own rule, in another language: change both or neither.
        let runner = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("CrowDaemon/agent-runtime/opencode-server.mjs"),
            encoding: .utf8)
        #expect(runner.contains("export const OPENCODE_DATA_ENV = 'CROW_OPENCODE_DATA';"))
        #expect(runner.contains("isAbsolute(named) ? named : join(env.HOME || homedir(), '.local', 'share', 'crow', 'opencode')"))
        #expect(runner.contains("db: join(root, 'crow.db')"))
    }
}
