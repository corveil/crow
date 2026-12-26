// swift-tools-version: 6.0
import PackageDescription

// CrowEngine — the headless session/engine layer extracted out of the macOS app
// (CROW-581 headless-engine migration). Both the AppKit `Crow` app and the
// `crowd` daemon can host this package; it links no AppKit/SwiftUI. Host-only
// actions (clipboard, open-in-editor, notifications) go through `HostBridge`.
let package = Package(
    name: "CrowEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CrowEngine", targets: ["CrowEngine"]),
    ],
    dependencies: [
        .package(path: "../CrowCore"),
        .package(path: "../CrowPersistence"),
        .package(path: "../CrowGit"),
        .package(path: "../CrowProvider"),
        .package(path: "../CrowTerminal"),
        .package(path: "../CrowClaude"),
        .package(path: "../CrowIPC"),
        // `CrowCodex` (Codex `notify` bridge) and `CrowCursor` (Jira MCP bridge)
        // are linked by the library target below; only `CrowOpenCode` stays
        // test-only (ManagerMigrationTests registers all agents).
        .package(path: "../CrowCodex"),
        .package(path: "../CrowCursor"),
        .package(path: "../CrowOpenCode"),
        // `CrowGrok` (Grok Build trust seeder + hook writer) linked by the
        // library target below. `CrowAntigravity` / `CrowMuse` (Jira MCP
        // bridges, CROW-1207 / CROW-1209) same launch-gated posture as Cursor/Grok.
        .package(path: "../CrowGrok"),
        .package(path: "../CrowAntigravity"),
        .package(path: "../CrowMuse"),
    ],
    targets: [
        .target(
            name: "CrowEngine",
            dependencies: [
                "CrowCore",
                "CrowPersistence",
                "CrowGit",
                "CrowProvider",
                "CrowTerminal",
                "CrowClaude",
                "CrowCodex",
                "CrowCursor",
                "CrowGrok",
                "CrowAntigravity",
                "CrowMuse",
                "CrowIPC",
            ],
            // The Manager context and the on-demand `crow-cli` skill (CROW-1443).
            // One source for dev builds and the shipped app: SwiftPM copies it
            // into CrowEngine_CrowEngine.bundle, which the sidecar staging picks
            // up with every other `*.bundle`.
            resources: [.copy("Resources/ManagerContext"), .copy("Resources/AgentPrompts")]
        ),
        .testTarget(
            name: "CrowEngineTests",
            dependencies: [
                "CrowEngine",
                "CrowCore",
                "CrowPersistence",
                "CrowGit",
                "CrowProvider",
                "CrowTerminal",
                "CrowClaude",
                "CrowIPC",
                "CrowCodex",
                "CrowCursor",
                "CrowOpenCode",
                "CrowGrok",
                "CrowAntigravity",
                "CrowMuse",
            ]
        ),
    ]
)
