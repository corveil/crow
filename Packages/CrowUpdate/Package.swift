// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CrowUpdate",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CrowUpdate", targets: ["CrowUpdate"]),
    ],
    dependencies: [
        .package(path: "../CrowCore"),
        .package(path: "../CrowIPC"),
    ],
    targets: [
        .target(name: "CrowUpdate", dependencies: ["CrowCore", "CrowIPC"]),
        .testTarget(name: "CrowUpdateTests", dependencies: ["CrowUpdate", "CrowCore", "CrowIPC"]),
    ]
)
