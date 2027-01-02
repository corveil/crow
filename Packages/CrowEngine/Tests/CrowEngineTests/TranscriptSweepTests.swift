import CrowCore
import Foundation
import Testing
@testable import CrowEngine

/// `list-sessions` looks for every session's transcript in one sweep. A sweep
/// that has to search for many reads Claude Code's project folders once, and
/// must find what a search per session finds.
@Suite("Transcript sweep")
struct TranscriptSweepTests {
    private typealias Report = SessionContextReport
    private typealias Listing = HarnessTranscriptLocator.ClaudeProjectListing

    private struct Random {
        private var state: UInt64
        init(seed: Int) { state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func callAsFunction(_ below: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(below))
        }
    }

    private static func roots(_ dir: URL) -> HarnessTranscriptLocator.Roots {
        HarnessTranscriptLocator.Roots(
            claudeProjectsDir: dir.appendingPathComponent("claude").path,
            grokSessionsDir: dir.appendingPathComponent("grok").path,
            codexSessionsDir: dir.appendingPathComponent("codex").path,
            antigravityBrainDir: dir.appendingPathComponent("agy").path,
            museSessionsDir: dir.appendingPathComponent("muse").path)
    }

    private static func source(_ id: String, cwd: String = "/gone") -> Report.Source {
        Report.Source(sessionID: UUID(), agentKind: .claudeCode, conversationID: id, cwd: cwd)
    }

    private static func write(_ tokens: Int, to file: URL, modified: Date? = nil) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = #"{"type":"assistant","timestamp":"2026-11-20T10:00:00.000Z","message":{"model":"claude-opus-5-5","content":[],"usage":{"input_tokens":\#(tokens)}}}"#
        try Data((line + "\n").utf8).write(to: file)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
    }

    private static func withTemporaryFolder(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-sweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try body(dir)
    }

    /// Random project folders: the same id in several of them, times that tie,
    /// a folder named like a transcript, a link to one, a stray file, names in
    /// another case.
    @Test func aListedSearchMatchesASearchPerSession() throws {
        var found = 0, several = 0
        for seed in 0..<40 {
            try Self.withTemporaryFolder { dir in
                var random = Random(seed: seed)
                let roots = Self.roots(dir)
                let projects = URL(fileURLWithPath: roots.claudeProjectsDir)
                try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
                try Data().write(to: projects.appendingPathComponent(".DS_Store"))
                let ids = (0..<8).map { "conv-\($0)" }
                var copies: [String: Int] = [:]
                for project in 0..<(2 + random(5)) {
                    let folder = projects.appendingPathComponent("-work-\(project)")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    for id in ids where random(3) == 0 {
                        let name = random(4) == 0 ? id.uppercased() : id
                        let file = folder.appendingPathComponent("\(name).jsonl")
                        switch random(6) {
                        case 0: try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
                        case 1:
                            let target = dir.appendingPathComponent("elsewhere-\(project)-\(id)")
                            try Self.write(1, to: target)
                            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
                        default:
                            try Self.write(1, to: file, modified: Date(timeIntervalSince1970: Double(1 + random(2))))
                            copies[id, default: 0] += 1
                        }
                    }
                }
                let listing = Listing(projectsDir: roots.claudeProjectsDir)
                for id in ids + ["conv-none", "CONV-1"] {
                    for cwd in ["/gone", "/work/0"] {
                        let each = Report.locate(Self.source(id, cwd: cwd), roots: roots)
                        let listed = Report.locate(Self.source(id, cwd: cwd), roots: roots, claudeProjects: listing)
                        #expect(listed == each, "seed \(seed), \(id) from \(cwd)")
                        if each != nil { found += 1 }
                    }
                }
                several += copies.values.filter { $0 > 1 }.count
            }
        }
        #expect(found > 200 && several > 20, "too little to prove anything: \(found) found, \(several) in several")
    }

    /// Names a Mac takes for the same file although `lowercased()` tells them
    /// apart, and a project folder that is a link. Where the disk tells two
    /// names apart (Linux), neither search may find the file.
    @Test(arguments: [
        ("conv.JSONL", "conv"), ("CONV.jsonl", "conv"), ("conv.jsonl", "CONV"),
        ("caf\u{e9}.jsonl", "cafe\u{301}"), ("CAF\u{c9}.jsonl", "cafe\u{301}"),
        ("stra\u{df}e.jsonl", "STRASSE"), ("strasse.jsonl", "STRA\u{df}E"),
        ("\u{3c2}.jsonl", "\u{3c3}"), ("\u{17f}x.jsonl", "sx"), ("sx.jsonl", "\u{17f}x"),
        ("\u{fb01}.jsonl", "fi"), ("fi.jsonl", "\u{fb01}"),
    ])
    func aNameMatchesAsTheDiskMatchesIt(onDisk: String, id: String) throws {
        try Self.withTemporaryFolder { dir in
            let roots = Self.roots(dir)
            let projects = URL(fileURLWithPath: roots.claudeProjectsDir)
            try Self.write(1, to: projects.appendingPathComponent("-work-a/other.jsonl"))
            let elsewhere = dir.appendingPathComponent("elsewhere")
            try Self.write(1, to: elsewhere.appendingPathComponent(onDisk))
            try FileManager.default.createSymbolicLink(
                at: projects.appendingPathComponent("-work-b"), withDestinationURL: elsewhere)
            let listing = Listing(projectsDir: roots.claudeProjectsDir)
            let listed = Report.locate(Self.source(id), roots: roots, claudeProjects: listing)
            #expect(listed == Report.locate(Self.source(id), roots: roots))
            #expect((listed != nil) == FileManager.default.fileExists(
                atPath: elsewhere.appendingPathComponent("\(id).jsonl").path))
        }
    }

    /// A sweep that lists Claude Code's folders finds Codex's transcripts where
    /// it always did, and no Claude Code transcript answers for a Codex id.
    @Test func codexSessionsResolveInAListedSweep() throws {
        try Self.withTemporaryFolder { dir in
            let roots = Self.roots(dir)
            let id = "0199a213-81c0-7800-8aa1-bbab2a035a53", other = "0199a213-81c0-7800-8aa1-bbab2a035a54"
            let rollout = URL(fileURLWithPath: roots.codexSessionsDir)
                .appendingPathComponent("2026/11/20/rollout-2026-11-20T10-00-00-\(id).jsonl")
            try FileManager.default.createDirectory(
                at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
            let line = #"{"timestamp":"2026-11-20T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":5,"output_tokens":1,"total_tokens":6},"model_context_window":1000}}}"#
            try Data((line + "\n").utf8).write(to: rollout)
            let projects = URL(fileURLWithPath: roots.claudeProjectsDir)
            for name in [id, other, "moved"] {
                try Self.write(7, to: projects.appendingPathComponent("-work-a/\(name).jsonl"))
            }
            func codex(_ id: String) -> Report.Source {
                Report.Source(sessionID: UUID(), agentKind: .codex, conversationID: id, cwd: "/gone")
            }
            let gone = (0..<(Listing.worthItPast * 2)).map { Self.source("gone-\($0)") }
            let sources = gone + [codex(id), codex(other), Self.source("moved")]
            let swept = Report.snapshots(for: sources, roots: roots, cache: ContextSnapshotCache())
            for source in sources {
                let alone = Report.snapshot(for: source, roots: roots, cache: ContextSnapshotCache())
                #expect(swept[source.sessionID]?.1 == alone?.1)
                #expect(swept[source.sessionID]?.0.tokens == alone?.0.tokens)
            }
            #expect(swept.count == 2)
        }
    }

    /// Nothing outlives a sweep: a transcript that appears is in the next one.
    @Test func aTranscriptThatAppearsIsInTheNextSweep() throws {
        try Self.withTemporaryFolder { dir in
            let roots = Self.roots(dir), cache = ContextSnapshotCache()
            let projects = URL(fileURLWithPath: roots.claudeProjectsDir)
            try Self.write(7, to: projects.appendingPathComponent("-work-a/here.jsonl"))
            let gone = (0..<(Listing.worthItPast * 2)).map { Self.source("gone-\($0)") }
            let here = Self.source("here"), new = Self.source("new")
            func sweep() -> [UUID: Int?] {
                Report.snapshots(for: gone + [here, new], roots: roots, cache: cache).mapValues(\.0.tokens)
            }

            #expect(sweep() == [here.sessionID: 7])
            let file = projects.appendingPathComponent("-work-b/new.jsonl")
            try Self.write(8, to: file)
            #expect(sweep() == [here.sessionID: 7, new.sessionID: 8])
            // Claude Code cleaned it up, and the agent was resumed elsewhere.
            try FileManager.default.removeItem(at: file)
            #expect(sweep() == [here.sessionID: 7])
            try Self.write(9, to: projects.appendingPathComponent("-work-c/new.jsonl"))
            #expect(sweep() == [here.sessionID: 7, new.sessionID: 9])
        }
    }

    /// Dropping what it knows in the middle of a sweep would make every sweep
    /// read every transcript again.
    @Test func theCacheHoldsAThousandSessions() {
        let cache = ContextSnapshotCache()
        for n in 0..<1_000 { cache.remember(.init(path: "/t/\(n).jsonl", format: .claude), for: "\(n)") }
        #expect((0..<1_000).allSatisfy { cache.located("\($0)") != nil })
    }

    /// A folder that can't be listed is still searched, as it always was.
    @Test(.enabled(if: getuid() != 0, "root can list any folder"))
    func aFolderThatCannotBeListedIsSearched() throws {
        try Self.withTemporaryFolder { dir in
            let roots = Self.roots(dir)
            let folder = URL(fileURLWithPath: roots.claudeProjectsDir).appendingPathComponent("-work-a")
            try Self.write(7, to: folder.appendingPathComponent("here.jsonl"))
            try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            let listing = Listing(projectsDir: roots.claudeProjectsDir)
            let located = try #require(Report.locate(Self.source("here"), roots: roots, claudeProjects: listing))
            #expect(located == Report.locate(Self.source("here"), roots: roots))
        }
    }
}
