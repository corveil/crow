# Drafting tickets from the {PRODUCT} {TAG} test pass

We ran a test pass of {PRODUCT} {TAG} (repo `{REPO}`). The operator wants the findings filed as GitHub issues: one epic plus sub-tickets. Your job is to draft some of the sub-tickets.

**Don't file, comment on, label or change anything on GitHub or in production.** This is read-only work.

## The spec

Every draft must meet the ticket standard: `{RUN}/file/ticket-standard.md`. Read all of it first. The sections, in order:

1. Observation
2. Diagnosis
3. Shape
4. Acceptance and verification: **Done when**, plus **Verify after release** in the standard's list format
5. Out of scope
6. `---` and the Provenance line

Don't add the Crow attribution line; the lead adds it.

### Shape
Each draft is "One ticket". It opens with the line `Part of #EPIC ({TAG} test pass findings).` Leave `#EPIC` as written; the lead fills in the number.

### Observation
The source is the test record. Quote the relevant part of the case's result note verbatim, in a blockquote, plus the finding text.
- The db dump is `{RUN}/dbdump/results/*.json`.
- The cases are `{RUN}/cases/*.json`.
- Link the release page {PLAN_URL} and give the case id.
- Redact any key, token or customer data as `[redacted]`.

### Diagnosis
- Cite the code at **origin/main**:
  - `git -C {CLONE} show origin/main:<path>`
  - `git -C {CLONE} grep -n <pat> origin/main -- <paths>`
- Don't check out, switch or edit the clone.
- If main has fixed it since `{TAG}`, recommend **already fixed** instead of writing a draft.
- Keep what was observed separate from what you infer, and give a Confidence level.

### Evidence
Get repro details from:
- the findings file `{RUN}/findings.md`;
- the scripts and state under `{RUN}/`;
- the lead's transcript `{TRANSCRIPT}`, if given. It is JSONL and large: grep or jq for keywords, and never read it whole.

### Duplicates
Search open AND closed issues and PRs:
- `gh -R {REPO} issue list --search "<words>" --state all`
- `gh search prs --repo {REPO} "<words>"`

`gh` and `git fetch` need `dangerouslyDisableSandbox: true`. If an issue or PR already covers the finding, report it as a duplicate with the link instead of drafting.

### Verify after release
Agent checks are read-only against prod. Anything that writes is `needs: human`.

### Style
Plain, short sentences. The title says what's wrong, in words a user would use.

## Output

- Each draft goes to `{RUN}/file/drafts/<NN>-<slug>.md`. The first line is `# <title>`, then the body.
- Append one line per draft to `{RUN}/file/drafts/<group>.jsonl`:

  ```
  {"file": "...", "title": "...", "labels": [...], "findings": [<numbers>], "confidence": "high|medium|low"}
  ```

  - Labels must exist in the repo (`gh label list -R {REPO}`).
  - Always include `triaged`, plus `bug` or `enhancement` and a priority if the repo uses them.
  - Never `crow:auto`.
- Return a short list of drafts (title, file, labels). List any finding you recommend NOT filing (duplicate, already fixed, or won't do) with the reason and a link.

## Your group: {GROUP}, draft numbers {RANGE}

{FINDINGS}
