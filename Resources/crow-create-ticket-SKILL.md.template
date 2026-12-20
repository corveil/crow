---
name: crow-create-ticket
description: >-
  Create a ticket (a GitHub issue, a GitLab issue or a Jira work item) from a
  title and a description, assigned to the user and labeled for Crow's
  auto-pickup. Use when the user asks to create or file a ticket or issue
  through Crow, or for Crow to pick up.
---

# Crow Create Ticket

Create a new ticket (GitHub issue via `gh`, GitLab issue via `glab`, or Jira work item
via the **`jira` MCP server**) for a repo/project in the current Crow workspace,
assigned to the invoking user and labeled `crow:auto`. For GitHub/GitLab, Crow's
auto-pickup queue then implements it. (Jira's auto-pickup isn't wired — the label is
for parity/board visibility — but the work item is created **with an assignee in one
step**, which `acli` could never do; CROW-528.)

## Ticket standard

A ticket filed from an **observation** (a Corveil FollowUp, a meeting remark, a Slack
thread, or a Scratch item) should be a **diagnosed ticket**. Write its body to the
[ticket standard](https://github.com/corveil/crow/blob/main/docs/ticket-standard.md)
(`docs/ticket-standard.md` in the Crow repo; the decision is
[ADR 0031](https://github.com/corveil/crow/blob/main/docs/adr/0031-observations-are-diagnosed-before-they-become-tickets.md)).
It defines the body sections (Observation, Diagnosis, Shape, Acceptance and
verification, Out of scope, and a Provenance footer), the epic format
`/crow-cascade-epic` reads, and the outcomes that aren't tickets: commitment,
duplicate, needs info and won't do.

To read it from a dev root that has no Crow checkout:

```bash
gh api repos/corveil/crow/contents/docs/ticket-standard.md -H "Accept: application/vnd.github.raw"
```

Both the link and the command read the standard on `main`, which may be newer than this
Crow build. Follow the version you read there.

**Epics and `crow:auto`:** when the standard's Shape is an **epic**, file the epic
issue and every sub-ticket in **wave 2 or later** *without* `crow:auto` (drop
`--label "crow:auto"` in Step 4, or `crow:auto` from Jira's `labels`). Crow's
auto-create watcher starts a work session for any `crow:auto` issue that has none.
Labeled, the epic gets a session of its own, and a later-wave sub-ticket starts
before its dependencies merge. Step 5's missing-label fallback doesn't apply to
issues filed without the label. Wave-1 sub-tickets and single tickets keep the
label as usual. Report the unlabeled issues in Step 6, and point the operator to
`/crow-cascade-epic <epic-url>` to run them.

## Important: Sandbox Bypass

All `gh`, `glab`, and `git` commands require `dangerouslyDisableSandbox: true` because
they communicate over the network (TLS) or read outside the sandbox-allowed
directories. They will fail with TLS certificate errors otherwise.

## Arguments

- `$ARGUMENTS` — the ticket title (required) and an optional body.
  - The first quoted string is the **title**.
  - Any remaining text (including multiple lines) is the **body**.
  - If no title can be determined, ask the user for one before proceeding.

Examples:
```
/crow-create-ticket "Fix tab URL hash routing"
/crow-create-ticket "Add JWT validation" The /auth endpoint should reject expired tokens.
```

## Activation

This skill activates when:
- User invokes `/crow-create-ticket` command
- User asks to "create a ticket", "file an issue", or "open an issue" in Crow

## Configuration

Configuration is at `{devRoot}/.claude/config.json` (managed by the Crow app), the
same file used by `/crow-workspace`. It maps each workspace to a provider/cli/host:

```json
{
  "devRoot": "/Users/name/Dev",
  "workspaces": {
    "Corveil": { "provider": "github", "cli": "gh" },
    "MyGitLab": { "provider": "gitlab", "cli": "glab", "host": "gitlab.example.com" }
  },
  "defaults": { "provider": "github", "cli": "gh" }
}
```

### Provider Detection

| Workspace `taskProvider` | Tool         | Notes                       |
|--------------------------|--------------|-----------------------------|
| `github` (or unset)      | gh           | —                           |
| `gitlab`                 | glab         | workspace `host`            |
| `jira`                   | `jira` MCP   | project `jiraProjectKey`   |

When a workspace sets `taskProvider: "jira"`, tasks live in Jira (code/PRs still on the
workspace's GitHub/GitLab repo). Use the `jira_*` MCP tools instead of `gh`/`glab` for
the steps below.

## Instructions

You are creating a new ticket from the title/body in `$ARGUMENTS`. Follow these steps.
All `gh`/`glab`/`git` commands below require `dangerouslyDisableSandbox: true`.

### Step 1: Parse the title and body

Extract the title (required) and optional body from `$ARGUMENTS` per the **Arguments**
rules above. If there is no usable title, ask the user for one and stop until provided.

The body is the text the user provided (or empty). It MUST end with the Crow
attribution footer (see **Step 4b** and `${CLAUDE_SKILL_DIR}/../crow-attribution/FOOTER.md`):
a blank line, then the line `crow attribution --kind created` prints, copied
as-is into the body.
Do NOT add any other footer — no "Generated with Claude Code" line and no co-author
trailer. The Crow attribution is the only footer. (The ticket standard's
`Provenance:` line is part of the body: it goes just above the attribution line.)

### Step 2: Determine the target repo and provider

1. Read the config: `cat {devRoot}/.claude/config.json`
2. If the user named a specific repo, use it. Otherwise, scan the repos in each
   configured workspace and match against the title/body by keyword (the same
   scoring approach as `/crow-workspace`: direct name match, workspace mention,
   keyword matches). Pick the highest-scoring repo.
3. If no repo clearly matches, or several are tied, **ask the user** which repo to
   file the ticket against. Do not guess.
4. Resolve the workspace's `provider`, `cli`, and (for GitLab) `host` from config,
   falling back to `defaults`.
5. Derive the canonical repo identifier from the repo's git remote:
   ```bash
   git -C {repo_path} remote get-url origin
   ```
   - GitHub → parse `OWNER/REPO` from the URL.
   - GitLab → parse the `org/repo` (group/subgroup) path from the URL.

### Step 3: Resolve the current user's login

**GitHub:**
```bash
gh api user --jq .login
```

**GitLab (non-default host):**
```bash
GITLAB_HOST={host} glab api user --jq '.username'
```

**Jira (`jira` MCP):** the assignee is the Jira server's configured account —
i.e. its `JIRA_USERNAME` email. `jira_create_issue`'s `assignee` param accepts that
email directly, so no separate account-id lookup is needed. (If you need to confirm
the resolved account, call `jira_get_user_profile {email}`.)

### Step 4: Create the issue (assigned + labeled `crow:auto`)

First print the footer and write the body file (**Step 4b**). `$TMPDIR/crow-ticket-body-$CROW_SESSION_ID.md`
holds the user-provided body, a blank line, then the footer line. It is named for this
session because every session shares `$TMPDIR`: a fixed name lets two sessions filing at
once post each other's body (CROW-1543). Write it with your
file-writing tool, and pass it by file, never inline: the shell would expand any
`$(…)`, backtick or `$VAR` in an inline body.

**Exception:** an epic issue, and a sub-ticket in wave 2 or later, is filed
**without** `--label "crow:auto"` (see **Epics and `crow:auto`** under **Ticket
standard**).

**GitHub:**
```bash
gh issue create --repo OWNER/REPO \
  --title "TITLE" \
  --body-file "$TMPDIR/crow-ticket-body-$CROW_SESSION_ID.md" \
  --assignee "{login}" \
  --label "crow:auto"
```
- If the user-provided body is empty, the body file holds just the attribution footer —
  never pass an empty body, or `gh` would open an interactive editor.

**GitLab (non-default host):**
```bash
GITLAB_HOST={host} glab issue create --repo {org/repo} \
  --title "TITLE" \
  --description "$(cat "$TMPDIR/crow-ticket-body-$CROW_SESSION_ID.md")" \
  --assignee "{username}" \
  --label "crow:auto" \
  --yes
```

**Jira (`jira` MCP):** call `jira_create_issue` with `project_key` =
`jiraProjectKey`, `issue_type` `Task`, `summary` = `TITLE`, `description` = the body
file's contents (including the attribution footer), `assignee` = the email from Step 3, and
`additional_fields` `{"labels":["crow:auto"]}` — so the work item is created already
assigned, the core fix in CROW-522. There is no missing-label fallback to run (Step 5
is GitHub/GitLab-only); Jira accepts arbitrary labels.

### Step 4b: Attribution (REQUIRED)

See `${CLAUDE_SKILL_DIR}/../crow-attribution/FOOTER.md` for the full rules. Print this session's footer
(like every `crow` command, run it with `dangerouslyDisableSandbox: true`):

```bash
crow attribution --kind created
```

It prints one line naming the harness and, when Crow knows it, the model, e.g.
`[🐦‍⬛ Created with Crow via Claude Code · claude-opus-5-5](https://github.com/corveil/crow)`.
The body MUST end with a blank line followed by that line, copied verbatim.

If the command fails, or its output is not one line that starts with `[🐦‍⬛ Created with Crow via ` and ends with `](https://github.com/corveil/crow)`, use this line instead:

```
[🐦‍⬛ Created with Crow via Claude Code](https://github.com/corveil/crow)
```

- Copy the printed line into the body file as text. Never put `$(crow attribution …)` or any other `${…}` / `$(…)` expansion in the body: it silently fails inside single-quoted heredocs and the literal text leaks into the issue body (#447).
- Don't add, edit or guess a model yourself. If the printed line has none, file it without one.
- Do not modify the URL — the link target is always `https://github.com/corveil/crow`, never a fork or a derived value from the local git remote.
- Do not wrap the line in additional formatting (no blockquote, no extra brackets, no surrounding text).
- This line MUST appear in every issue body — GitHub, GitLab, or Jira — and whether or not the user supplied any body text.

### Step 5: Missing-label fallback

If `issue create` fails because the `crow:auto` label does not exist in the repo,
create it once, then retry Step 4:

**GitHub:**
```bash
gh label create "crow:auto" --repo OWNER/REPO \
  --color FBCA04 --description "Crow auto-pickup"
```

**GitLab:**
```bash
GITLAB_HOST={host} glab label create --repo {org/repo} \
  --name "crow:auto" --color "#FBCA04" --description "Crow auto-pickup"
```

### Step 6: Report the result

`issue create` prints the URL of the new issue. Report it back to the user along with
the repo, assignee, and `crow:auto` label so they can confirm Crow will pick it up.

## Notes

- This skill only creates the ticket. Crow's auto-pickup queue (driven by the
  `crow:auto` label) is responsible for starting implementation — do not also set up a
  worktree or session here. Use `/crow-workspace` for that.
- Assignee is resolved dynamically (`gh api user` / `glab api user` / the `jira` MCP
  server's configured `JIRA_USERNAME`); never hardcode a login or accountId.
- All `gh`, `glab`, and `git` commands require `dangerouslyDisableSandbox: true`.
