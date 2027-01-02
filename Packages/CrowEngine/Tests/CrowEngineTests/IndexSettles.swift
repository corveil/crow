import Foundation
import Testing
@testable import CrowGit

/// Give `clone` a git hook that puts a new index in the last moment of `file`'s
/// second. Without ``FreshGitIndex`` it then stays in that second, whenever the
/// test ran.
func keepIndexInTheSecond(of file: String, hook: String, in clone: String) throws {
    let path = "\(clone)/.git/hooks/\(hook)"
    try Data("""
        #!/bin/sh
        touch -d "$(date -r \(file) +%Y-%m-%dT%H:%M:%S).9999" "$(git rev-parse --git-path index)"

        """.utf8).write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
}

/// Whether the checkout's index gets a later second than `file`. Waits for it,
/// at most 10 s.
func indexSettles(_ checkout: String, after file: String) async throws -> Bool {
    let index = try #require(FreshGitIndex.indexPath(checkout: checkout))
    func second(_ path: String) throws -> Int {
        let date = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        return Int(try #require(date).timeIntervalSince1970)
    }
    for _ in 0..<200 {
        if try second(index) > second("\(checkout)/\(file)") { return true }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
    return false
}
