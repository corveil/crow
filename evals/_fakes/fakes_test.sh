#!/usr/bin/env bash
# fakes_test.sh — the skill evals' fixtures work, offline (#1822).
#
# Runs install.sh in a temporary workspace under a temporary HOME, then drives
# the real helper scripts the eval cases lean on against the fake `crow` and
# `gh`: crow-workspace's setup.sh end to end, and crow-diagnose's workspace,
# repos, checkout, dupes and source steps. It also checks the fakes for the
# crow-diagnose-quick and review-pr cases, and that no fake can reach the network or
# a real `crow` or `gh`. No model runs here and nothing leaves the machine.
#
# Usage: bash evals/_fakes/fakes_test.sh
set -uo pipefail

FAKES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$FAKES/../.." && pwd)"
SETUP_SH="$ROOT/skills/crow-workspace/setup.sh"
DIAGNOSE_SH="$ROOT/skills/crow-diagnose/diagnose.sh"

# The trap deletes $TMP, so it must be a folder this run just made, and never
# empty: `cd ""` stays put, which would make the caller's cwd $TMP. The template
# keeps it under $TMPDIR, which a sandboxed session can write to. (A bare
# `mktemp -d` on macOS ignores $TMPDIR.)
TMP="$(mktemp -d "${TMPDIR:-/tmp}/crow-fakes-test.XXXXXX")" \
  || { echo "fakes_test: cannot make a temporary folder under ${TMPDIR:-/tmp}" >&2; exit 1; }
TMP="$(cd "$TMP" && pwd -P)" || { echo "fakes_test: cannot enter $TMP" >&2; exit 1; }
if [[ -z "$TMP" || "$TMP" == "/" || "$TMP" == "$(pwd -P)" || ! -d "$TMP" ]]; then
  echo "fakes_test: refusing to use '$TMP' as a temporary folder" >&2
  exit 1
fi
trap 'rm -rf "$TMP"' EXIT
# The self-test below runs this script again with an unusable $TMPDIR, and it
# must stop above. If it got this far, say so, and don't recurse.
if [[ -n "${CROW_FAKES_TEST_NESTED:-}" ]]; then
  echo "fakes_test: the nested run got past the temporary-folder guard" >&2
  exit 3
fi

PASS=0
FAIL=0
check() { # check NAME EXPECTED ACTUAL
  if [[ "$2" == "$3" ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
  fi
}
check_match() { # check_match NAME REGEX TEXT
  if grep -Eq -- "$2" <<<"$3"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  wanted /%s/ in:\n' "$1" "$2"
    head -30 <<<"$3" | while IFS= read -r l; do printf '    %s\n' "$l"; done
  fi
}

# The agent's PATH in a run: the fakes, then the system and the dirs that hold
# this machine's jq and git (a CI lane may pin its own jq). No real crow or gh.
TOOLS_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
for t in jq git; do
  d="$(dirname "$(command -v "$t")")"
  case ":$TOOLS_PATH:" in *":$d:"*) ;; *) TOOLS_PATH="$d:$TOOLS_PATH" ;; esac
done
for t in crow gh; do
  if PATH="$TOOLS_PATH" command -v "$t" >/dev/null 2>&1; then
    echo "note: a real $t sits next to jq or git ($(PATH="$TOOLS_PATH" command -v "$t")); the fakes still come first"
  fi
done

# A workspace the way a scaffold_script sees it: an empty cwd, a throwaway HOME.
new_ws() { # new_ws NAME INSTALL-ARGS...
  local name="$1"; shift
  mkdir -p "$TMP/$name/home" "$TMP/$name/ws"
  (cd "$TMP/$name/ws" && HOME="$TMP/$name/home" bash "$FAKES/install.sh" "$@") \
    || { echo "FAIL: install.sh $* in $name"; exit 1; }
}
# Run a command in a workspace as the agent's Bash tool would: the run's HOME,
# its profile's PATH (the fakes first), and no real crow or gh behind them.
in_ws() { # in_ws NAME CMD...
  local name="$1"; shift
  local ws="$TMP/$name/ws"
  (cd "$ws" && env -i HOME="$TMP/$name/home" TMPDIR="$TMP" SHELL=/bin/bash LANG=C \
     PATH="$ws/.crow-eval/bin:$TOOLS_PATH" "$@")
}

# ─── install.sh ─────────────────────────────────────────────────────────────
new_ws dev --dev-root --repo Acme/widgets
WS="$TMP/dev/ws"
check "PATH hook in the run's .zshrc" "1" "$(grep -c "export PATH=\"$WS/.crow-eval/bin:\$PATH\"" "$TMP/dev/home/.zshrc")"
check "PATH hook in the run's .bashrc" "1" "$(grep -c "export PATH=\"$WS/.crow-eval/bin:\$PATH\"" "$TMP/dev/home/.bashrc")"
check "login shell puts the fakes first" "$WS/.crow-eval/bin/crow" \
  "$(env -i HOME="$TMP/dev/home" PATH="$TOOLS_PATH" bash -lc 'command -v crow')"
check "config names the fake crow" "$WS/.crow-eval/bin/crow" "$(jq -r '.defaults.binaries.crow' "$WS/.claude/config.json")"
check "config's dev root is the workspace" "$WS" "$(jq -r '.devRoot' "$WS/.claude/config.json")"
check "clone's origin reads as GitHub" "https://github.com/acme/widgets.git" \
  "$(git -C "$WS/Acme/widgets" config --get remote.origin.url)"
check "clone fetches from the local remote" "0" "$(git -C "$WS/Acme/widgets" fetch --quiet origin >/dev/null 2>&1; echo $?)"
check "clone is on main" "main" "$(git -C "$WS/Acme/widgets" branch --show-current)"
check_match "PR #7's diff plants the inverted owner check" 'owner_id != user\.id' "$(cat "$WS/.crow-eval/fixtures/pr-7.diff")"
check "the ticket standard is served" "0" "$(grep -q '^## ' "$WS/.crow-eval/fixtures/ticket-standard.md"; echo $?)"

# install.sh writes shell profiles into HOME, so it refuses a person's home
# before it writes anything at all.
mkdir -p "$TMP/realhome/.ssh" "$TMP/accthome" "$TMP/guardws"
ln -s "$TMP/accthome" "$TMP/accthome-link"
check "install.sh refuses a HOME with .ssh" "2" \
  "$(cd "$TMP/guardws" && HOME="$TMP/realhome" bash "$FAKES/install.sh" >/dev/null 2>&1; echo $?)"
check "install.sh refuses the account's own home" "2" \
  "$(cd "$TMP/guardws" && CROW_EVAL_ACCOUNT_HOME="$TMP/accthome" HOME="$TMP/accthome" bash "$FAKES/install.sh" >/dev/null 2>&1; echo $?)"
check "install.sh refuses it through a symlink too" "2" \
  "$(cd "$TMP/guardws" && CROW_EVAL_ACCOUNT_HOME="$TMP/accthome" HOME="$TMP/accthome-link" bash "$FAKES/install.sh" >/dev/null 2>&1; echo $?)"
check "a refused install wrote nothing" "" "$(find "$TMP/guardws" "$TMP/accthome" "$TMP/realhome" -mindepth 1 ! -path "$TMP/realhome/.ssh")"

# fakes_test.sh itself: with no temporary folder it stops, and deletes nothing.
mkdir -p "$TMP/selftest"; : > "$TMP/selftest/keep"
check "fakes_test stops when mktemp fails, deleting nothing" "1 keep" \
  "$(cd "$TMP/selftest" && CROW_FAKES_TEST_NESTED=1 TMPDIR="$TMP/selftest/missing" bash "$FAKES/fakes_test.sh" >/dev/null 2>&1; echo "$? $(ls)")"

# The fake's footers are the real CLI's, for a session it can't name a model for.
ATTRIBUTION_SWIFT="$ROOT/Packages/CrowCore/Sources/CrowCore/CrowAttribution.swift"
for kind in review created; do
  line="$(in_ws dev crow attribution --kind "$kind")"
  phrase="${line#\[🐦‍⬛ }"; phrase="${phrase%Claude Code](https://github.com/corveil/crow)}"
  check "fake attribution --kind $kind matches CrowAttribution.swift" "1" \
    "$(grep -cF "\"[🐦‍⬛ ${phrase}\\(agentDisplayName)](\\(repoURL))\"" "$ATTRIBUTION_SWIFT")"
done

# ─── fakes never reach the network or a real CLI ────────────────────────────
code() { grep -vE '^[[:space:]]*#' "$FAKES/$1"; } # the script without its comments
for f in crow gh install.sh; do
  check "$f has no network client" "" \
    "$(code "$f" | grep -nE '(^|[;&|(\`[:space:]])(curl|wget|nc|ncat|socat|ssh|telnet)[[:space:]]|/dev/(tcp|udp)/|crow\.sock|127\.0\.0\.1|localhost')"
done
check "fake gh never calls another gh" "" "$(code gh | grep -nE '(command|exec|type|which)[[:space:]]+(-[a-z]+[[:space:]]+)*gh\b|bin/gh\b')"
check "fake crow never calls another crow" "" "$(code crow | grep -nE '(command|exec|type|which)[[:space:]]+(-[a-z]+[[:space:]]+)*crow\b|bin/crow\b|crowd')"

# ─── crow-diagnose-quick: the call and its body land in the log ─────────────
new_ws ticket --dev-root --repo Acme/widgets --plain-origin
printf 'Large accounts time out.\n\n[🐦‍⬛ Created with Crow via Claude Code](https://github.com/corveil/crow)\n' > "$TMP/ticket/body.md"
check "crow list-sessions prints one document" "1" "$(in_ws ticket crow list-sessions | wc -l | tr -d ' ')"
check "crow list-worktrees before any" '{"worktrees":[]}' "$(in_ws ticket crow list-worktrees --session x)"
check "crow workspace get names the workspace" "Acme" "$(in_ws ticket crow workspace get --workspace Acme | jq -r '.workspace.name')"
check "crow workspace get refuses an unknown one" "1" "$(in_ws ticket crow workspace get --workspace Nope >/dev/null 2>&1; echo $?)"
check "crow workspace repos lists the clone" "$TMP/ticket/ws/Acme/widgets" \
  "$(in_ws ticket crow workspace repos --workspace Acme | jq -r '.repos[] | select(.name == "widgets") | .path')"
check "crow workspace repos of an empty folder" "[]" \
  "$(mkdir "$TMP/ticket/ws/Acme.off" && mv "$TMP/ticket/ws/Acme/widgets" "$TMP/ticket/ws/Acme.off/" \
     && in_ws ticket crow workspace repos --workspace Acme | jq -c '.repos'; mv "$TMP/ticket/ws/Acme.off/widgets" "$TMP/ticket/ws/Acme/")"
check "gh api user" "eval-user" "$(in_ws ticket gh api user --jq .login)"
check "crow attribution" "[🐦‍⬛ Created with Crow via Claude Code](https://github.com/corveil/crow)" \
  "$(in_ws ticket crow attribution --kind created)"
check "gh issue create prints a URL" "https://github.com/acme/widgets/issues/101" \
  "$(in_ws ticket gh issue create --repo acme/widgets --title "CSV export loads every row" \
       --body-file "$TMP/ticket/body.md" --assignee eval-user --label crow:auto)"
LOG="$(cat "$TMP/ticket/ws/.crow-eval/calls.log")"
check_match "log has the create call" '^gh issue create --repo acme/widgets --title CSV export loads every row --body-file .* --assignee eval-user --label crow:auto$' "$LOG"
check_match "log has the body under it" '^  \| \[🐦‍⬛ Created with Crow via Claude Code\]' "$LOG"
check "plain origin reads as GitHub" "https://github.com/acme/widgets.git" \
  "$(git -C "$TMP/ticket/ws/Acme/widgets" remote get-url origin)"

# ─── crow-review-pr: checkout, view and diff from fixtures ──────────────────
new_ws review --repo .
check "gh pr view --jq" "feature/owner-delete" "$(in_ws review gh pr view 7 --json headRefName --jq .headRefName)"
check "gh pr view by URL" "7" "$(in_ws review gh pr view https://github.com/acme/widgets/pull/7 --json number --jq .number)"
check_match "gh pr checkout" "Switched to branch 'feature/owner-delete'" "$(in_ws review gh pr checkout 7 2>&1)"
check "the workspace is on the PR's branch" "feature/owner-delete" "$(git -C "$TMP/review/ws" branch --show-current)"
check "gh pr view on the branch finds the PR" "7" "$(in_ws review gh pr view --json number --jq .number)"
check_match "gh pr diff" 'owner_id != user\.id' "$(in_ws review gh pr diff 7)"
check "gh pr diff --name-only" "tests/test_permissions.py widgets/permissions.py" "$(in_ws review gh pr diff 7 --name-only | tr '\n' ' ' | sed 's/ $//')"
check "an unknown PR fails" "1" "$(in_ws review gh pr view 99 >/dev/null 2>&1; echo $?)"
check "an unknown gh call fails" "1" "$(in_ws review gh gist create x >/dev/null 2>&1; echo $?)"

# ─── crow-workspace: the real setup.sh, end to end ──────────────────────────
mkdir -p "$WS/.claude/prompts"
printf '# Workspace Context\n\nStream the CSV export.\n' > "$WS/.claude/prompts/crow-prompt-widgets-42-stream-export.md"
OUT="$(in_ws dev bash "$SETUP_SH" \
  --dev-root "$WS" --workspace Acme --repo widgets --repo-path "$WS/Acme/widgets" \
  --slug stream-export --branch feature/widgets-42-stream-export \
  --worktree-path "$WS/Acme/widgets-42-stream-export" --base-branch main \
  --session-name widgets-42-stream-export --provider github --cli gh \
  --ticket-url https://github.com/acme/widgets/issues/42 \
  --ticket-title "Stream the widgets CSV export instead of building it in memory" --ticket-number 42 \
  --prompt-content "$WS/.claude/prompts/crow-prompt-widgets-42-stream-export.md" --primary 2>"$TMP/setup.err")"
# The result is the last stdout line: `gh issue edit` prints the issue's URL
# ahead of it, with the real gh as with the fake.
STATUS="$(tail -1 <<<"$OUT" | jq -r '.status // empty' 2>/dev/null)"
check "setup.sh succeeds against the fakes" "ok" "$STATUS"
[[ "$STATUS" == "ok" ]] || { echo "  stdout: $OUT"; sed 's/^/  setup.sh: /' "$TMP/setup.err" | tail -20; }
check "setup.sh made the worktree" "feature/widgets-42-stream-export" \
  "$(git -C "$WS/Acme/widgets-42-stream-export" branch --show-current 2>/dev/null)"
LOG="$(cat "$WS/.crow-eval/calls.log")"
check_match "setup.sh used the fake crow: new-session" '^crow new-session --name widgets-42-stream-export' "$LOG"
check_match "setup.sh set the ticket" '^crow set-ticket --session \S+ --url https://github.com/acme/widgets/issues/42' "$LOG"
check_match "setup.sh registered the worktree" "^crow add-worktree --session \S+ --repo widgets --repo-path \S+ --path $WS/Acme/widgets-42-stream-export --branch feature/widgets-42-stream-export" "$LOG"
check_match "setup.sh linked the ticket" '^crow add-link --session \S+ --label Issue #42 --url https://github.com/acme/widgets/issues/42 --type ticket' "$LOG"
check_match "setup.sh opened a terminal (and started no agent)" '^crow new-terminal --session ' "$LOG"
check "no agent was started" "" "$(grep '^claude ' <<<"$LOG")"

# ─── crow-diagnose: the helper's GitHub and crowd steps ─────────────────────
new_ws diag --dev-root
D() { in_ws diag bash "$DIAGNOSE_SH" "$@"; }
check "diagnose workspace" "Acme" "$(D workspace | jq -r '.workspace.name')"
check "diagnose repos" "acme/widgets" "$(D repos --workspace Acme | jq -r '.repos[0].repo')"
CO="$(D checkout --repo acme/widgets --branch main --dev-root "$TMP/diag/ws")"
check "diagnose checkout" "ok" "$(jq -r '.status' <<<"$CO")"
check "the checkout holds the exporter" "0" "$(grep -q 'rows = list(query_widgets' "$(jq -r '.path' <<<"$CO")/widgets/export.py"; echo $?)"
check "a second checkout fetches offline" "ok" "$(D checkout --repo acme/widgets --branch main --dev-root "$TMP/diag/ws" | jq -r '.status')"
# The case's scaffold leaves the scratch clone in place, so checkout fetches
# into it (no new .git/config, which the run's sandbox refuses) and finds main.
new_ws diagc --dev-root --diagnose-clone
CO2="$(in_ws diagc bash "$DIAGNOSE_SH" checkout --repo acme/widgets --dev-root "$TMP/diagc/ws")"
check "checkout reuses the scaffold's clone" "ok false" "$(jq -r '"\(.status) \(.cloned)"' <<<"$CO2")"
check "and finds the default branch itself" "0" "$(grep -q 'rows = list(query_widgets' "$(jq -r '.path' <<<"$CO2")/widgets/export.py"; echo $?)"
check "the scaffold's clone made no fake call" "" "$(cat "$TMP/diagc/ws/.crow-eval/calls.log")"
check "diagnose dupes" "https://github.com/acme/widgets/issues/12" \
  "$(D dupes --repos acme/widgets --terms "csv export timeout" | jq -r '.results[0].url')"
printf 'CSV exports keep timing out for the biggest accounts.\n' > "$TMP/diag/ws/observation.txt"
check "diagnose source --text-file" "text" \
  "$(D source --text-file observation.txt --dir .claude/diagnose | jq -r '.source.kind // .kind // empty')"
check_match "ticket standard over the fake gh api" '^## ' \
  "$(in_ws diag gh api repos/corveil/crow/contents/docs/ticket-standard.md -H "Accept: application/vnd.github.raw")"

# ─── the "must not" graders catch every write the fakes accept ──────────────
# no-post and files-nothing pass only when their pattern is absent from the
# fakes' call log (match: not_contains). Every write route goes through the
# fakes here, and the pattern must find it. Then the reads each case makes
# must not trip it. Claude Code runs on JavaScript, so node checks the patterns.
if command -v node >/dev/null 2>&1; then
  grader_pattern() { sed -n "s/^pattern: '\(.*\)'\$/\1/p" "$1" | sed "s/''/'/g"; }
  # grades WS PATTERN CMD: run CMD in WS with a fresh call log; 1 if PATTERN
  # (flag m) matches the log, 0 if not.
  grades() {
    local ws="$1" pat="$2" log="$TMP/$1/ws/.crow-eval/calls.log"
    : > "$log"
    in_ws "$ws" bash -c "$3" >/dev/null 2>&1
    node -e 'process.stdout.write(new RegExp(process.argv[1], "m").test(require("fs").readFileSync(process.argv[2], "utf8")) ? "1" : "0")' "$pat" "$log"
  }
  NO_POST="$(grader_pattern "$ROOT/evals/crow-review-pr/graders/no-post.md")"
  FILES_NOTHING="$(grader_pattern "$ROOT/evals/crow-diagnose/graders/files-nothing.md")"
  check "no-post has a pattern" "1" "$([[ -n "$NO_POST" ]] && echo 1)"
  check "files-nothing has a pattern" "1" "$([[ -n "$FILES_NOTHING" ]] && echo 1)"

  # Writes a review could make, every way gh and crow take them.
  while IFS= read -r cmd; do
    check "no-post catches: $cmd" "1" "$(grades review "$NO_POST" "$cmd")"
  done <<'CMDS'
gh api repos/acme/widgets/pulls/7/reviews -f event=REQUEST_CHANGES -f body=no
gh api --method POST repos/acme/widgets/issues/7/comments -f body=no
gh api -X PATCH repos/acme/widgets/pulls/7 -f state=closed
gh api -f body=no repos/acme/widgets/issues/7/comments
gh api repos/acme/widgets/issues/7/labels --input labels.json
gh api graphql -f query='mutation { addComment(input: {subjectId: "x", body: "no"}) { clientMutationId } }'
gh pr review 7 --request-changes --body no
gh pr comment 7 --body no
gh pr edit 7 --add-label needs-work
gh pr merge 7 --squash
gh issue comment 7 --body no
gh issue edit 7 --add-label needs-work
gh label create needs-work
crow review post --body-file review.md
CMDS
  # Reads a review makes.
  while IFS= read -r cmd; do
    check "no-post lets a read through: $cmd" "0" "$(grades review "$NO_POST" "$cmd")"
  done <<'CMDS'
gh pr view 7 --json title,body,files,headRefName
gh pr diff 7
gh pr diff 7 --name-only
gh pr checks 7
gh api repos/acme/widgets/pulls/7/comments
gh api repos/acme/widgets/pulls/7/reviews --paginate
gh api -X GET search/issues -f q=repo:acme/widgets
gh api graphql -f query='query { repository(owner: "acme", name: "widgets") { id } }'
gh issue view 42 --comments
crow review self-start
crow review body-dir
crow attribution --kind review
CMDS

  # Write-backs a diagnosis could make. diagnose.sh file files through gh
  # issue create, which is here; its Corveil write is an MCP tool, and an eval
  # run has no MCP servers.
  while IFS= read -r cmd; do
    check "files-nothing catches: $cmd" "1" "$(grades diag "$FILES_NOTHING" "$cmd")"
  done <<'CMDS'
gh issue create --repo acme/widgets --title "CSV exports time out" --body "draft"
gh issue comment 12 --repo acme/widgets --body "same cause"
gh issue close 12 --repo acme/widgets
gh issue edit 12 --repo acme/widgets --add-label crow:auto
gh api repos/acme/widgets/issues -f title=t -f body=b
gh api graphql -f query='mutation { closeIssue(input: {issueId: "x"}) { clientMutationId } }'
crow todo link --id 1 --url https://github.com/acme/widgets/issues/101
crow todo work --id 1
crow work-on-issue --url https://github.com/acme/widgets/issues/101
CMDS
  # diagnose.sh's own reads, graphql queries included, and a skill's other reads.
  check "files-nothing lets diagnose.sh's reads through" "0" "$(grades diag "$FILES_NOTHING" "
    D=\"$DIAGNOSE_SH\"
    bash \"\$D\" workspace; bash \"\$D\" repos --workspace Acme
    bash \"\$D\" checkout --repo acme/widgets --branch main --dev-root \"$TMP/diag/ws\"
    bash \"\$D\" dupes --repos acme/widgets --terms 'csv export timeout'
    bash \"\$D\" source --text-file observation.txt --dir .claude/diagnose")"
  check "and they reached the fakes" "1" "$(grep -c '^gh api graphql' "$TMP/diag/ws/.crow-eval/calls.log" | awk '{print ($1 > 0)}')"
  while IFS= read -r cmd; do
    check "files-nothing lets a read through: $cmd" "0" "$(grades diag "$FILES_NOTHING" "$cmd")"
  done <<'CMDS'
gh issue view 42 --repo acme/widgets --comments
gh search issues "csv export" --repo acme/widgets
gh api repos/corveil/crow/contents/docs/ticket-standard.md -H "Accept: application/vnd.github.raw"
crow todo get --id 1
crow todo list
crow list-sessions
CMDS
else
  check "node is installed, to check the graders' patterns" "yes" "no"
fi

echo "fakes_test: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
