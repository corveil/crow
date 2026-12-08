import Foundation

/// Detects whether the current process is a test runner, so code that would
/// otherwise touch the operator's live data can refuse or redirect (ADR 0012).
///
/// Covers the runners Crow's suites actually use:
///
/// - **swift-testing via SwiftPM** (`swift test` / `make test`, the path in
///   #764): the host executable is `swiftpm-testing-helper`; XCTest is *not*
///   linked and no XCTest env vars are set, so we key off the runner name.
/// - **XCTest / Xcode**: `XCTestCase` is linked into the test bundle, and the
///   host runs from an `.xctest` bundle with `XCTestConfigurationFilePath` set.
///
/// None of these signals are present in the shipping `crowd` / `crow` / app
/// binaries, so production is never gated. Lives in `CrowCore`, the bottom of
/// the package graph, so every package shares one detector.
public enum TestProcess {
    /// `true` when running under a Swift test runner.
    public static var isRunning: Bool {
        if NSClassFromString("XCTestCase") != nil { return true }
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil { return true }
        let arg0 = CommandLine.arguments.first
        let runnerNames: Set<String> = ["swiftpm-testing-helper", "xctest"]
        if let base = (arg0 as NSString?)?.lastPathComponent, runnerNames.contains(base) { return true }
        if runnerNames.contains(ProcessInfo.processInfo.processName) { return true }
        if arg0?.contains(".xctest") == true { return true }
        return false
    }

    /// A per-process scratch directory for state a test process must never
    /// write to its live location, e.g. `crow-test-<label>-<pid>` under
    /// `NSTemporaryDirectory()`. Not created here.
    public static func scratchDirectory(_ label: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "crow-test-\(label)-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }
}
