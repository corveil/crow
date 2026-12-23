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
/// A review of the `gh` viewer's own PR can't post either verdict: GitHub
/// refuses `--approve` and `--request-changes` from a PR's author. For a repo
/// a workspace opts in through ``WorkspaceInfo/selfReviewRepos`` (CROW-1766),
/// two more entry points cover that case:
///
/// - `crow review self-start --pr <url> --head-sha <sha>`
///   (``startSelfReview(target:headSHA:selfReviewRepos:gh:)``) sets the
///   ``selfReviewContext`` commit status to `pending` on the SHA the review
///   is about to read, or reports that this review isn't a self-review.
/// - `crow review post … --self-review --head-sha <sha>`
///   (``postSelfReview(bodyFile:target:flag:headSHA:selfReviewRepos:gh:)``)
///   runs the same body checks, posts the body with `gh pr review --comment`,
///   then sets the status on that SHA: `success` for Approve, `failure` for
///   Request Changes.
///
/// Both refuse a PR the viewer didn't write and a repo no workspace opts in.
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
        /// The forge host, `github.com` or a GitHub Enterprise host.
        public let host: String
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
            self.host = String(parts[0])
            self.owner = owner
            self.repo = repo
            self.number = number
        }

        /// `owner/repo`, the form workspace repo lists match against.
        public var repoSlug: String { "\(owner)/\(repo)" }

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
        let output = try runPRReview(gh: gh, target: target, event: flag.rawValue, bodyFile: bodyFile)
        return Posted(ghOutput: output, directoryRemoved: removeBodyDirectory(of: bodyFile))
    }

    /// `gh pr review <url> <event> --body-file <bodyFile>`. Returns its trimmed
    /// output; throws a ``Refusal`` that says the body is kept when it fails.
    private static func runPRReview(gh: String, target: Target, event: String, bodyFile: String) throws -> String {
        let result: (status: Int32, output: String)
        do {
            result = try run(gh, ["pr", "review", target.url, event, "--body-file", bodyFile])
        } catch {
            throw Refusal("could not run \(gh): \(error.localizedDescription); the body is kept at \(bodyFile)")
        }
        guard result.status == 0 else {
            throw Refusal("gh pr review failed (exit \(result.status)): \(result.output); the body is kept at \(bodyFile)")
        }
        return result.output
    }

    /// Removes the body, the marker and the directory. False when the
    /// directory held something else and was left in place.
    private static func removeBodyDirectory(of bodyFile: String) -> Bool {
        let dir = (bodyFile as NSString).deletingLastPathComponent
        unlink(bodyFile)
        unlink((dir as NSString).appendingPathComponent(markerName))
        return rmdir(dir) == 0
    }

    /// Runs `executable` with `arguments` (no shell) and returns its exit
    /// status and its trimmed stdout and stderr together.
    private static func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let result = try runSplit(executable, arguments)
        let both = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        return (result.status, both)
    }

    /// Runs `executable` with `arguments` (no shell), keeping stdout apart
    /// from stderr: `gh` prints notices such as its update check to stderr,
    /// and a value read from stdout must not pick them up. Both trimmed.
    static func runSplit(
        _ executable: String, _ arguments: [String]
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        // Drain stderr alongside stdout, so neither pipe can fill and stall gh.
        // A Thread, not a GCD queue: a caller already running on every GCD
        // worker (a `concurrentPerform`) would leave the drain no thread.
        let errBox = DataBox()
        let drained = DispatchSemaphore(value: 0)
        let reader = err.fileHandleForReading
        Thread {
            errBox.data = reader.readDataToEndOfFile()
            drained.signal()
        }.start()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        drained.wait()
        let errData = errBox.data
        process.waitUntilExit()
        let trim: (Data) -> String = {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (process.terminationStatus, trim(outData), trim(errData))
    }

    // MARK: - Self-review (CROW-1766)

    /// The commit status context a self-review records its verdict under.
    public static let selfReviewContext = "crow/review"

    /// The `crow/review` states a self-review sets.
    public enum StatusState: String, Sendable {
        case pending, success, failure
    }

    /// The final status for a verdict: Approve passes, Request Changes fails.
    public static func statusState(for flag: Flag) -> StatusState {
        flag == .approve ? .success : .failure
    }

    /// Whether any of `patterns` (every workspace's `selfReviewRepos`) opts
    /// `repoSlug` in. An empty slug never matches.
    public static func selfReviewOptedIn(repoSlug: String, patterns: [String]) -> Bool {
        guard !repoSlug.isEmpty else { return false }
        return repoMatchesPatterns(repoSlug, patterns: patterns)
    }

    /// `raw` as a lowercase full commit SHA (40 hex digits, or 64 for a
    /// SHA-256 repo), or nil. A short SHA is refused: the status must land on
    /// exactly the commit the review read.
    public static func normalizedHeadSHA(_ raw: String) -> String? {
        let sha = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard sha.count == 40 || sha.count == 64,
              sha.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdef").contains($0) })
        else { return nil }
        return sha
    }

    /// The status's one-line description: the verdict and, when the
    /// `**Recommendation:**` line carries them, the finding counts —
    /// `Approve: 0 Red, 1 Yellow, 2 Green findings`.
    public static func statusDescription(body: String, flag: Flag) -> String {
        let line = body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .first { $0.hasPrefix("**Recommendation:**") }.map(String.init) ?? ""
        guard let regex = try? NSRegularExpression(
                pattern: #"\[\s*(\d+)\s+Red,\s*(\d+)\s+Yellow,\s*(\d+)\s+Green\s*\]"#),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              match.numberOfRanges == 4
        else { return flag.verdictWord }
        let counts = (1...3).compactMap { Range(match.range(at: $0), in: line).map { String(line[$0]) } }
        guard counts.count == 3 else { return flag.verdictWord }
        return "\(flag.verdictWord): \(counts[0]) Red, \(counts[1]) Yellow, \(counts[2]) Green findings"
    }

    /// The description `crow review self-start` sets with `pending`.
    public static let pendingDescription = "Crow review in progress"

    /// Why ``requireSelfReview(target:selfReviewRepos:gh:)`` turned a PR away.
    public enum NotSelfReview: Equatable, Sendable {
        /// No workspace's `selfReviewRepos` matches the PR's repo.
        case notOptedIn(repo: String)
        /// The `gh` viewer wrote the PR, and no workspace's `selfReviewRepos`
        /// matches its repo: this review must not go on (crow#1916).
        case ownPRNotOptedIn(repo: String)
        /// The `gh` viewer didn't write the PR.
        case notAuthor(author: String, viewer: String)

        /// Agents read this, so it names no command that turns self-review on:
        /// that is the operator's decision (crow#1916).
        public var reason: String {
            switch self {
            case .notOptedIn(let repo):
                return "self-review is off for \(repo)"
            case .ownPRNotOptedIn(let repo):
                return "you wrote this PR, and self-review is off for \(repo)"
            case .notAuthor(let author, let viewer):
                return "the PR was written by \(author), not by the gh viewer \(viewer); a self-review is only for your own PRs"
            }
        }
    }

    /// The `gh` viewer's login and the PR's author, once both gates pass.
    public struct SelfReviewIdentity: Equatable, Sendable {
        public let viewer: String
        public let author: String
    }

    /// Checks both self-review gates: a workspace opts the repo in (no `gh`
    /// call when none does), then the `gh` viewer wrote the PR. Returns
    /// `.failure` when a gate turns the PR away. Throws a ``Refusal`` only
    /// when `gh` can't answer.
    public static func requireSelfReview(
        target: Target, selfReviewRepos: [String], gh: String
    ) throws -> Result<SelfReviewIdentity, NotSelfReviewError> {
        guard selfReviewOptedIn(repoSlug: target.repoSlug, patterns: selfReviewRepos) else {
            return .failure(NotSelfReviewError(.notOptedIn(repo: target.repoSlug)))
        }
        let (viewer, author) = try viewerAndAuthor(target: target, gh: gh)
        // GitHub logins are case-insensitive.
        guard viewer.lowercased() == author.lowercased() else {
            return .failure(NotSelfReviewError(.notAuthor(author: author, viewer: viewer)))
        }
        return .success(SelfReviewIdentity(viewer: viewer, author: author))
    }

    /// The `gh` viewer's login and the PR's author. Throws a ``Refusal`` when
    /// `gh` can't answer.
    private static func viewerAndAuthor(target: Target, gh: String) throws -> (viewer: String, author: String) {
        let viewer = try ghLine(gh, ["api", "--hostname", target.host, "user", "--jq", ".login"],
                                what: "the gh viewer's login")
        let author = try ghLine(gh, ["pr", "view", target.url, "--json", "author", "--jq", ".author.login"],
                                what: "the PR's author")
        return (viewer, author)
    }

    /// ``NotSelfReview`` as an `Error`, for `Result`.
    public struct NotSelfReviewError: Error, Equatable, Sendable {
        public let why: NotSelfReview
        public init(_ why: NotSelfReview) { self.why = why }
    }

    /// One line of `gh` output, or a ``Refusal`` naming `what` was asked.
    private static func ghLine(_ gh: String, _ arguments: [String], what: String) throws -> String {
        let result: (status: Int32, stdout: String, stderr: String)
        do {
            result = try runSplit(gh, arguments)
        } catch {
            throw Refusal("could not run \(gh) to read \(what): \(error.localizedDescription)")
        }
        guard result.status == 0, !result.stdout.isEmpty, !result.stdout.contains(where: \.isNewline) else {
            let said = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            throw Refusal("could not read \(what) (gh exit \(result.status)): \(said)")
        }
        return result.stdout
    }

    /// Sets `crow/review` on `sha` in the PR's base repo. Throws a ``Refusal``
    /// with `gh`'s output when it fails.
    public static func setStatus(
        target: Target, sha: String, state: StatusState, description: String, gh: String
    ) throws {
        let result: (status: Int32, output: String)
        do {
            result = try run(gh, [
                "api", "--hostname", target.host, "--method", "POST",
                "repos/\(target.owner)/\(target.repo)/statuses/\(sha)",
                "-f", "state=\(state.rawValue)",
                "-f", "context=\(selfReviewContext)",
                "-f", "description=\(description)",
                "-f", "target_url=\(target.url)",
            ])
        } catch {
            throw Refusal("could not run \(gh) to set \(selfReviewContext): \(error.localizedDescription)")
        }
        guard result.status == 0 else {
            throw Refusal("setting \(selfReviewContext) to \(state.rawValue) on \(sha) failed (gh exit \(result.status)): \(result.output)")
        }
    }

    /// What ``startSelfReview(target:headSHA:selfReviewRepos:gh:)`` found.
    public enum SelfReviewStart: Equatable, Sendable {
        /// `crow/review` is now `pending` on the SHA.
        case started(SelfReviewIdentity, headSHA: String)
        /// Not a self-review; nothing was set. Post with a verdict as usual,
        /// except for ``NotSelfReview/ownPRNotOptedIn(repo:)``: stop there.
        case notSelfReview(NotSelfReview)
    }

    /// For `crow review self-start`: when both gates pass, sets `crow/review`
    /// to `pending` on `headSHA`, the commit the review is about to read.
    @discardableResult
    public static func startSelfReview(
        target: Target, headSHA: String, selfReviewRepos: [String], gh: String
    ) throws -> SelfReviewStart {
        guard let sha = normalizedHeadSHA(headSHA) else {
            throw Refusal("--head-sha must be a full 40-character commit SHA, not '\(headSHA)'")
        }
        switch try requireSelfReview(target: target, selfReviewRepos: selfReviewRepos, gh: gh) {
        case .failure(let not):
            guard case .notOptedIn(let repo) = not.why else { return .notSelfReview(not.why) }
            // Off for the repo: whose PR it is decides whether the review may
            // go on at all (crow#1916).
            let (viewer, author) = try viewerAndAuthor(target: target, gh: gh)
            return .notSelfReview(
                viewer.lowercased() == author.lowercased()
                    ? .ownPRNotOptedIn(repo: repo) : .notAuthor(author: author, viewer: viewer))
        case .success(let identity):
            try setStatus(target: target, sha: sha, state: .pending, description: pendingDescription, gh: gh)
            return .started(identity, headSHA: sha)
        }
    }

    /// The local half of a self-review post, for `--check-only`: the body
    /// checks, the SHA, and the opt-in. No `gh` call.
    public static func checkSelfReview(
        bodyFile: String, target: Target, flag: Flag, headSHA: String, selfReviewRepos: [String]
    ) throws {
        try check(bodyFile: bodyFile, target: target, flag: flag)
        guard normalizedHeadSHA(headSHA) != nil else {
            throw Refusal("--head-sha must be a full 40-character commit SHA, not '\(headSHA)'")
        }
        guard selfReviewOptedIn(repoSlug: target.repoSlug, patterns: selfReviewRepos) else {
            throw Refusal(NotSelfReview.notOptedIn(repo: target.repoSlug).reason)
        }
    }

    /// What ``postSelfReview(bodyFile:target:flag:headSHA:selfReviewRepos:gh:)`` reports.
    public struct SelfReviewPosted: Equatable, Sendable {
        public let ghOutput: String
        public let headSHA: String
        public let state: StatusState
        public let description: String
        public let directoryRemoved: Bool
    }

    /// Posts a review of the viewer's own PR (CROW-1766):
    ///
    /// 1. every check ``check(bodyFile:target:flag:)`` makes, so the
    ///    `**Recommendation:**` line must still match `flag`;
    /// 2. `headSHA` is a full SHA, a workspace opts the repo in, and the `gh`
    ///    viewer wrote the PR;
    /// 3. `gh pr review <url> --comment --body-file <bodyFile>`, then the body
    ///    directory is removed;
    /// 4. `crow/review` on `headSHA` — the SHA the review read, never the PR's
    ///    current head, so a commit pushed mid-review gets no status from it.
    ///
    /// A refusal before step 3 posts nothing and keeps the body. If step 4
    /// fails, the comment is already posted: the ``Refusal`` says so, and that
    /// posting the review again would only duplicate it.
    @discardableResult
    public static func postSelfReview(
        bodyFile: String, target: Target, flag: Flag, headSHA: String, selfReviewRepos: [String], gh: String
    ) throws -> SelfReviewPosted {
        try checkSelfReview(
            bodyFile: bodyFile, target: target, flag: flag, headSHA: headSHA, selfReviewRepos: selfReviewRepos)
        guard let sha = normalizedHeadSHA(headSHA) else { throw Refusal("--head-sha is not a commit SHA") }
        if case .failure(let not) = try requireSelfReview(target: target, selfReviewRepos: selfReviewRepos, gh: gh) {
            throw Refusal("\(not.why.reason); post with --approve or --request-changes instead, without --self-review")
        }
        let body = (try? String(contentsOfFile: bodyFile, encoding: .utf8)) ?? ""
        let description = statusDescription(body: body, flag: flag)
        let state = statusState(for: flag)

        let output = try runPRReview(gh: gh, target: target, event: "--comment", bodyFile: bodyFile)
        let removed = removeBodyDirectory(of: bodyFile)
        do {
            try setStatus(target: target, sha: sha, state: state, description: description, gh: gh)
        } catch let refusal as Refusal {
            throw Refusal("the comment review is posted, but \(refusal.reason). Do not post the review again; report this so a human can set \(selfReviewContext) to \(state.rawValue) on \(sha)")
        }
        return SelfReviewPosted(
            ghOutput: output, headSHA: sha, state: state, description: description, directoryRemoved: removed)
    }

    /// Holds what the stderr drain read, handed across one thread hop that
    /// the semaphore orders.
    private final class DataBox: @unchecked Sendable {
        var data = Data()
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
