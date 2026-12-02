import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A review body that can only be posted to the PR it was written for
/// (CROW-1543).
///
/// The `crow-review-pr` skill used to write every review body to one fixed
/// `$TMPDIR/crow-review-body.md`. Every session of the same user shares
/// `$TMPDIR`, so two reviews that overlapped could post one PR's text, under
/// its verdict, on another PR (corveil/corveil#4173 went out APPROVED with
/// #4370's "Request Changes" text).
///
/// Two `crow` verbs replace that file:
///
/// - `crow review body-dir --pr <url>` (``makeBodyDirectory(for:sessionID:in:)``)
///   makes a private `mkdtemp` directory and writes ``markerName`` into it,
///   holding the PR's `owner/repo#N`. The agent writes ``bodyName`` there.
/// - `crow review post --pr <url> --body-file <path> --approve|--request-changes`
///   (``check(bodyFile:target:flag:)`` then ``post(bodyFile:target:flag:gh:)``)
///   posts only when the directory's marker names this PR exactly, the body
///   has exactly one verdict line matching the flag, and exactly one `**PR:**`
///   line naming this PR.
///
/// They are `crow` verbs, not shell blocks in the skill, so every step is one
/// invocation that the review clone's bundled `Bash(crow *)` allow rule
/// approves. A review runs unattended, where a compound command the allow
/// rules miss is a prompt nobody answers. They are CLI-local, with no RPC: the
/// directory belongs to the agent's user, and `gh` runs with the agent's own
/// credentials, exactly as the bare `gh pr review` it replaces.
public enum ReviewBodyPost {

    /// The file in a body directory that names the PR it was made for.
    public static let markerName = ".crow-review-target"
    /// The review body's file name inside a body directory.
    public static let bodyName = "body.md"
    /// Every body directory's name starts with this.
    public static let directoryPrefix = "crow-review-"

    // MARK: - Target

    /// The PR a review is for, parsed from its URL.
    public struct Target: Equatable, Sendable {
        public let url: String
        public let owner: String
        public let repo: String
        public let number: Int

        /// `owner/repo#N`, the form the body's `**PR:**` line uses.
        public var ref: String { "\(owner)/\(repo)#\(number)" }

        /// Parses `https://<host>/<owner>/<repo>/pull/<N>` (a trailing slash is
        /// allowed). Anything else, including an issue URL, is nil.
        public init?(prURL: String) {
            let trimmed = prURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("https://") else { return nil }
            var parts = trimmed.dropFirst("https://".count).split(separator: "/", omittingEmptySubsequences: false)
            if parts.last == "" { parts.removeLast() }
            guard parts.count == 5, !parts[0].isEmpty, parts[3] == "pull",
                  let number = Int(parts[4]), number > 0, String(number) == parts[4]
            else { return nil }
            let owner = String(parts[1]), repo = String(parts[2])
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
            guard !owner.isEmpty, !repo.isEmpty,
                  owner.unicodeScalars.allSatisfy(allowed.contains),
                  repo.unicodeScalars.allSatisfy(allowed.contains),
                  owner != ".", owner != "..", repo != ".", repo != ".."
            else { return nil }
            self.url = trimmed
            self.owner = owner
            self.repo = repo
            self.number = number
        }

        /// True when `ref` names this PR. Case-insensitive: GitHub owner and
        /// repo names are.
        public func matches(ref other: String) -> Bool {
            other.lowercased() == ref.lowercased()
        }
    }

    // MARK: - Flag

    /// The two verdicts a Crow review may post. `--comment` is not one.
    public enum Flag: String, CaseIterable, Sendable {
        case approve = "--approve"
        case requestChanges = "--request-changes"

        /// The word the body's `**Recommendation:**` line must carry.
        public var verdictWord: String {
            switch self {
            case .approve: return "Approve"
            case .requestChanges: return "Request Changes"
            }
        }
    }

    // MARK: - Refusal

    /// Why a body was not posted. ``reason`` is shown to the agent verbatim.
    public struct Refusal: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public init(_ reason: String) { self.reason = reason }
        public var description: String { reason }
    }

    // MARK: - Body directory

    /// Makes a new private directory for one review's body and records the PR
    /// in its ``markerName`` file. Returns the directory's path.
    ///
    /// `mkdtemp` creates it with mode 0700 under a random name, so no other
    /// run can claim it first. The name carries owner, repo, number and
    /// session to be readable; it is not what binds the directory to the PR —
    /// the marker is, because `owner-repo-N` names are ambiguous
    /// (`acme/widget-2#15` and `acme/widget#2` share a prefix).
    public static func makeBodyDirectory(
        for target: Target, sessionID: String?, in parent: String
    ) throws -> String {
        let session = sessionID.flatMap { $0.isEmpty ? nil : $0 } ?? "nosession"
        let safeSession = String(session.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-"
        }.map(Character.init))
        let name = "\(directoryPrefix)\(target.owner)-\(target.repo)-\(target.number)-\(safeSession.isEmpty ? "nosession" : safeSession).XXXXXX"
        var template = Array((parent as NSString).appendingPathComponent(name).utf8CString)
        let made = template.withUnsafeMutableBufferPointer { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            return mkdtemp(base) != nil
        }
        guard made else {
            throw Refusal("cannot create a body directory under \(parent): \(String(cString: strerror(errno)))")
        }
        let dir = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let marker = (dir as NSString).appendingPathComponent(markerName)
        guard FileManager.default.createFile(
            atPath: marker, contents: Data((target.ref + "\n").utf8),
            attributes: [.posixPermissions: 0o600])
        else {
            rmdir(dir)
            throw Refusal("cannot write \(marker)")
        }
        return dir
    }

    // MARK: - Checks

    /// Every check ``post(bodyFile:target:flag:gh:)`` makes before it calls
    /// `gh`. Throws the first ``Refusal``.
    public static func check(bodyFile: String, target: Target, flag: Flag) throws {
        guard (bodyFile as NSString).lastPathComponent == bodyName else {
            throw Refusal("\(bodyFile) is not a \(bodyName) from `crow review body-dir`")
        }
        let dir = (bodyFile as NSString).deletingLastPathComponent
        guard (dir as NSString).lastPathComponent.hasPrefix(directoryPrefix) else {
            throw Refusal("\(bodyFile) is not in a directory made by `crow review body-dir`")
        }
        try requireOwned(dir, kind: fileTypeDirectory, what: "the body directory \(dir)", privateMode: true)
        let markerPath = (dir as NSString).appendingPathComponent(markerName)
        try requireOwned(markerPath, kind: fileTypeRegular, what: "the directory's \(markerName)", privateMode: false)
        let recorded = (try? String(contentsOfFile: markerPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard target.matches(ref: recorded) else {
            throw Refusal("\(bodyFile) was made for \(recorded.isEmpty ? "no PR" : recorded), not \(target.ref)")
        }
        try requireOwned(bodyFile, kind: fileTypeRegular, what: bodyFile, privateMode: false)
        guard let data = FileManager.default.contents(atPath: bodyFile), !data.isEmpty,
              let text = String(data: data, encoding: .utf8)
        else {
            throw Refusal("\(bodyFile) is empty or not UTF-8")
        }
        try checkText(text, target: target, flag: flag)
    }

    /// The text half of ``check(bodyFile:target:flag:)``: exactly one
    /// `**Recommendation:**` line whose verdict matches `flag`, and exactly one
    /// `**PR:** owner/repo#N` line naming `target`. Both lines start at the
    /// first column; a copy behind `> ` or other text does not count.
    public static func checkText(_ text: String, target: Target, flag: Flag) throws {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { String($0) }

        let verdicts = lines.filter { $0.hasPrefix("**Recommendation:**") }
        guard verdicts.count == 1, let verdictLine = verdicts.first else {
            throw Refusal("the body has \(verdicts.count) **Recommendation:** lines; it needs exactly one")
        }
        let said = verdictWord(in: verdictLine)
        guard said == flag.verdictWord else {
            throw Refusal("the body recommends '\(said ?? "no recognised verdict")' but the flag is \(flag.rawValue)")
        }

        let prLines = lines.filter { $0.hasPrefix("**PR:**") }
        guard prLines.count == 1, let prLine = prLines.first else {
            throw Refusal("the body has \(prLines.count) **PR:** lines; it needs exactly one")
        }
        let named = prLine.dropFirst("**PR:**".count).trimmingCharacters(in: .whitespaces)
        guard !named.contains(where: \.isWhitespace), target.matches(ref: named) else {
            throw Refusal("the body names '\(named.isEmpty ? "no PR" : named)' but this review is for \(target.ref)")
        }
    }

    /// `Approve` or `Request Changes` when the line is
    /// `**Recommendation:** <word>` followed by the end or a non-letter.
    static func verdictWord(in line: String) -> String? {
        let rest = line.dropFirst("**Recommendation:**".count).drop(while: { $0 == " " })
        for word in Flag.allCases.map(\.verdictWord) where rest.hasPrefix(word) {
            let after = rest.dropFirst(word.count)
            if after.isEmpty || !(after.first!.isLetter) { return word }
        }
        return nil
    }

    /// `path` exists as `kind` (not a symlink), belongs to this user, and —
    /// with `privateMode` — has no group or other permission bits.
    // `S_IFMT` and friends import as different integer types on Darwin and
    // Glibc, so compare plain `Int`s.
    private static let fileTypeMask = 0o170000
    private static let fileTypeDirectory = 0o040000
    private static let fileTypeRegular = 0o100000

    private static func requireOwned(_ path: String, kind: Int, what: String, privateMode: Bool) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw Refusal("\(what) is missing")
        }
        let mode = Int(info.st_mode)
        guard mode & fileTypeMask == kind else {
            throw Refusal("\(what) is \(kind == fileTypeDirectory ? "not a directory" : "not a regular file") (a symlink is refused)")
        }
        guard info.st_uid == getuid() else {
            throw Refusal("\(what) does not belong to this user")
        }
        if privateMode, mode & 0o077 != 0 {
            throw Refusal("\(what) is readable by other users; it must be private (0700)")
        }
    }

    // MARK: - Post

    /// What ``post(bodyFile:target:flag:gh:)`` reports after `gh` succeeds.
    public struct Posted: Equatable, Sendable {
        public let ghOutput: String
        /// False when the directory held something besides the body and the
        /// marker, and was left in place.
        public let directoryRemoved: Bool
    }

    /// Runs ``check(bodyFile:target:flag:)``, then
    /// `gh pr review <url> <flag> --body-file <bodyFile>`, then removes the
    /// body, the marker and the directory. A refused body, or one `gh` failed
    /// to post, is left in place.
    ///
    /// `gh` is the executable to run; the CLI passes the `gh` it finds on
    /// `PATH`, and tests pass a fake.
    @discardableResult
    public static func post(bodyFile: String, target: Target, flag: Flag, gh: String) throws -> Posted {
        try check(bodyFile: bodyFile, target: target, flag: flag)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = ["pr", "review", target.url, flag.rawValue, "--body-file", bodyFile]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        do {
            try process.run()
        } catch {
            throw Refusal("could not run \(gh): \(error.localizedDescription); the body is kept at \(bodyFile)")
        }
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw Refusal("gh pr review failed (exit \(process.terminationStatus)): \(trimmed); the body is kept at \(bodyFile)")
        }

        let dir = (bodyFile as NSString).deletingLastPathComponent
        unlink(bodyFile)
        unlink((dir as NSString).appendingPathComponent(markerName))
        let removed = rmdir(dir) == 0
        return Posted(ghOutput: trimmed, directoryRemoved: removed)
    }

    /// The first executable `gh` on `PATH`, or nil.
    public static func findGH(path: String? = ProcessInfo.processInfo.environment["PATH"]) -> String? {
        for entry in (path ?? "").split(separator: ":") where !entry.isEmpty {
            let candidate = (String(entry) as NSString).appendingPathComponent("gh")
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}
