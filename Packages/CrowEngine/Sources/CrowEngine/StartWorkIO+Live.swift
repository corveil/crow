import CrowCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension StartWorkIO {
    /// The real IO: `gh` / `glab` (direct argv, stdout kept apart from
    /// stderr), Jira's REST API, the workspace folders on disk, `git`, and
    /// `bash setup.sh`.
    ///
    /// - Parameter jiraAuthorization: the Jira REST `Authorization` header
    ///   (``JiraCredentialResolver``), read only for a Jira ticket.
    public static func live(
        jiraAuthorization: @escaping @Sendable () -> String? = { nil },
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await URLSession.shared.data(for: $0)
        }
    ) -> StartWorkIO {
        @Sendable func gh(_ args: [String]) async -> Result<String, StartWorkIOError> {
            await StartWorkReadLimit.gh.run {
                await StartWorkProcess.output(["gh"] + args, cwd: NSTemporaryDirectory())
            }
        }
        // One at a time in each start, as before the runner read things at
        // once: `glab` renews an expired OAuth token itself, and GitLab takes a
        // refresh token only once, so two at once could sign it out.
        let glabLimit = StartWorkReadLimit(1)
        @Sendable func glab(_ host: String, _ args: [String]) async -> Result<String, StartWorkIOError> {
            await glabLimit.run {
                await StartWorkProcess.output(
                    ["glab"] + args + ["--hostname", host], env: ["GITLAB_HOST": host], cwd: NSTemporaryDirectory())
            }
        }
        @Sendable func project(_ slug: String) -> String {
            slug.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._"))) ?? slug
        }

        return StartWorkIO(
            fetchIssue: { ticket, withComments in
                switch ticket.provider {
                case .github:
                    let path = "repos/\(ticket.repoSlug)/issues/\(ticket.number)"
                    // A Task, not `async let`: a failed issue read must not
                    // wait for this one.
                    let comments = withComments ? Task { await gh(["api", "\(path)/comments", "--paginate"]) } : nil
                    let text: String
                    switch await gh(["api", path]) {
                    case .failure(let error): return .failure(error)
                    case .success(let out): text = out
                    }
                    guard let json = StartWork.jsonObject(text) else {
                        return .failure(StartWorkIOError("unreadable response"))
                    }
                    var issue = StartWorkIssue(
                        title: json["title"] as? String ?? "Ticket #\(ticket.number)",
                        body: json["body"] as? String,
                        author: (json["user"] as? [String: Any])?["login"] as? String,
                        isPullRequest: json["pull_request"] != nil)
                    if let comments {
                        switch await comments.value {
                        case .success(let text): issue.comments = StartWorkLiveParse.githubComments(text)
                        case .failure: issue.commentsFailed = true
                        }
                    }
                    return .success(issue)
                case .gitlab:
                    let host = ticket.host ?? "gitlab.com"
                    let path = "projects/\(project(ticket.repoSlug))/issues/\(ticket.number)"
                    switch await glab(host, ["api", path]) {
                    case .failure(let error): return .failure(error)
                    case .success(let text):
                        guard let json = StartWork.jsonObject(text) else { return .failure(StartWorkIOError("unreadable response")) }
                        var issue = StartWorkIssue(
                            title: json["title"] as? String ?? "Ticket #\(ticket.number)",
                            body: json["description"] as? String,
                            author: (json["author"] as? [String: Any])?["username"] as? String)
                        if withComments {
                            switch await glab(host, ["api", "\(path)/notes?sort=asc&per_page=100", "--paginate"]) {
                            case .success(let text): issue.comments = StartWorkLiveParse.gitlabNotes(text)
                            case .failure: issue.commentsFailed = true
                            }
                        }
                        return .success(issue)
                    }
                case .jira:
                    guard let host = ticket.host, let key = ticket.jiraKey else {
                        return .failure(StartWorkIOError("no Jira site for \(ticket.url)"))
                    }
                    guard let authorization = jiraAuthorization() else {
                        return .failure(StartWorkIOError(
                            "Jira needs a REST credential: set the Jira username and API token in Settings → Automation"))
                    }
                    let fields = withComments ? "summary,description,comment" : "summary,description"
                    guard let url = URL(string: "https://\(host)/rest/api/2/issue/\(key)?fields=\(fields)") else {
                        return .failure(StartWorkIOError("bad Jira URL"))
                    }
                    var request = URLRequest(url: url)
                    request.setValue(authorization, forHTTPHeaderField: "Authorization")
                    request.setValue("application/json", forHTTPHeaderField: "Accept")
                    request.timeoutInterval = 20
                    do {
                        let (data, response) = try await transport(request)
                        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                            return .failure(StartWorkIOError("Jira answered HTTP \(http.statusCode)"))
                        }
                        guard let issue = StartWorkLiveParse.jiraIssue(data, withComments: withComments) else {
                            return .failure(StartWorkIOError("unreadable Jira response"))
                        }
                        return .success(issue)
                    } catch {
                        return .failure(StartWorkIOError(String(describing: error)))
                    }
                }
            },
            signedInLogin: { code in
                guard code.provider == .github, case .success(let text) = await gh(["api", "user", "--jq", ".login"])
                else { return nil }
                let login = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return login.isEmpty ? nil : login
            },
            defaultBranch: { code in
                switch code.provider {
                case .github:
                    guard case .success(let text) = await gh([
                        "repo", "view", code.slug, "--json", "defaultBranchRef", "--jq", ".defaultBranchRef.name",
                    ]) else { return nil }
                    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return name.isEmpty ? nil : name
                case .gitlab:
                    guard case .success(let text) = await glab(code.host, ["api", "projects/\(project(code.slug))"]),
                          let json = StartWork.jsonObject(text) else { return nil }
                    return json["default_branch"] as? String
                }
            },
            openPRs: { code, ticket in
                await StartWorkPRSearch.openPRs(code: code, ticket: ticket, gh: gh, glab: glab)
            },
            fetchPR: { code, number, withComments in
                switch code.provider {
                case .github:
                    let repo = "repos/\(code.slug)"
                    let comments = withComments ? (
                        conversation: Task { await gh(["api", "\(repo)/issues/\(number)/comments", "--paginate"]) },
                        reviews: Task { await gh(["api", "\(repo)/pulls/\(number)/reviews", "--paginate"]) }) : nil
                    switch await gh(["api", "\(repo)/pulls/\(number)"]) {
                    case .failure(let error): return .failure(error)
                    case .success(let text):
                        guard let json = StartWork.jsonObject(text) else { return .failure(StartWorkIOError("unreadable response")) }
                        var pr = StartWorkIssue(
                            title: json["title"] as? String ?? "PR #\(number)",
                            body: json["body"] as? String,
                            author: (json["user"] as? [String: Any])?["login"] as? String)
                        if let comments {
                            if case .success(let c) = await comments.conversation.value,
                               case .success(let r) = await comments.reviews.value {
                                pr.comments = (StartWorkLiveParse.githubComments(c) + StartWorkLiveParse.githubReviews(r))
                                    .sorted { $0.createdAt < $1.createdAt }
                            } else {
                                pr.commentsFailed = true
                            }
                        }
                        return .success(pr)
                    }
                case .gitlab:
                    let path = "projects/\(project(code.slug))/merge_requests/\(number)"
                    switch await glab(code.host, ["api", path]) {
                    case .failure(let error): return .failure(error)
                    case .success(let text):
                        guard let json = StartWork.jsonObject(text) else { return .failure(StartWorkIOError("unreadable response")) }
                        var mr = StartWorkIssue(
                            title: json["title"] as? String ?? "MR !\(number)",
                            body: json["description"] as? String,
                            author: (json["author"] as? [String: Any])?["username"] as? String)
                        if withComments {
                            switch await glab(code.host, ["api", "\(path)/notes?sort=asc&per_page=100", "--paginate"]) {
                            case .success(let text): mr.comments = StartWorkLiveParse.gitlabNotes(text)
                            case .failure: mr.commentsFailed = true
                            }
                        }
                        return .success(mr)
                    }
                }
            },
            listClones: { dir in StartWorkCloneScan.scan(dir) },
            readFile: { path in try? String(contentsOfFile: path, encoding: .utf8) },
            fileExists: { path in FileManager.default.fileExists(atPath: path) },
            writeFile: { path, contents in
                let dir = (path as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try contents.write(toFile: path, atomically: true, encoding: .utf8)
            },
            git: { args, cwd in
                await StartWorkProcess.output(["git", "-C", cwd] + args, cwd: cwd)
            },
            runSetup: { script, args, env, cwd in
                await StartWorkProcess.run(["bash", script] + args, env: env, cwd: cwd)
            },
            fetchOrigin: { script, clone in
                await StartWorkProcess.run(["bash", script, "--fetch-only", "--repo-path", clone], cwd: clone)
            },
            currentNames: { slugs in
                await StartWorkRepoNames.live(slugs) { args in
                    await StartWorkReadLimit.gh.run {
                        await StartWorkProcess.run(["gh"] + args, cwd: NSTemporaryDirectory(), killOnCancel: true)
                    }
                }
            },
            cloneRepo: { slug, workspaceDir, name in
                await StartWorkRepoCloner.live.clone(slug, into: workspaceDir, as: name)
            }
        )
    }
}

/// Runs at most `limit` reads at once; the rest wait their turn, in order.
///
/// `start-work` makes its reads at once, so a batch of starts would send
/// GitHub dozens. It refuses more than 100 at a time from one account
/// (a secondary rate limit), and the other sessions' `gh` calls count too.
actor StartWorkReadLimit {
    /// Every start's `gh` reads: three starts' worth, which is also how many
    /// dispatches run at once (``DeterministicDispatcher/defaultMaxConcurrent``).
    static let gh = StartWorkReadLimit(18)

    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ limit: Int) { self.limit = max(1, limit) }

    nonisolated func run<T: Sendable>(_ read: @Sendable () async -> T) async -> T {
        await enter()
        let result = await read()
        await leave()
        return result
    }

    private func enter() async {
        if running < limit {
            running += 1
            return
        }
        // `leave` hands its place straight to the first one waiting.
        await withCheckedContinuation { waiting.append($0) }
    }

    private func leave() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }
}

/// Parsers for the live responses, kept apart so tests can feed them fixtures.
enum StartWorkLiveParse {
    static func githubComments(_ text: String) -> [StartWorkComment] {
        StartWork.jsonObjects(text).map { object in
            StartWorkComment(
                login: (object["user"] as? [String: Any])?["login"] as? String ?? "ghost",
                association: object["author_association"] as? String,
                createdAt: object["created_at"] as? String ?? "",
                body: object["body"] as? String ?? "")
        }
    }

    static func githubReviews(_ text: String) -> [StartWorkComment] {
        StartWork.jsonObjects(text).map { object in
            StartWorkComment(
                login: (object["user"] as? [String: Any])?["login"] as? String ?? "ghost",
                association: object["author_association"] as? String,
                createdAt: object["submitted_at"] as? String ?? "",
                body: object["body"] as? String ?? "")
        }
    }

    static func gitlabNotes(_ text: String) -> [StartWorkComment] {
        StartWork.jsonObjects(text).compactMap { object in
            if object["system"] as? Bool == true { return nil }
            return StartWorkComment(
                login: (object["author"] as? [String: Any])?["username"] as? String ?? "ghost",
                association: nil,
                createdAt: object["created_at"] as? String ?? "",
                body: object["body"] as? String ?? "")
        }
    }

    static func jiraIssue(_ data: Data, withComments: Bool) -> StartWorkIssue? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let fields = json["fields"] as? [String: Any] else { return nil }
        var issue = StartWorkIssue(
            title: fields["summary"] as? String ?? (json["key"] as? String ?? "Ticket"),
            body: fields["description"] as? String,
            author: nil)
        if withComments {
            let list = ((fields["comment"] as? [String: Any])?["comments"] as? [[String: Any]]) ?? []
            issue.comments = list.map { comment in
                StartWorkComment(
                    login: (comment["author"] as? [String: Any])?["displayName"] as? String ?? "unknown",
                    association: nil,
                    createdAt: comment["created"] as? String ?? "",
                    body: comment["body"] as? String ?? "")
            }
        }
        return issue
    }
}

/// Runs a subprocess with stdout kept apart from stderr: `gh` prints notices
/// to stderr, and `setup.sh` logs there while its JSON result goes to stdout.
enum StartWorkProcess {
    private final class DataBox: @unchecked Sendable { var data = Data() }

    /// The process a run started, so a cancelled task can stop it.
    private final class Stopper: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var stopped = false

        var isStopped: Bool {
            lock.lock(); defer { lock.unlock() }
            return stopped
        }

        /// Called once the process runs. False when the run was cancelled
        /// meanwhile: the caller stops it.
        func started(_ process: Process) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !stopped else { return false }
            self.process = process
            return true
        }

        func stop() {
            lock.lock(); defer { lock.unlock() }
            stopped = true
            // `terminate()`, not a SIGTERM to the pid: it stops what the
            // process started too, such as the `ssh` of a fetch over SSH,
            // which outlives a git sent SIGTERM alone (crow#1834).
            if let process, process.isRunning { process.terminate() }
        }
    }

    /// `killOnCancel`: cancelling the calling task terminates the process (a
    /// run cancelled before it starts doesn't start). Off by default: most
    /// callers mean their commands to finish.
    static func run(
        _ args: [String], env: [String: String] = [:], cwd: String?, killOnCancel: Bool = false
    ) async -> StartWorkSetupRun {
        let stopper = Stopper()
        return await withTaskCancellationHandler {
            await runUntilExit(args, env: env, cwd: cwd, stopper: stopper)
        } onCancel: {
            if killOnCancel { stopper.stop() }
        }
    }

    private static func runUntilExit(
        _ args: [String], env: [String: String], cwd: String?, stopper: Stopper
    ) async -> StartWorkSetupRun {
        await withCheckedContinuation { (continuation: CheckedContinuation<StartWorkSetupRun, Never>) in
            // A Thread, not the cooperative pool: `setup.sh` can run for a
            // minute, and the drains must not starve (see ReviewBodyPost).
            Thread {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = args
                process.environment = ShellEnvironment.shared.merging(env)
                if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do {
                    if stopper.isStopped {
                        continuation.resume(returning: StartWorkSetupRun(exitCode: -1, stdout: "", stderr: "cancelled"))
                        return
                    }
                    try process.run()
                } catch {
                    continuation.resume(returning: StartWorkSetupRun(exitCode: -1, stdout: "", stderr: "\(error)"))
                    return
                }
                if !stopper.started(process) { process.terminate() }
                let errBox = DataBox()
                let drained = DispatchSemaphore(value: 0)
                let reader = err.fileHandleForReading
                Thread {
                    errBox.data = reader.readDataToEndOfFile()
                    drained.signal()
                }.start()
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                drained.wait()
                process.waitUntilExit()
                continuation.resume(returning: StartWorkSetupRun(
                    exitCode: process.terminationStatus,
                    stdout: String(decoding: outData, as: UTF8.self),
                    stderr: String(decoding: errBox.data, as: UTF8.self)))
            }.start()
        }
    }

    /// stdout on a zero exit; otherwise the error with stderr's tail.
    static func output(
        _ args: [String], env: [String: String] = [:], cwd: String?, killOnCancel: Bool = false
    ) async -> Result<String, StartWorkIOError> {
        let run = await run(args, env: env, cwd: cwd, killOnCancel: killOnCancel)
        guard run.exitCode == 0 else {
            let detail = run.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(StartWorkIOError("\(args.first ?? "") exited \(run.exitCode): \(String(detail.suffix(300)))"))
        }
        return .success(run.stdout)
    }
}
