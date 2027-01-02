import Foundation
import CrowAntigravity
import CrowCodex
import CrowCore
import CrowGrok
import CrowMuse

/// Resolves a prior agent's `harnessConversationID` to one on-disk transcript
/// file, using the same path formulas LogSync and `BackfillScanner` already
/// use (CROW-1314).
///
/// This is a pointer, not a transcript copy (ADR 0011). OpenCode is omitted
/// because its log is one shared `opencode.db`. Cursor is omitted because
/// `store.db` is a SQLite blob store — a plain read is not the conversation
/// (`CursorStore.messageLines` is what LogSync uploads). Copying those lines
/// into the brief would migrate the transcript, which this ADR refuses. A miss
/// returns nil so the handoff brief falls back to the pane's scrollback.
///
/// LogSync ships tagged Managers' transcripts through ``transcriptFile(kind:conversationID:cwd:)``
/// (CROW-1382): one file per conversation id, never a cwd guess.
public enum HarnessTranscriptLocator {
    struct Roots: Sendable {
        var claudeProjectsDir: String
        var grokSessionsDir: String
        var codexSessionsDir: String
        var antigravityBrainDir: String
        var museSessionsDir: String

        static var live: Roots {
            Roots(
                claudeProjectsDir: FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".claude/projects", isDirectory: true).path,
                grokSessionsDir: GrokHome.sessionsDir(),
                codexSessionsDir: CodexHome.sessionsDir(),
                antigravityBrainDir: AntigravityHome.brainDir(),
                museSessionsDir: MuseHome.sessionsDir()
            )
        }
    }

    static func path(
        kind: AgentKind,
        conversationID: String?,
        cwd: String,
        roots: Roots = .live,
        claudeProjects: ClaudeProjectListing? = nil
    ) -> String? {
        guard let id = safeComponent(conversationID) else { return nil }
        if kind == .claudeCode {
            return claudeFile(id: id, cwd: cwd, projectsDir: roots.claudeProjectsDir, listing: claudeProjects)
        }
        if kind == .grok {
            return grokFile(id: id, cwd: cwd, sessionsDir: roots.grokSessionsDir)
        }
        if kind == .antigravity {
            return regularFile(AntigravityHome.transcriptPath(
                conversationID: id, brainDir: roots.antigravityBrainDir))
        }
        if kind == .codex {
            return codexRollout(id: id, sessionsDir: roots.codexSessionsDir)
        }
        if kind == .muse {
            return museJournal(id: id, sessionsDir: roots.museSessionsDir)
        }
        // Cursor's `store.db` and OpenCode's shared database are not a
        // readable transcript for this conversation. The pane tail covers them.
        return nil
    }

    /// One conversation's transcript file and the format LogSync normalizes it
    /// as, or nil when the harness has no per-conversation file (Cursor,
    /// OpenCode) or the file is not on disk (CROW-1382).
    ///
    /// The Manager collector's lookup. It is keyed on the harness's own
    /// conversation id and never falls back to "newest file in the cwd" — that
    /// guess, which the chat view makes below, can pick a sibling conversation;
    /// harmless for a read-only view, wrong for an upload the server keeps
    /// forever. Formats match each harness's `logSources`: one Codex rollout or
    /// Muse journal is the `.logDir` case with a single file.
    public static func transcriptFile(
        kind: AgentKind, conversationID: String, cwd: String
    ) -> (path: String, format: AgentLogFormat)? {
        let format: AgentLogFormat
        switch kind {
        case .claudeCode, .grok, .antigravity: format = .jsonl
        case .codex, .muse: format = .logDir
        default: return nil
        }
        return path(kind: kind, conversationID: conversationID, cwd: cwd).map { ($0, format) }
    }

    /// A single path component: no separators, no `..`, no control characters.
    /// Rejects values that would escape the harness's log root.
    private static func safeComponent(_ raw: String?) -> String? {
        guard let id = HarnessConversationID.sanitize(raw) else { return nil }
        if id.count > 200 { return nil }
        if id == "." || id == ".." { return nil }
        if id.contains("/") || id.contains("\\") || id.contains("..") { return nil }
        return id
    }

    /// `<projects>/<slug(cwd)>/<id>.jsonl`, else `<id>.jsonl` in any other
    /// project folder: the order Claude Code itself searches when it resumes
    /// an id (2.1.223+).
    ///
    /// A conversation resumed from a new folder keeps appending to its
    /// transcript in the folder it started in, not the new cwd's: its new
    /// entries carry the new `cwd`, but the file stays where it was (measured
    /// on Claude Code 2.1.341, crow#1348). So after a session's cwd moves (the
    /// primary Manager moved to the development root), a lookup by the
    /// current cwd alone misses the conversation for good. The fallback is
    /// still keyed on the conversation's own id, never a guess.
    private static func claudeFile(
        id: String, cwd: String, projectsDir: String, listing: ClaudeProjectListing?
    ) -> String? {
        claudeFile(conversationID: id, inProjectOf: cwd, projectsDir: projectsDir)
            ?? claudeFileInAnyProject(id: id, projectsDir: projectsDir, listing: listing)
    }

    /// The transcript in the project folder of `cwd`, where it nearly always
    /// is. One stat.
    static func claudeFile(conversationID: String?, inProjectOf cwd: String, projectsDir: String) -> String? {
        let slug = AgentLogSource.posixPathSlug(cwd)
        guard let id = safeComponent(conversationID), !slug.isEmpty else { return nil }
        let dir = (projectsDir as NSString).appendingPathComponent(slug)
        return regularFile((dir as NSString).appendingPathComponent("\(id).jsonl"))
    }

    /// `<projects>/*/<id>.jsonl`, the most recently written when more than one
    /// project holds it. Nil when none does. Looks in every project folder, or
    /// only in those `listing` names.
    private static func claudeFileInAnyProject(
        id: String, projectsDir: String, listing: ClaudeProjectListing?
    ) -> String? {
        let fm = FileManager.default
        guard let projects = listing?.projects(holding: "\(id).jsonl")
            ?? (try? fm.contentsOfDirectory(atPath: projectsDir)) else { return nil }
        var newest: (path: String, modified: Date)?
        for project in projects {
            let dir = (projectsDir as NSString).appendingPathComponent(project)
            guard let file = regularFile((dir as NSString).appendingPathComponent("\(id).jsonl")) else { continue }
            let modified = (try? fm.attributesOfItem(atPath: file))?[.modificationDate] as? Date ?? .distantPast
            if newest.map({ modified > $0.modified }) ?? true { newest = (file, modified) }
        }
        return newest?.path
    }

    /// `<sessions>/<url-encoded-cwd>/<uuid>/chat_history.jsonl`.
    private static func grokFile(id: String, cwd: String, sessionsDir: String) -> String? {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let encoded = GrokSessionDir.encode(trimmed)
        var dir = (sessionsDir as NSString).appendingPathComponent(encoded)
        dir = (dir as NSString).appendingPathComponent(id)
        let file = (dir as NSString).appendingPathComponent("chat_history.jsonl")
        return regularFile(file)
    }

    /// `sessions/<YYYY>/<MM>/<DD>/rollout-<ts>-<uuid>.jsonl`. Days are walked
    /// newest-first so a live handoff stops at the recent file. Shared with the
    /// Manager's provider check (`CodexThreadProvider`, CROW-1409).
    private static func codexRollout(id: String, sessionsDir: String) -> String? {
        CodexRollout.path(conversationID: id, sessionsDir: sessionsDir)
    }

    /// `sessions/<YYYY>/<MM>/<DD>/<id>/session.jsonl`.
    private static func museJournal(id: String, sessionsDir: String) -> String? {
        walkDateTree(sessionsDir) { day in
            let file = day.appendingPathComponent(id).appendingPathComponent("session.jsonl")
            return regularFile(file.path)
        }
    }

    /// Visit `<root>/<YYYY>/<MM>/<DD>` newest-first (ISO date names sort
    /// lexicographically). Returns the first day `visit` resolves.
    private static func walkDateTree(_ root: String, visit: (URL) -> String?) -> String? {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else { return nil }
        guard let years = try? fm.contentsOfDirectory(
            at: rootURL, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return nil }
        for year in directories(years, descending: true) {
            guard let months = try? fm.contentsOfDirectory(
                at: year, includingPropertiesForKeys: [.isDirectoryKey]
            ) else { continue }
            for month in directories(months, descending: true) {
                guard let days = try? fm.contentsOfDirectory(
                    at: month, includingPropertiesForKeys: [.isDirectoryKey]
                ) else { continue }
                for day in directories(days, descending: true) {
                    if let hit = visit(day) { return hit }
                }
            }
        }
        return nil
    }

    private static func directories(_ urls: [URL], descending: Bool) -> [URL] {
        let dirs = urls.filter { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
        return dirs.sorted {
            descending
                ? $0.lastPathComponent > $1.lastPathComponent
                : $0.lastPathComponent < $1.lastPathComponent
        }
    }

    /// What is in Claude Code's project folders, read once for a caller that
    /// looks for many transcripts in one go. Finding one by id otherwise takes
    /// a stat in every project folder, and Claude Code deletes transcripts
    /// after 30 days by default, so an old session's search finds nothing and
    /// runs again each time.
    ///
    /// A snapshot: make one per sweep and don't keep it, or it hides the
    /// transcript of a session that starts later.
    final class ClaudeProjectListing {
        /// Searches that cost about as much as reading every folder once.
        static let worthItPast = 20

        private let projectsDir: String
        init(projectsDir: String) { self.projectsDir = projectsDir }

        /// Nil when the folder can't be read.
        private lazy var projects = try? FileManager.default.contentsOfDirectory(atPath: projectsDir)

        /// Where in `projects` each transcript name is, and the projects to
        /// look in whatever the name: those that couldn't be read, and those
        /// with a name outside ASCII. A Mac matches names whatever their case,
        /// by rules `lowercased()` only shares within ASCII ("ß" is "SS"). A
        /// name too many costs nothing: the caller checks each file anyway.
        private lazy var contents: (holders: [String: [Int]], always: [Int]) = {
            var holders: [String: [Int]] = [:], always: [Int] = []
            for (index, project) in (projects ?? []).enumerated() {
                let dir = (projectsDir as NSString).appendingPathComponent(project)
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir),
                      names.allSatisfy(Self.isASCII) else {
                    always.append(index)
                    continue
                }
                for name in names.lazy.map({ $0.lowercased() }) where name.hasSuffix(".jsonl") {
                    holders[name, default: []].append(index)
                }
            }
            return (holders, always)
        }()

        /// The projects that may hold `name`, in the folder's own order. Nil
        /// when this can't tell, and the caller has to look in all of them.
        func projects(holding name: String) -> [String]? {
            guard Self.isASCII(name), let projects else { return nil }
            return ((contents.holders[name.lowercased()] ?? []) + contents.always).sorted().map { projects[$0] }
        }

        private static func isASCII(_ name: String) -> Bool { name.utf8.allSatisfy { $0 < 0x80 } }
    }

    private static func regularFile(_ path: String) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return path
    }
}

// MARK: - Chat view

extension HarnessTranscriptLocator {
    /// The transcript the chat view tails, and how to parse it. Only harnesses
    /// `ChatTranscript` understands resolve; everything else is `nil`.
    ///
    /// Claude falls back to the newest `*.jsonl` in the cwd's project dir when
    /// no hook has reported a conversation id yet (a session launched before
    /// hooks fired, or a Manager). That guess can pick a sibling conversation
    /// that shares the cwd; the view is read-only, so a wrong guess shows the wrong
    /// history but cannot send anywhere new.
    static func chatSource(
        kind: AgentKind, conversationID: String?, cwd: String, roots: Roots = .live
    ) -> (path: String, format: ChatTranscriptFormat)? {
        switch kind {
        case .claudeCode:
            if let p = path(kind: kind, conversationID: conversationID, cwd: cwd, roots: roots) {
                return (p, .claude)
            }
            let slug = AgentLogSource.posixPathSlug(cwd)
            guard !slug.isEmpty else { return nil }
            let dir = URL(fileURLWithPath: roots.claudeProjectsDir).appendingPathComponent(slug, isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let newest = files.filter { $0.pathExtension == "jsonl" }.max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return da < db
            }
            return newest.map { ($0.path, .claude) }
        case .codex:
            return path(kind: kind, conversationID: conversationID, cwd: cwd, roots: roots).map { ($0, .codex) }
        default:
            return nil
        }
    }
}
