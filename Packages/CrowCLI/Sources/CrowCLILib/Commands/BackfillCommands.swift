import ArgumentParser
import CrowIPC
import Foundation

// `crow backfill` (CROW-1075): the historical session backfill. Captures the
// coding-session transcripts already on disk — sessions that predate the live
// upload path or were reaped from Crow's store — and uploads them as real,
// fully-linked Corveil session artifacts, reconstructing the workspace / repo /
// ticket a live run would have carried.
//
// Claude Code, Codex, Grok Build, Cursor, OpenCode, and Muse Code in v1 (CROW-1089 /
// CROW-1098 / CROW-1095 / CROW-1096 / CROW-1106): Claude and Grok partition their logs
// by working directory (Grok URL-encodes the cwd into its ~/.grok/sessions directory
// name), Codex records the real cwd in each ~/.codex/sessions rollout, Cursor records
// it in the sibling meta.json of each ~/.cursor/chats store, OpenCode records the
// directory on each session row of ~/.local/share/opencode/opencode.db (and of
// ~/.local/share/crow/opencode/crow.db, Crow's own, crow#2038), and Muse
// records it on each ~/.local/share/muse/sessions journal's line-1
// runtime.session.metadata record, so all reconstruct reliably. The upload is
// idempotent (a local ledger + the server's write-once 409), throttled, and
// always user-initiated — never automatic or unbounded.

/// Parent command: `crow backfill <subcommand>`.
public struct Backfill: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "backfill",
        abstract: "Reconcile and upload historical on-disk session transcripts",
        discussion: """
        Scans the coding-session transcripts already on disk (Claude Code under \
        ~/.claude/projects, Codex under ~/.codex/sessions, Grok Build under \
        ~/.grok/sessions, Cursor under ~/.cursor/chats, OpenCode in \
        ~/.local/share/opencode/opencode.db and, for sessions on Crow's SDK \
        runtime, ~/.local/share/crow/opencode/crow.db, and Muse Code under \
        ~/.local/share/muse/sessions), reconstructs each \
        one's workspace, repo, and ticket/PR, \
        and uploads the ones you choose to Corveil as session artifacts — so a \
        backfilled session lands in the ontology indistinguishable from a \
        live-captured one.

        A reconstructed ticket becomes a link only when the provider confirms it \
        exists; otherwise the session uploads repo-only, and a true orphan uploads \
        attributed but unlinked. Uploads reuse the named workspace's AI gateway for \
        the destination and credential (no AWS credentials on this machine) and are \
        idempotent — re-running never duplicates.
        """,
        subcommands: [BackfillScan.self, BackfillUpload.self]
    )

    public init() {}
}

public struct BackfillScan: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "scan",
        abstract: "List on-disk sessions with reconstructed metadata and upload status",
        discussion: """
        Disk- and git-only (no provider calls), so it's fast over hundreds of \
        sessions. Each row carries the recovered workspace/repo/ticket, a \
        confidence tier (high = repo + ticket, medium = repo only, low = orphan), \
        and its ledger upload status. Ticket links are validated at upload, not here.

        The rows go to a JSON file ({"sessions":[...],"summary":{...}}, mode \
        0600): --output <path>, or by default a new \
        crow-backfill-scan-<timestamp>.json under $TMPDIR. Stdout carries only \
        {summary, rows_file, row_count}, so a large history can't overflow the \
        reply. Filter the rows with jq, e.g. \
        jq '.sessions[] | select(.confidence == "high") | .uid' <rows_file>.
        """
    )

    @Option(name: .customLong("output"), help: ArgumentHelp(
        "Write the scan's rows to this file (default: a new crow-backfill-scan-<timestamp>.json under $TMPDIR)",
        valueName: "path"))
    var output: String?

    public init() {}

    public func run() throws {
        let path = Self.outputPath(
            output, cwd: FileManager.default.currentDirectoryPath,
            tmpDir: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(),
            now: Date())
        // A scan reads every transcript's head and resolves git remotes — allow
        // well past the 30s default on a large history.
        let reply = try rpc("backfill-scan", params: ["output_path": .string(path)], timeoutSeconds: 180)
        if let file = reply["rows_file"]?.stringValue {
            FileHandle.standardError.write(Data(
                "crow: scan rows written to \(file) (e.g. jq '.sessions | length' \(file))\n".utf8))
        }
        printJSON(reply)
    }

    /// The absolute path the daemon writes the rows to (CROW-1462). The daemon
    /// runs in another directory, so a relative `--output` is resolved here.
    static func outputPath(_ output: String?, cwd: String, tmpDir: String, now: Date) -> String {
        if let output, !output.isEmpty {
            let expanded = (output as NSString).expandingTildeInPath
            let absolute = expanded.hasPrefix("/")
                ? expanded : (cwd as NSString).appendingPathComponent(expanded)
            return (absolute as NSString).standardizingPath
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return (tmpDir as NSString).appendingPathComponent(
            "crow-backfill-scan-\(formatter.string(from: now)).json")
    }
}

public struct BackfillUpload: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "upload",
        abstract: "Upload selected historical sessions (idempotent)",
        discussion: """
        Choose sessions with repeated --session <uid> (UIDs come from \
        `crow backfill scan`), or bulk-select this workspace's history with \
        --all-high-confidence (repo + validated ticket) or --all. Exactly one \
        selection mode is required.

        --workspace names the workspace whose AI gateway supplies the upload \
        destination and credential; it must have a gateway configured. Uploads are \
        serial and idempotent, so a re-run only fills gaps.

        Two kinds of row are refused (reported as skipped, with a reason) unless \
        you opt in, because neither belongs to the workspace whose gateway would \
        carry it: orphans (low confidence — no repo could be attributed; \
        --allow-orphans) and Manager transcripts (workspace `.crow`; \
        --allow-manager-transcripts). A Manager tagged with a workspace ships its \
        own transcripts through that workspace's gateway as it runs.
        """
    )

    @Option(name: .customLong("workspace"), help: "Workspace whose gateway supplies the upload destination + credential")
    var workspace: String

    @Option(
        name: .customLong("session"),
        help: "A session UID to upload (repeatable; Claude Code, Codex, Grok Build, Cursor, OpenCode, or Muse Code — UIDs come from `crow backfill scan`). Mutually exclusive with --all/--all-high-confidence.")
    var sessions: [String] = []

    @Flag(name: .customLong("all-high-confidence"), help: "Upload every not-yet-uploaded high-confidence session in this workspace")
    var allHighConfidence = false

    @Flag(name: .customLong("all"), help: "Upload every not-yet-uploaded session in this workspace")
    var all = false

    @Flag(name: .customLong("allow-orphans"), help: "Also upload selected rows no repo could be attributed to (confidence low)")
    var allowOrphans = false

    @Flag(name: .customLong("allow-manager-transcripts"), help: "Also upload selected Manager transcripts (workspace .crow) under this workspace's gateway")
    var allowManagerTranscripts = false

    public init() {}

    public func validate() throws {
        if workspace.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--workspace is required — its gateway supplies the upload destination and credential.")
        }
        let modes = [!sessions.isEmpty, allHighConfidence, all].filter { $0 }.count
        guard modes == 1 else {
            throw ValidationError(
                "Choose exactly one selection: one or more --session <uid>, "
                + "or --all-high-confidence, or --all.")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = ["workspace": .string(workspace)]
        if !sessions.isEmpty {
            params["sessions"] = .array(sessions.map { .string($0) })
        } else if allHighConfidence {
            params["select"] = .string("high")
        } else if all {
            params["select"] = .string("all")
        }
        if allowOrphans { params["allow_orphans"] = .bool(true) }
        if allowManagerTranscripts { params["allow_manager_transcripts"] = .bool(true) }
        // A large upload run is serial network I/O — give it real headroom.
        printJSON(try rpc("backfill-upload", params: params, timeoutSeconds: 600))
    }
}
