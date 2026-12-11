import Foundation
import Testing
import CrowCore
@testable import CrowEngine

// #1709: a shared fresh-Manager job's state at `refs/crow/state/<job>`, saved
// and restored through two clones of one bare repo in a temp directory
// (ADR 0012).

private func twoClones(_ label: String) async throws -> (root: URL, a: String, b: String) {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("crow-1709-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let bare = root.appendingPathComponent("remote.git").path
    let a = root.appendingPathComponent("a").path
    let b = root.appendingPathComponent("b").path
    for args in [["git", "init", "--bare", "--quiet", bare],
                 ["git", "clone", "--quiet", bare, a],
                 ["git", "clone", "--quiet", bare, b]] {
        let result = try await GitResult.run(args, stdin: nil, timeout: 30)
        #expect(result.ok, "\(args.joined(separator: " ")): \(result.message)")
    }
    return (root, a, b)
}

/// Run git in `repo` and return its trimmed stdout, recording a failure.
@discardableResult
private func git(_ repo: String, _ args: [String], stdin: Data? = nil) async throws -> String {
    let result = try await GitResult.run(["git", "-C", repo] + args, stdin: stdin, timeout: 30)
    #expect(result.ok, "git \(args.joined(separator: " ")): \(result.message)")
    return result.trimmed
}

/// Push a hand-made state commit whose tree has one entry, the way a person
/// (or another tool) with push access could.
private func pushHandMadeState(
    _ repo: String, jobID: UUID, mode: String, path: String, content: Data
) async throws {
    let blob = try await git(repo, ["hash-object", "-w", "--stdin"], stdin: content)
    let tree = try await git(repo, ["mktree", "-z"], stdin: Data("\(mode) blob \(blob)\t\(path)\0".utf8))
    let commit = try await git(repo, ["commit-tree", tree, "-m", "hand-made"])
    try await git(repo, ["push", "--quiet", "origin", "\(commit):\(SharedJobRefs.state(jobID: jobID))"])
}

private func data(_ text: String) -> Data { Data(text.utf8) }

@Suite(.serialized) struct GitSharedJobStateTests {
    @Test func aSavedStateRestoresOnTheOtherClone() async throws {
        let (root, a, b) = try await twoClones("state-round-trip")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeA = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let storeB = GitSharedJobStore(repoPath: b, machine: "machine-b")
        let id = UUID()
        #expect(try await storeB.loadState(jobID: id) == nil)

        let files: [String: Data] = [
            "backlog-brief/crow/artifact-url": data("https://claude.ai/artifact/1\n"),
            "backlog-brief/crow/current-round": data("r1\n"),
            "backlog-brief/crow/rounds/r1/cards.json": data("[{\"id\":1}]"),
            "top": Data([0, 1, 2, 255]),
        ]
        let version = try await storeA.saveState(jobID: id, jobName: "Backlog brief", files: files, expected: nil)

        let restored = try #require(try await storeB.loadState(jobID: id))
        #expect(restored.version == version)
        #expect(restored.files == files)
        // The state's ref is lower-case under refs/crow/state, and its commit
        // says who saved it.
        let ref = "refs/crow/state/" + id.uuidString.lowercased()
        #expect(try await git(a, ["ls-remote", "origin", ref]).hasPrefix(version))
        let subject = try await git(a, ["log", "-1", "--format=%s", version])
        #expect(subject.hasPrefix("crow: "))
        #expect(subject.hasSuffix("on machine-a saved the state of Backlog brief"))
    }

    @Test func eachSaveIsAChildOfTheOneItReplaced() async throws {
        let (root, a, b) = try await twoClones("state-history")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeA = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let storeB = GitSharedJobStore(repoPath: b, machine: "machine-b")
        let id = UUID()
        let first = try await storeA.saveState(jobID: id, jobName: "j", files: ["round": data("1")], expected: nil)
        let restored = try #require(try await storeB.loadState(jobID: id))
        let second = try await storeB.saveState(
            jobID: id, jobName: "j", files: ["round": data("2")], expected: restored.version)

        #expect(second != first)
        #expect(try await git(b, ["rev-parse", second + "^"]) == first)
        #expect(try await storeA.loadState(jobID: id)?.files == ["round": data("2")])
    }

    @Test func unchangedFilesPushNothing() async throws {
        let (root, a, _) = try await twoClones("state-unchanged")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let id = UUID()
        let files = ["a/b": data("1"), "c": data("2")]
        let version = try await store.saveState(jobID: id, jobName: "j", files: files, expected: nil)

        let again = try await store.saveState(jobID: id, jobName: "j", files: files, expected: version)

        #expect(again == version)
        let ref = "refs/crow/state/" + id.uuidString.lowercased()
        #expect(try await git(a, ["ls-remote", "origin", ref]).hasPrefix(version))
    }

    /// Two runs restored the same version; the second to save loses, and the
    /// first one's state stays.
    @Test func aSaveOverAStaleVersionIsAConflict() async throws {
        let (root, a, b) = try await twoClones("state-conflict")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeA = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let storeB = GitSharedJobStore(repoPath: b, machine: "machine-b")
        let id = UUID()
        let base = try await storeA.saveState(jobID: id, jobName: "j", files: ["round": data("1")], expected: nil)
        _ = try #require(try await storeB.loadState(jobID: id))

        let winner = try await storeB.saveState(jobID: id, jobName: "j", files: ["round": data("2-b")], expected: base)
        await #expect {
            _ = try await storeA.saveState(jobID: id, jobName: "j", files: ["round": data("2-a")], expected: base)
        } throws: { error in
            guard case .conflict = error as? SharedJobStoreError else { return false }
            return true
        }
        // A first save over a state that already exists loses the same way.
        await #expect {
            _ = try await storeA.saveState(jobID: id, jobName: "j", files: ["round": data("x")], expected: nil)
        } throws: { error in
            guard case .conflict = error as? SharedJobStoreError else { return false }
            return true
        }

        let state = try #require(try await storeA.loadState(jobID: id))
        #expect(state.version == winner)
        #expect(state.files == ["round": data("2-b")])
    }

    @Test func aSaveOverTheCapsPushesNothing() async throws {
        let (root, a, _) = try await twoClones("state-caps")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = GitSharedJobStore(repoPath: a, machine: "machine-a")
        let id = UUID()
        let big = Data(count: JobStateFiles.maxFileBytes + 1)

        await #expect(throws: JobStateError.fileTooLarge(path: "big", bytes: big.count)) {
            _ = try await store.saveState(jobID: id, jobName: "j", files: ["big": big], expected: nil)
        }
        await #expect(throws: JobStateError.unsafePath("../escape")) {
            _ = try await store.saveState(jobID: id, jobName: "j", files: ["../escape": data("x")], expected: nil)
        }
        #expect(try await store.loadState(jobID: id) == nil)
    }

    /// A state ref pushed by hand is checked before it is restored: no
    /// symlink, nothing over the caps, no path outside the directory.
    @Test func aHandPushedStateThatBreaksTheRulesIsNotRestored() async throws {
        let (root, a, b) = try await twoClones("state-hand-made")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = GitSharedJobStore(repoPath: b, machine: "machine-b")

        let symlink = UUID()
        try await pushHandMadeState(a, jobID: symlink, mode: "120000", path: "link", content: data("/etc/passwd"))
        await #expect(throws: JobStateError.notAFile("link")) {
            _ = try await store.loadState(jobID: symlink)
        }

        let oversized = UUID()
        let big = Data(count: JobStateFiles.maxFileBytes + 1)
        try await pushHandMadeState(a, jobID: oversized, mode: "100644", path: "big", content: big)
        await #expect(throws: JobStateError.fileTooLarge(path: "big", bytes: big.count)) {
            _ = try await store.loadState(jobID: oversized)
        }

        let executable = UUID()
        try await pushHandMadeState(a, jobID: executable, mode: "100755", path: "run.sh", content: data("#!/bin/sh\n"))
        #expect(try await store.loadState(jobID: executable)?.files == ["run.sh": data("#!/bin/sh\n")])
    }

    @Test func anUnreachableRemoteFailsTheRestore() async throws {
        let (root, a, _) = try await twoClones("state-offline")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("remote.git"))
        let store = GitSharedJobStore(repoPath: a, machine: "machine-a")
        await #expect(throws: SharedJobStoreError.self) {
            _ = try await store.loadState(jobID: UUID())
        }
    }
}
