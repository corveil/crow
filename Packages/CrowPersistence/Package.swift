// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CrowPersistence",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CrowPersistence", targets: ["CrowPersistence"]),
    ],
    dependencies: [
        .package(path: "../CrowCore"),
    ],
    targets: [
        // System SQLite on both macOS and Linux, for the SDK runtime's event
        // store (CROW-1619).
        .systemLibrary(name: "CSQLite3", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "CrowPersistence", dependencies: ["CrowCore", "CSQLite3"]),
        .testTarget(name: "CrowPersistenceTests", dependencies: ["CrowPersistence", "CrowCore"]),
    ]
)
