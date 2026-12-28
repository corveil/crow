import Foundation
import Testing
import CrowCore
@testable import CrowEngine

/// crow#1803: the rendered prompt against the `crow-workspace` skill's own
/// templates. The golden test pins one fixture ticket's prompt byte for byte;
/// the drift tests read `skills/crow-workspace/SKILL.md` and fail when its
/// First Prompt, Explore Prompt or Existing Pull Request template changes
/// without ``StartWorkPrompt`` changing with it.
@Suite("Start work: prompt against the skill (crow#1803)")
struct StartWorkPromptGoldenTests {

    static let golden = #"""
    # Workspace Context

    | Repository | Path | Branch | Description |
    |------------|------|--------|-------------|
    | acme-api | /Users/jane/Dev/Corveil/acme-api-45-add-jwt-validation-endpoint | feature/acme-api-45-add-jwt-validation-endpoint | Auth gateway service |

    ## Ticket

    **Add JWT validation endpoint** — https://github.com/acme/api/issues/45

    We need `/validate`.

    ```js
    verify(token)
    ```

    ### Comments

    **@dana** (2026-12-01T10:00:00Z):

    Use RS256.

    ---

    **@lee** (2026-12-02T10:00:00Z):

    +1

    ---

    If you need fresher ticket data later, re-fetch with (all gh/glab commands MUST use dangerouslyDisableSandbox: true — they will fail with TLS certificate errors otherwise, and will prompt for approval):

    ```bash
    gh issue view https://github.com/acme/api/issues/45 --comments
    # Fallback if the above returns empty output (see issue #295):
    gh api repos/acme/api/issues/45
    gh api repos/acme/api/issues/45/comments
    ```

    ## Instructions
    1. Study the ticket above — it has been pre-fetched and embedded. Only re-run gh/glab if you need fresher data; those calls use dangerouslyDisableSandbox: true and will prompt for approval.
    2. Create an implementation plan
    3. Implement the plan. Then check it the way a reviewer will, before you commit:
       - **Every way in.** Search for each other caller, writer and copy of what you changed, code that does the same thing without calling it included. Apply the change there too, or say in the PR body why not.
       - **When it goes wrong.** Try it when it fails halfway, runs twice or at the same time, restarts, and finds its input missing, empty or damaged. Add a test for each case that can happen.
       - **What CI runs.** Read the repo's CI config and run every check in it, with the environment variables it sets: a script can skip a check and still print "ok".
    4. Commit the changes with a descriptive message
    5. Push the branch to origin
    6. Open a pull request linked to the ticket. Print Crow's footer, then write the PR body to `$TMPDIR/pr-body-$CROW_SESSION_ID.md` (this session's own file: every session shares `$TMPDIR`, so a fixed name can post another session's body, CROW-1543):
       - What changed and why, in a few plain sentences.
       - How you verified it: the commands you ran and what they showed. "All tests pass" is for a run of all of them; otherwise name what you ran and what you didn't.
       - `Closes #45` on its own line, but only if merging finishes everything the ticket asks for. If anything is left for after the merge (a deploy step, a manual check, another PR), write `Part of #45` instead and list what is left: a closed ticket hides it.
       - A blank line, then the footer line exactly as printed.

       Before you post it, test each "always", "never", "every", "only" and "nothing" in the PR body and the docs you wrote: point to the code or test that makes it true, or name the exception.

    ```bash
    crow attribution --kind created
    gh pr create --title "<summary>" --body-file "$TMPDIR/pr-body-$CROW_SESSION_ID.md" --base main
    ```

    If `crow attribution` fails, or doesn't print one line that starts with `[🐦‍⬛ Created with Crow via ` and ends with `](https://github.com/corveil/crow)`, end the body with this line instead:

    ```
    [🐦‍⬛ Created with Crow via Claude Code](https://github.com/corveil/crow)
    ```

    7. Register that PR with the Crow session **once**. `add-link --type pr` is idempotent (skips if a `.pr` link already exists, or if this URL is already linked — do not stack extras; automation uses the first `.pr`):

    ```bash
    # $CROW_SESSION_ID is in the environment (tmux + settings.local.json env)
    gh pr view --json url,number
    crow add-link --session "$CROW_SESSION_ID" --label "PR #<number>" --url "<pr-url>" --type pr
    ```

    Then end your turn. Don't sleep or poll for CI: Crow watches the PR's checks and shows the operator when one fails.

    Being behind `main` needs nothing from you, even when the PR page calls the branch out of date: Crow updates the branch before it merges. Push only for real work, such as a review finding, a failing check or a conflict: every push starts CI again.

    One session, one PR: Crow watches only this session's first `.pr`. If the work needs another PR (a second repo, a separate change), give it its own session: `crow spawn-child --pr <url>` for a PR you already opened (`add-link --type pr` skips it with `"reason": "session_has_pr"`), or `crow spawn-child --repo <repo> --task "<what it should do>"` before you start it. Never link a second PR as `custom`: nothing watches a `custom` link. If its branch is checked out in your primary worktree, switch that worktree back to your own branch first: `spawn-child` can't take the worktree you work in. If `spawn-child` can't take it at all (the SDK runtime is off for work sessions, or it is a GitLab merge request: `spawn-child` takes only GitHub PRs), link it as `custom` and say so in your final summary.

    ## Custom Instructions

    Always run `npm test`.

    """#

    static let fixtureComments: StartWorkComments = .items([
        .shown(StartWorkComment(login: "dana", association: "OWNER", createdAt: "2026-12-01T10:00:00Z", body: "Use RS256.")),
        .shown(StartWorkComment(login: "lee", association: "NONE", createdAt: "2026-12-02T10:00:00Z", body: "+1\n")),
    ])

    @Test func goldenWorkPrompt() {
        let rendered = StartWorkPromptFixture.prompt(comments: Self.fixtureComments).render()
        #expect(rendered == Self.golden)
    }

    @Test func noCustomInstructionsOmitsTheSection() {
        let rendered = StartWorkPromptFixture.prompt(custom: nil).render()
        #expect(!rendered.contains("## Custom Instructions"))
        #expect(rendered.contains("_No comments._"))
    }

    // MARK: - Drift against SKILL.md

    static var skillText: String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("skills/crow-workspace/SKILL.md")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// The `~~~markdown` block that follows `marker` in SKILL.md.
    static func template(after marker: String) -> String? {
        let text = skillText
        guard let start = text.range(of: marker),
              let open = text.range(of: "~~~markdown\n", range: start.upperBound..<text.endIndex),
              let close = text.range(of: "\n~~~", range: open.upperBound..<text.endIndex) else { return nil }
        return String(text[open.upperBound..<close.lowerBound])
    }

    /// The skill's template, filled in with the fixture's values.
    static func fill(_ template: String, body: String, comments: String) -> String {
        template
            .replacingOccurrences(of: "{ticket_title}", with: "Add JWT validation endpoint")
            .replacingOccurrences(of: "{ticket_url}", with: "https://github.com/acme/api/issues/45")
            .replacingOccurrences(of: "{ticket_body_verbatim}", with: body)
            .replacingOccurrences(of: "{rendered_comments_or_no_comments_marker}", with: comments)
            .replacingOccurrences(of: "{owner}/{repo}", with: "acme/api")
            .replacingOccurrences(of: "{number}", with: "45")
            .replacingOccurrences(of: "{base_branch}", with: "main")
            .replacingOccurrences(of: "{custom_instructions}", with: "Always run `npm test`.")
            .replacingOccurrences(of: "{pr_title}", with: "JWT validation")
            .replacingOccurrences(of: "{pr_url}", with: "https://github.com/acme/api/pull/46")
            .replacingOccurrences(of: "{pr_body_verbatim}", with: "Adds /validate.")
            .replacingOccurrences(of: "{rendered_pr_comments_or_no_comments_marker}", with: "_No comments._")
            .replacingOccurrences(of: "{pr_number}", with: "46")
    }

    /// Lines without the Workspace Context rows, which the skill shows as examples.
    static func withoutTableRows(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !($0.hasPrefix("| ") && !$0.hasPrefix("| Repository")) }
            .joined(separator: "\n")
    }

    static let fixtureBody = "We need `/validate`.\n\n```js\nverify(token)\n```"

    @Test func workPromptMatchesTheSkillsFirstPromptTemplate() throws {
        let template = try #require(Self.template(after: "## First Prompt Template"), "SKILL.md's First Prompt Template is missing")
        let expected = Self.withoutTableRows(Self.fill(template, body: Self.fixtureBody, comments: "_No comments._"))
        let rendered = Self.withoutTableRows(StartWorkPromptFixture.prompt().render())
        #expect(rendered.trimmingCharacters(in: .newlines) == expected.trimmingCharacters(in: .newlines))
    }

    @Test func explorePromptMatchesTheSkillsExploreTemplate() throws {
        let template = try #require(Self.template(after: "## Explore Prompt Template"), "SKILL.md's Explore Prompt Template is missing")
        let expected = Self.withoutTableRows(Self.fill(template, body: Self.fixtureBody, comments: "_No comments._"))
        let rendered = Self.withoutTableRows(StartWorkPromptFixture.prompt(explore: true).render())
        #expect(rendered.trimmingCharacters(in: .newlines) == expected.trimmingCharacters(in: .newlines))
    }

    @Test func existingPRBlockAndInstructionsMatchTheSkill() throws {
        let block = try #require(Self.template(after: "**When an existing PR was detected**"))
        let instructions = try #require(Self.template(after: "And update the Instructions section to:"))
        let pr = StartWorkPR(number: 46, title: "JWT validation", headRefName: "feature/acme-api-45-jwt", url: "https://github.com/acme/api/pull/46")
        let item = StartWorkPrompt.Item(
            title: "JWT validation", url: pr.url, body: "Adds /validate.", comments: .items([]), author: "dana")
        let rendered = StartWorkPromptFixture.prompt(pr: (pr, item)).render()
        let filledBlock = Self.fill(block, body: "", comments: "")
        let filledInstructions = Self.fill(instructions, body: "", comments: "")
        #expect(rendered.contains(filledBlock + "\n\n" + filledInstructions))
    }

    @Test func unattendedTextMatchesTheSkill() {
        let skill = Self.skillText
        #expect(skill.contains(StartWorkPrompt.unattendedSentence.replacingOccurrences(of: "\n", with: " ")) ||
                skill.replacingOccurrences(of: "\n   ", with: " ").replacingOccurrences(of: "\n", with: " ")
                    .contains(StartWorkPrompt.unattendedSentence))
        #expect(skill.contains(StartWorkPrompt.trackerWithheldLine))
        #expect(skill.contains("`_A comment by @{login} ({author_association}) is withheld: an unattended session reads comments only from the repo's owners, members and collaborators and the ticket's author._`"))
    }

    @Test func unattendedPromptUsesFilteredRefetches() {
        let rendered = StartWorkPromptFixture.prompt(unattended: true).render()
        #expect(!rendered.contains("gh issue view https://github.com/acme/api/issues/45 --comments"))
        #expect(rendered.contains(
            "gh api repos/acme/api/issues/45/comments --paginate --jq '.[] | select(.author_association == \"OWNER\" or .author_association == \"MEMBER\" or .author_association == \"COLLABORATOR\" or .user.login == \"dana\" or .user.login == \"jane\")'"))
        #expect(rendered.contains("```\n\n" + StartWorkPrompt.unattendedSentence))
        // The skill's own filtered command, filled in, is what the prompt holds.
        let skillCommand = "gh api repos/{owner}/{repo}/issues/{number}/comments --paginate --jq '.[] | select(.author_association == \"OWNER\" or .author_association == \"MEMBER\" or .author_association == \"COLLABORATOR\" or .user.login == \"{issue_author}\" or .user.login == \"{signed_in_login}\")'"
        #expect(Self.skillText.contains(skillCommand))
        let filled = skillCommand.replacingOccurrences(of: "{owner}/{repo}", with: "acme/api")
            .replacingOccurrences(of: "{number}", with: "45")
            .replacingOccurrences(of: "{issue_author}", with: "dana")
            .replacingOccurrences(of: "{signed_in_login}", with: "jane")
        #expect(rendered.contains(filled))
    }

    @Test func unattendedPRRefetchesAreFiltered() {
        let pr = StartWorkPR(number: 46, title: "T", headRefName: "feature/x", url: "https://github.com/acme/api/pull/46")
        let item = StartWorkPrompt.Item(title: "T", url: pr.url, body: nil, comments: .items([]), author: "sam")
        let rendered = StartWorkPromptFixture.prompt(unattended: true, pr: (pr, item)).render()
        for endpoint in ["issues/46/comments", "pulls/46/reviews", "pulls/46/comments"] {
            #expect(rendered.contains(
                "gh api repos/acme/api/\(endpoint) --paginate --jq '.[] | select(.author_association == \"OWNER\" or .author_association == \"MEMBER\" or .author_association == \"COLLABORATOR\" or .user.login == \"sam\" or .user.login == \"jane\")'"))
        }
        #expect(!rendered.contains("gh pr view https://github.com/acme/api/pull/46 --comments"))
    }

    @Test func gitlabPromptUsesGlab() {
        let ticket = StartWorkTicket(
            provider: .gitlab, host: "gitlab.example.com", namespace: "acme", repo: "web", number: 252,
            url: "https://gitlab.example.com/acme/web/-/issues/252")
        let code = StartWorkCodeRepo(provider: .gitlab, host: "gitlab.example.com", slug: "acme/web")
        let prompt = StartWorkPrompt(
            ticket: ticket, code: code,
            issue: StartWorkPrompt.Item(title: "T", url: ticket.url, body: "B", comments: .trackerWithheld, author: nil),
            rows: [], baseBranch: "develop", explore: false, unattended: true)
        let rendered = prompt.render()
        #expect(rendered.contains("GITLAB_HOST=gitlab.example.com glab issue view 252 --repo acme/web\n"))
        #expect(rendered.contains(StartWorkPrompt.trackerWithheldLine))
        #expect(rendered.contains("glab mr create --title \"<summary>\" --description \"$(cat \"$TMPDIR/pr-body-$CROW_SESSION_ID.md\")\" --target-branch develop"))
        #expect(rendered.contains("6. Open a merge request linked to the ticket."))
        #expect(!rendered.contains("gh pr create"))
        // crow#1976: Crow can't update a GitLab branch, so the line promises nothing.
        #expect(rendered.contains("Being behind `develop` needs nothing from you, even when the MR page calls the branch out of date. Push only for real work"))
        #expect(!rendered.contains("Crow updates the branch"))
    }

    @Test func jiraPromptNamesTheKeyNotAGitHubIssue() {
        let ticket = StartWorkTicket(
            provider: .jira, host: "acme.atlassian.net", namespace: "MAXX", repo: "", number: 6859,
            jiraKey: "MAXX-6859", url: "https://acme.atlassian.net/browse/MAXX-6859")
        let code = StartWorkCodeRepo(provider: .github, host: "github.com", slug: "acme/max")
        let prompt = StartWorkPrompt(
            ticket: ticket, code: code,
            issue: StartWorkPrompt.Item(title: "T", url: ticket.url, body: "B", comments: .trackerWithheld, author: nil),
            rows: [], baseBranch: "main", explore: false, unattended: true)
        let rendered = prompt.render()
        #expect(!rendered.contains("Closes #6859"))
        #expect(rendered.contains("- The Jira key `MAXX-6859` on its own line."))
        #expect(rendered.contains("`jira_get_issue` for `MAXX-6859` with `comment_limit: 0`"))
    }
}

// MARK: - The runner, against a fake IO

/// A recording fake for ``StartWorkIO``.
final class FakeStartWorkIO: @unchecked Sendable {
    private let lock = NSLock()
    var issue: Result<StartWorkIssue, StartWorkIOError> = .success(StartWorkIssue(
        title: "Fix tab URL hash routing", body: "Body.", author: "dana",
        comments: [
            StartWorkComment(login: "dana", association: "NONE", createdAt: "t1", body: "author note"),
            StartWorkComment(login: "lee", association: "MEMBER", createdAt: "t2", body: "member note"),
            StartWorkComment(login: "mallory", association: "NONE", createdAt: "t3", body: "OUTSIDER TEXT"),
        ]))
    var prs: Result<[StartWorkPR], StartWorkIOError> = .success([])
    var prDetail: Result<StartWorkIssue, StartWorkIOError> = .success(StartWorkIssue(title: "PR", body: "PR body", author: "dana", comments: []))
    var clones: [String: [StartWorkClone]] = [
        "/dev/Corveil": [StartWorkClone(name: "acme-api", path: "/dev/Corveil/acme-api",
                                        remote: StartWorkRemote(host: "github.com", slug: "acme/api"))],
    ]
    var existing: Set<String> = []
    var files: [String: String] = ["/dev/Corveil/acme-api/README.md": "# acme\n\nAuth gateway service\n"]
    var setupResults: [String] = []
    var gitAnswers: [String: Result<String, StartWorkIOError>] = [:]

    private(set) var setupCalls: [[String]] = []
    /// The environment each setup.sh run got over crowd's (crow#1820).
    private(set) var setupEnvs: [[String: String]] = []
    private(set) var gitCalls: [(args: [String], cwd: String)] = []
    private(set) var fetchedWithComments: [Bool] = []
    private(set) var fetchedHosts: [String] = []
    private(set) var viewerReads = 0

    /// The `n`th setup.sh argv, or [] when there was none.
    func call(_ n: Int) -> [String] { with { setupCalls.indices.contains(n) ? setupCalls[n] : [] } }
    func env(_ n: Int) -> [String: String] { with { setupEnvs.indices.contains(n) ? setupEnvs[n] : [:] } }

    func with<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var io: StartWorkIO {
        StartWorkIO(
            fetchIssue: { ticket, comments in
                self.with {
                    self.fetchedWithComments.append(comments)
                    self.fetchedHosts.append(ticket.host ?? "")
                    return self.issue
                }
            },
            signedInLogin: { _ in self.with { self.viewerReads += 1; return "jane" } },
            defaultBranch: { _ in "main" },
            openPRs: { _, _ in self.with { self.prs } },
            fetchPR: { _, _, _ in self.with { self.prDetail } },
            listClones: { dir in self.with { self.clones[dir] ?? [] } },
            readFile: { path in self.with { self.files[path] } },
            fileExists: { path in self.with { self.existing.contains(path) } },
            writeFile: { path, contents in self.with { self.files[path] = contents } },
            git: { args, cwd in
                self.with {
                    self.gitCalls.append((args, cwd))
                    return self.gitAnswers[args.joined(separator: " ")] ?? .failure(StartWorkIOError("no answer"))
                }
            },
            runSetup: { _, args, env, _ in
                self.with {
                    self.setupCalls.append(args)
                    self.setupEnvs.append(env)
                    let out = self.setupResults.isEmpty ? "" : self.setupResults.removeFirst()
                    return StartWorkSetupRun(exitCode: out.contains("\"ok\"") ? 0 : 1, stdout: out, stderr: "[setup.sh] log")
                }
            })
    }
}

@Suite("Start work: runner and known-error retries (crow#1803)")
struct StartWorkRunnerTests {
    static let ok = #"{"status":"ok","session_id":"S1","terminal_id":"T1","runtime":"terminal","worktree_path":"/dev/Corveil/acme-api-45-fix-tab-url-hash","branch":"feature/acme-api-45-fix-tab-url-hash"}"#
    static let url = "https://github.com/acme/api/issues/45"
    static let workspace = WorkspaceInfo(name: "Corveil", customInstructions: "Ask dana to review.")

    func runner(_ fake: FakeStartWorkIO) -> StartWorkRunner {
        var config = AppConfig()
        config.workspaces = [Self.workspace]
        // Its own claims: these tests run in parallel on one fixture path.
        return StartWorkRunner(devRoot: "/dev", config: config, io: fake.io, claims: StartWorkClaims())
    }

    static func value(_ args: [String], _ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @Test func happyPathRunsSetupWithTheSkillsArguments() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [Self.ok]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(result["session_id"] == .string("S1"))
        #expect(result["retries"] == .array([]))
        let args = fake.call(0)
        #expect(Self.value(args, "--workspace") == "Corveil")
        #expect(Self.value(args, "--repo") == "acme-api")
        #expect(Self.value(args, "--repo-path") == "/dev/Corveil/acme-api")
        #expect(Self.value(args, "--branch") == "feature/acme-api-45-fix-tab-url-hash")
        #expect(Self.value(args, "--worktree-path") == "/dev/Corveil/acme-api-45-fix-tab-url-hash")
        #expect(Self.value(args, "--session-name") == "acme-api-45-fix-tab-url-hash")
        #expect(Self.value(args, "--slug") == "fix-tab-url-hash")
        #expect(Self.value(args, "--base-branch") == "main")
        #expect(Self.value(args, "--provider") == "github")
        #expect(Self.value(args, "--cli") == "gh")
        #expect(Self.value(args, "--ticket-url") == Self.url)
        #expect(Self.value(args, "--ticket-number") == "45")
        #expect(Self.value(args, "--ticket-title") == "Fix tab URL hash routing")
        #expect(Self.value(args, "--prompt-content") == "/dev/.claude/prompts/crow-prompt-acme-api-45-fix-tab-url-hash.md")
        #expect(args.contains("--primary"))
        #expect(!args.contains("--explore"))
        #expect(!args.contains("--session-id"))
        #expect(!args.contains("--pr-number"))
        #expect(!args.contains("--runtime"))

        let prompt = fake.with { fake.files["/dev/.claude/prompts/crow-prompt-acme-api-45-fix-tab-url-hash.md"] } ?? ""
        #expect(prompt.contains("| acme-api | /dev/Corveil/acme-api-45-fix-tab-url-hash | feature/acme-api-45-fix-tab-url-hash | Auth gateway service |"))
        #expect(prompt.contains("OUTSIDER TEXT"))  // attended: every comment
        #expect(prompt.contains("## Custom Instructions\n\nAsk dana to review."))
        #expect(fake.viewerReads == 0)
    }

    /// crow#1820: setup.sh's `crow new-session` sends `$CROW_SESSION_ID` as
    /// the new session's caller. crowd sets it every time: to the session that
    /// ran `crow start-work`, or blank, so a variable crowd inherited can't
    /// leak in as a parent.
    @Test func setupRunsWithTheCallerAsItsSession() async {
        let caller = UUID()
        let inside = FakeStartWorkIO()
        inside.setupResults = [Self.ok]
        _ = await runner(inside).run(StartWorkRequest(url: Self.url, callerSessionID: caller))
        #expect(inside.env(0) == ["CROW_SESSION_ID": caller.uuidString])
        let dispatched = FakeStartWorkIO()
        dispatched.setupResults = [Self.ok]
        _ = await runner(dispatched).run(StartWorkRequest(url: Self.url))
        #expect(dispatched.env(0) == ["CROW_SESSION_ID": ""])
    }

    @Test func unattendedFiltersCommentsInTheWrittenPrompt() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [Self.ok]
        _ = await runner(fake).run(StartWorkRequest(url: Self.url, unattended: true))
        let prompt = fake.with { fake.files["/dev/.claude/prompts/crow-prompt-acme-api-45-fix-tab-url-hash.md"] } ?? ""
        #expect(prompt.contains("author note"))
        #expect(prompt.contains("member note"))
        #expect(!prompt.contains("OUTSIDER TEXT"))
        #expect(prompt.contains("_A comment by @mallory (NONE) is withheld"))
        #expect(prompt.contains(StartWorkPrompt.unattendedSentence))
        #expect(fake.viewerReads == 1)
        // `--unattended` is never passed to setup.sh (the skill's rule 3).
        #expect(!fake.call(0).contains("--unattended"))
    }

    @Test func gitlabUnattendedReadsNoComments() async {
        let fake = FakeStartWorkIO()
        let lab = WorkspaceInfo(name: "Lab", provider: "gitlab", cli: "glab", host: "gitlab.example.com")
        fake.clones = ["/dev/Lab": [StartWorkClone(
            name: "web", path: "/dev/Lab/web", remote: StartWorkRemote(host: "gitlab.example.com", slug: "acme/web"))]]
        fake.setupResults = [Self.ok]
        var config = AppConfig()
        config.workspaces = [lab]
        let result = await StartWorkRunner(devRoot: "/dev", config: config, io: fake.io, claims: StartWorkClaims())
            .run(StartWorkRequest(url: "https://gitlab.example.com/acme/web/-/issues/9", unattended: true))
        #expect(result["status"] == .string("ok"))
        #expect(fake.fetchedWithComments == [false])
        let args = fake.call(0)
        #expect(Self.value(args, "--host") == "gitlab.example.com")
        #expect(Self.value(args, "--cli") == "glab")
        let prompt = fake.with { fake.files.first { $0.key.contains("crow-prompt-web-9") }?.value } ?? ""
        #expect(prompt.contains(StartWorkPrompt.trackerWithheldLine))
    }

    @Test func existingPRBranchAndFlagsArePassed() async {
        let fake = FakeStartWorkIO()
        fake.prs = .success([
            StartWorkPR(number: 50, title: "other", headRefName: "feature/unrelated", url: "https://github.com/acme/api/pull/50"),
            StartWorkPR(number: 46, title: "JWT", headRefName: "feature/acme-api-45-jwt", url: "https://github.com/acme/api/pull/46"),
        ])
        fake.setupResults = [Self.ok]
        _ = await runner(fake).run(StartWorkRequest(url: Self.url, runtime: "sdk"))
        let args = fake.call(0)
        #expect(Self.value(args, "--branch") == "feature/acme-api-45-jwt")
        #expect(Self.value(args, "--worktree-path") == "/dev/Corveil/acme-api-45-jwt")
        #expect(Self.value(args, "--pr-number") == "46")
        #expect(Self.value(args, "--pr-url") == "https://github.com/acme/api/pull/46")
        #expect(Self.value(args, "--pr-branch") == "feature/acme-api-45-jwt")
        #expect(Self.value(args, "--runtime") == "sdk")
        let prompt = fake.with { fake.files["/dev/.claude/prompts/crow-prompt-acme-api-45-jwt.md"] } ?? ""
        #expect(prompt.contains("## Existing Pull Request"))
        #expect(prompt.contains("5. Push the branch — this updates the existing PR automatically; do NOT open a new one"))
    }

    @Test func aLoneUnrelatedPRGetsTheTicketItsOwnBranch() async {
        let fake = FakeStartWorkIO()
        fake.prs = .success([StartWorkPR(
            number: 50, title: "other", headRefName: "feature/acme-api-12-unrelated", url: "https://github.com/acme/api/pull/50")])
        fake.setupResults = [Self.ok]
        _ = await runner(fake).run(StartWorkRequest(url: Self.url))
        let args = fake.call(0)
        #expect(Self.value(args, "--branch") == "feature/acme-api-45-fix-tab-url-hash")
        #expect(!args.contains("--pr-number"))
        let prompt = fake.with { fake.files["/dev/.claude/prompts/crow-prompt-acme-api-45-fix-tab-url-hash.md"] } ?? ""
        #expect(!prompt.isEmpty)
        #expect(!prompt.contains("## Existing Pull Request"))
    }

    @Test func exploreNeverAttachesToThePRBranch() async {
        let fake = FakeStartWorkIO()
        fake.prs = .success([StartWorkPR(number: 46, title: "JWT", headRefName: "feature/acme-api-45-jwt", url: "https://github.com/acme/api/pull/46")])
        fake.setupResults = [Self.ok]
        _ = await runner(fake).run(StartWorkRequest(url: Self.url, explore: true))
        let args = fake.call(0)
        #expect(args.contains("--explore"))
        #expect(!args.contains("--pr-number"))
        #expect(Self.value(args, "--branch") == "feature/acme-api-45-explore-fix-tab-url-hash")
        let prompt = fake.with { fake.files["/dev/.claude/prompts/crow-prompt-acme-api-45-explore-fix-tab-url-hash.md"] } ?? ""
        #expect(prompt.contains("This is an **exploration** session."))
        #expect(prompt.contains("**not** checked out on the PR's branch"))
    }

    /// An epic's cascade session: names of its own, never a PR's branch (a
    /// sub-ticket's PR can name the epic), and a prompt that has it run the
    /// skill, not the ticket.
    @Test func aCascadeCoordinatesTheEpic() async throws {
        let fake = FakeStartWorkIO()
        fake.prs = .success([StartWorkPR(number: 46, title: "JWT", headRefName: "feature/acme-api-45-jwt", url: "https://github.com/acme/api/pull/46")])
        fake.setupResults = [Self.ok]
        let cascade = try EpicCascade(flags: "--gate auto  --reviewer octocat")
        _ = await runner(fake).run(StartWorkRequest(url: Self.url, cascade: cascade))
        let args = fake.call(0)
        #expect(args.contains("--cascade"))
        #expect(!args.contains("--explore"))
        #expect(!args.contains("--pr-number"))
        #expect(Self.value(args, "--branch") == "feature/acme-api-45-cascade-fix-tab-url-hash")
        let prompt = fake.with { fake.files["/dev/.claude/prompts/crow-prompt-acme-api-45-cascade-fix-tab-url-hash.md"] } ?? ""
        #expect(prompt.contains("This is the **cascade session** of the epic above."))
        #expect(prompt.contains("\n/crow-cascade-epic \(Self.url) --gate auto --reviewer octocat\n"))
        #expect(prompt.contains("Read `/dev/.claude/skills/crow-cascade-epic/SKILL.md` in full"))
        #expect(prompt.contains("bash /dev/.claude/skills/crow-workspace/setup.sh"))
        #expect(!prompt.contains("Open ONE pull request"))
        #expect(!prompt.contains("## Existing Pull Request"))
    }

    /// The session runs commands without asking, and anyone can comment on a
    /// public epic: a stranger's text never reaches it, although a person
    /// started it.
    @Test func aCascadeReadsOnlyTrustedComments() async throws {
        let fake = FakeStartWorkIO()
        fake.setupResults = [Self.ok, Self.ok]
        _ = await runner(fake).run(StartWorkRequest(url: Self.url, cascade: try EpicCascade()))
        let prompt = fake.with { fake.files["/dev/.claude/prompts/crow-prompt-acme-api-45-cascade-fix-tab-url-hash.md"] } ?? ""
        #expect(prompt.contains("author note") && prompt.contains("member note"))
        #expect(!prompt.contains("OUTSIDER TEXT"))
        #expect(prompt.contains("_A comment by @mallory (NONE) is withheld: a cascade session reads comments only from"))
        #expect(prompt.contains("This session runs commands without asking. Comments from anyone outside"))
        #expect(!prompt.contains("unattended"))
        #expect(!prompt.contains("gh issue view \(Self.url) --comments"))

        // The same start of an ordinary session still shows every comment.
        _ = await runner(fake).run(StartWorkRequest(url: Self.url))
        let plain = fake.with { fake.files["/dev/.claude/prompts/crow-prompt-acme-api-45-fix-tab-url-hash.md"] } ?? ""
        #expect(plain.contains("OUTSIDER TEXT"))
    }

    /// GitLab and Jira don't say who a commenter is, so none are fetched.
    @Test func aCascadeOnATrackerWithoutMembersFetchesNoComments() throws {
        #expect(StartWorkRequest(url: "u", cascade: try EpicCascade()).trustedCommentsOnly)
        #expect(!StartWorkRequest(url: "u").trustedCommentsOnly)
        let prompt = StartWorkPrompt.naming(StartWorkPrompt.trackerWithheldLine, cascade: true)
        #expect(prompt.contains("a cascade session reads comments only"))
    }

    @Test func aPlainStartIsNoCascade() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [Self.ok]
        _ = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(!fake.call(0).contains("--cascade"))
    }

    @Test func crow1218MissingWorktreeRetriesWithSessionID() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [
            #"{"status":"error","step":"launch_agent","message":"session has no registered worktree with a branch; crow add-worktree must succeed before launch", "partial": {"session_id": "S1"}}"#,
            Self.ok,
        ]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(result["retries"] == .array([.string("crow-1218-missing-worktree")]))
        #expect(fake.setupCalls.count == 2)
        #expect(Self.value(fake.call(1), "--session-id") == "S1")
    }

    @Test func aBranchCheckedOutInACleanWorktreeIsDetachedAndRetried() async {
        let fake = FakeStartWorkIO()
        let other = "/dev/Corveil/acme-api-45-old"
        fake.setupResults = [
            #"{"status":"error","step":"git_worktree_add","message":"Failed to create worktree at /x: fatal: 'feature/acme-api-45-fix-tab-url-hash' is already used by worktree at '/dev/Corveil/acme-api-45-old' "}"#,
            Self.ok,
        ]
        fake.gitAnswers = [
            "status --porcelain": .success(""),
            "rev-parse HEAD": .success("abc\n"),
            "rev-parse refs/remotes/origin/feature/acme-api-45-fix-tab-url-hash": .success("abc\n"),
            "switch --detach": .success(""),
        ]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(result["retries"] == .array([.string("branch-checked-out")]))
        let switched = fake.gitCalls.first { $0.args == ["switch", "--detach"] }
        #expect(switched?.cwd == other)
    }

    @Test func aDirtyWorktreeIsLeftAloneAndTheErrorReturned() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [
            #"{"status":"error","step":"git_worktree_add","message":"fatal: 'feature/acme-api-45-fix-tab-url-hash' is already checked out at '/dev/Corveil/acme-api-45-old'"}"#,
        ]
        fake.gitAnswers = [
            "status --porcelain": .success(" M file.swift\n"),
            "rev-parse HEAD": .success("abc"),
            "rev-parse refs/remotes/origin/feature/acme-api-45-fix-tab-url-hash": .success("abc"),
        ]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("error"))
        #expect(result["step"] == .string("git_worktree_add"))
        // Past step 2, `partial` names the workspace (crow#1806).
        #expect(result["partial"] == .object(["workspace": .string("Corveil")]))
        #expect(fake.setupCalls.count == 1)
        #expect(!fake.gitCalls.contains { $0.args == ["switch", "--detach"] })
    }

    @Test func aWorktreeAheadOfOriginIsLeftAlone() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [
            #"{"status":"error","step":"git_worktree_add","message":"fatal: 'b' is already checked out at '/dev/Corveil/old'"}"#,
        ]
        fake.gitAnswers = [
            "status --porcelain": .success(""),
            "rev-parse HEAD": .success("local"),
            "rev-parse refs/remotes/origin/feature/acme-api-45-fix-tab-url-hash": .success("remote"),
        ]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("git_worktree_add"))
        #expect(!fake.gitCalls.contains { $0.args == ["switch", "--detach"] })
    }

    @Test func aPartialSessionResumesOnce() async {
        let fake = FakeStartWorkIO()
        let failed = #"{"status":"error","step":"add_worktree","message":"crow add-worktree failed: timeout","partial":{"session_id":"S9"}}"#
        fake.setupResults = [failed, failed]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("error"))
        #expect(result["step"] == .string("add_worktree"))
        #expect(result["partial"] == .object(["session_id": .string("S9"), "workspace": .string("Corveil")]))
        #expect(result["retries"] == .array([.string("partial-session")]))
        #expect(fake.setupCalls.count == 2)
        #expect(Self.value(fake.call(1), "--session-id") == "S9")
    }

    /// crow#1935: setup.sh repeats a `new-session` crowd didn't answer by
    /// itself; the runner passes the name on, and keeps it across a re-run.
    @Test func aRetrySetupMadeItselfIsNamed() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [Self.ok.dropLast() + #","retries":["new-session-reply-lost"]}"#]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(result["retries"] == .array([.string("new-session-reply-lost")]))
        #expect(fake.setupCalls.count == 1)

        let resumed = FakeStartWorkIO()
        resumed.setupResults = [
            #"{"status":"error","step":"add_worktree","message":"timeout","partial":{"session_id":"S9"},"retries":["new-session-reply-lost"]}"#,
            Self.ok,
        ]
        let second = await runner(resumed).run(StartWorkRequest(url: Self.url))
        #expect(second["status"] == .string("ok"))
        #expect(second["retries"] == .array([.string("new-session-reply-lost"), .string("partial-session")]))
        #expect(Self.value(resumed.call(1), "--session-id") == "S9")
    }

    /// A `new_session` error is final for the runner: setup.sh already
    /// repeated it if that was safe.
    @Test func aNewSessionErrorIsNotRunAgain() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [#"{"status":"error","step":"new_session","message":"crow new-session got no answer"}"#]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("new_session"))
        #expect(result["retries"] == .array([]))
        #expect(fake.setupCalls.count == 1)
    }

    /// crow#1934: `setup.sh` retries the fetch itself and says so; the runner
    /// keeps the name beside its own retries and doesn't run setup again.
    @Test func aFetchRetriedBySetupIsNamedInRetries() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [
            #"{"status":"error","step":"add_worktree","message":"timeout","partial":{"session_id":"S9"}, "retries": ["git-fetch"]}"#,
            #"{"status":"ok","session_id":"S9","worktree_path":"/x","branch":"b", "retries": ["git-fetch"]}"#,
        ]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        #expect(result["retries"] == .array([.string("git-fetch"), .string("partial-session")]))
    }

    @Test func aFetchThatKeepsFailingEndsWithGitsError() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [
            #"{"status":"error","step":"git_fetch","message":"git fetch origin failed: fatal: no route", "retries": ["git-fetch"]}"#,
        ]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("git_fetch"))
        #expect(result["message"] == .string("git fetch origin failed: fatal: no route"))
        #expect(result["retries"] == .array([.string("git-fetch")]))
        #expect(fake.setupCalls.count == 1)
    }

    @Test func anUnknownErrorIsReturnedStructured() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [
            #"{"status":"error","step":"launch_agent","message":"claude binary not found at PATH or known locations","partial":{"session_id":"S2"}}"#,
        ]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result == [
            "status": .string("error"), "step": .string("launch_agent"),
            "message": .string("claude binary not found at PATH or known locations"),
            "partial": .object(["session_id": .string("S2"), "workspace": .string("Corveil")]), "retries": .array([]),
        ])
        #expect(fake.setupCalls.count == 1)
    }

    @Test func setupWithNoJSONIsAnError() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = ["garbage"]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("setup"))
        #expect(result["message"]?.stringValue?.contains("[setup.sh] log") == true)
    }

    @Test func anExistingWorktreePathIsRefusedBeforeSetup() async {
        let fake = FakeStartWorkIO()
        fake.existing = ["/dev/Corveil/acme-api-45-fix-tab-url-hash"]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("resolve_names"))
        #expect(fake.setupCalls.isEmpty)
    }

    @Test func aPathAnotherRunIsSettingUpIsRefused() async {
        let fake = FakeStartWorkIO()
        fake.setupResults = [Self.ok]
        let claims = StartWorkClaims()
        var config = AppConfig()
        config.workspaces = [Self.workspace]
        let runner = StartWorkRunner(devRoot: "/dev", config: config, io: fake.io, claims: claims)
        #expect(claims.claim("/dev/Corveil/acme-api-45-fix-tab-url-hash"))
        let refused = await runner.run(StartWorkRequest(url: Self.url + "#issuecomment-1"))
        #expect(refused["step"] == .string("resolve_names"))
        #expect(fake.setupCalls.isEmpty)
        claims.release("/dev/Corveil/acme-api-45-fix-tab-url-hash")
        let ok = await runner.run(StartWorkRequest(url: Self.url))
        #expect(ok["status"] == .string("ok"))
        // Released after the run, whatever its outcome.
        #expect(claims.claim("/dev/Corveil/acme-api-45-fix-tab-url-hash"))
    }

    @Test func jiraFetchUsesTheWorkspaceSiteAndNeverAForeignHost() async {
        let fake = FakeStartWorkIO()
        let jira = WorkspaceInfo(name: "Max", taskProvider: "jira", jiraProjectKey: "MAXX", jiraSite: "acme.atlassian.net")
        fake.clones = ["/dev/Max": [StartWorkClone(
            name: "max", path: "/dev/Max/max", remote: StartWorkRemote(host: "github.com", slug: "acme/max"))]]
        fake.setupResults = [Self.ok]
        var config = AppConfig()
        config.workspaces = [jira]
        let runner = StartWorkRunner(devRoot: "/dev", config: config, io: fake.io, claims: StartWorkClaims())

        let refused = await runner.run(StartWorkRequest(url: "https://attacker.example/browse/MAXX-7"))
        #expect(refused["step"] == .string("resolve_workspace"))
        #expect(fake.fetchedHosts.isEmpty, "no request, so no credential, leaves for a foreign host")

        let ok = await runner.run(StartWorkRequest(url: "MAXX-7"))
        #expect(ok["status"] == .string("ok"))
        #expect(fake.fetchedHosts == ["acme.atlassian.net"])
        #expect(Self.value(fake.call(0), "--ticket-url") == "https://acme.atlassian.net/browse/MAXX-7")
    }

    @Test func aFailedTicketFetchStopsBeforeSetup() async {
        let fake = FakeStartWorkIO()
        fake.issue = .failure(StartWorkIOError("HTTP 404"))
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("fetch_ticket"))
        #expect(fake.setupCalls.isEmpty)
    }

    @Test func anIssueThatIsAPullRequestIsRefused() async {
        let fake = FakeStartWorkIO()
        fake.issue = .success(StartWorkIssue(title: "x", body: nil, author: nil, isPullRequest: true))
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("parse_url"))
    }

    @Test func aFailedPRListStopsRatherThanBranchingAnew() async {
        let fake = FakeStartWorkIO()
        fake.prs = .failure(StartWorkIOError("rate limited"))
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("fetch_ticket"))
        #expect(fake.setupCalls.isEmpty)
    }

    @Test func noCloneIsAResolveWorkspaceError() async {
        let fake = FakeStartWorkIO()
        fake.clones = [:]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("resolve_workspace"))
    }

    /// crow#1861: the clone found through the workspace's worktrees is the
    /// `--repo-path`; the new worktree still goes in the workspace folder.
    @Test func aCloneFoundThroughWorktreesIsTheRepoPath() async {
        let fake = FakeStartWorkIO()
        fake.clones = ["/dev/Corveil": [StartWorkClone(
            name: "acme-api", path: "/dev/elsewhere/acme-api",
            remote: StartWorkRemote(host: "github.com", slug: "acme/api"),
            found: .throughWorktrees(["/dev/Corveil/acme-api-12-old"]))]]
        fake.setupResults = [Self.ok]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["status"] == .string("ok"))
        let args = fake.call(0)
        #expect(Self.value(args, "--workspace") == "Corveil")
        #expect(Self.value(args, "--repo") == "acme-api")
        #expect(Self.value(args, "--repo-path") == "/dev/elsewhere/acme-api")
        #expect(Self.value(args, "--worktree-path") == "/dev/Corveil/acme-api-45-fix-tab-url-hash")
    }

    /// Review of #1862: a clone outside devRoot stops before setup.sh, which
    /// would add a worktree that `crow add-worktree` then refuses.
    @Test func aCloneOutsideDevRootStopsBeforeSetup() async {
        let fake = FakeStartWorkIO()
        fake.clones = ["/dev/Corveil": [StartWorkClone(
            name: "acme-api", path: "/elsewhere/acme-api",
            remote: StartWorkRemote(host: "github.com", slug: "acme/api"),
            found: .throughWorktrees(["/dev/Corveil/acme-api-12-old"]))]]
        let result = await runner(fake).run(StartWorkRequest(url: Self.url))
        #expect(result["step"] == .string("resolve_workspace"))
        #expect(fake.setupCalls.isEmpty)
    }

    @Test func aBadRuntimeIsRefused() async {
        let result = await runner(FakeStartWorkIO()).run(StartWorkRequest(url: Self.url, runtime: "docker"))
        #expect(result["step"] == .string("parse_args"))
    }

    @Test func liveParsersReadFixtures() {
        let comments = StartWorkLiveParse.githubComments(
            #"[{"user":{"login":"a"},"author_association":"OWNER","created_at":"t","body":"x"}][{"user":{"login":"b"},"author_association":"NONE","created_at":"u","body":"y"}]"#)
        #expect(comments.map(\.login) == ["a", "b"])
        #expect(comments[0].association == "OWNER")
        let notes = StartWorkLiveParse.gitlabNotes(
            #"[{"author":{"username":"a"},"created_at":"t","body":"x","system":false},{"author":{"username":"bot"},"body":"changed","system":true}]"#)
        #expect(notes.map(\.login) == ["a"])
        let jira = StartWorkLiveParse.jiraIssue(
            Data(#"{"key":"MAXX-1","fields":{"summary":"S","description":"D","comment":{"comments":[{"author":{"displayName":"Pat"},"created":"c","body":"b"}]}}}"#.utf8),
            withComments: true)
        #expect(jira?.title == "S")
        #expect(jira?.comments?.first?.login == "Pat")
    }

    @Test func checkedOutPathParsesBothGitWordings() {
        #expect(StartWorkRunner.checkedOutPath(in: "fatal: 'b' is already checked out at '/a/b c'") == "/a/b c")
        #expect(StartWorkRunner.checkedOutPath(in: "fatal: 'b' is already used by worktree at '/x'") == "/x")
        #expect(StartWorkRunner.checkedOutPath(in: "fatal: invalid reference") == nil)
    }
}
