#!/usr/bin/env bash
# Tests for what setup.sh does beside the agent's launch: assigning the ticket
# and moving its board card don't hold the launch up, still happen, end when
# `gh` doesn't, and their warnings reach the result. And for the fetch the
# caller made already: --fetch-only and --origin-fetched.
#
# Runs the whole script against throwaway repos, with a fake `gh` and `crow`
# that write down when they were called.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The release build scaffolds from the twin; CI runs this against both.
SETUP_SH="${SETUP_SH:-$SCRIPT_DIR/setup.sh}"

pass=0; fail=0
check() { # check <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    pass=$((pass+1)); echo "  ok: $1"
  else
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    expected: [$2]"; echo "    actual:   [$3]"
  fi
}
contains() { # contains <description> <haystack> <needle>
  if [[ "$2" == *"$3"* ]]; then
    pass=$((pass+1)); echo "  ok: $1"
  else
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    [$2] does not contain [$3]"
  fi
}
lacks() { # lacks <description> <haystack> <needle>
  if [[ "$2" != *"$3"* ]]; then
    pass=$((pass+1)); echo "  ok: $1"
  else
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    [$2] contains [$3]"
  fi
}
# Wait up to 20 s for a line in the fakes' log.
wait_for() { local _; for _ in $(seq 200); do grep -q "$1" "$FAKE/log" 2>/dev/null && return 0; sleep 0.1; done; return 1; }
called() { grep -c "$1" "$FAKE/log" 2>/dev/null; }
# before <a> <b>: "yes" when the first line matching a is above the first matching b.
before() {
  local a b
  a=$(grep -n "$1" "$FAKE/log" | head -1 | cut -d: -f1); b=$(grep -n "$2" "$FAKE/log" | head -1 | cut -d: -f1)
  [[ -n "$a" && -n "$b" && "$a" -lt "$b" ]] && echo yes || echo no
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-housekeeping-test.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
trap 'touch "$TMP/fake/go" 2>/dev/null; rm -rf "$TMP"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
REAL_GIT="$(command -v git)"
export REAL_GIT FAKE="$TMP/fake" HOME="$TMP/home"
DEV="$TMP/dev"
mkdir -p "$TMP/bin" "$FAKE" "$HOME" "$DEV/.claude/bin" "$DEV/.claude/prompts" "$DEV/Acme"
echo '{"workspaces":[{"name":"Acme"}]}' > "$DEV/.claude/config.json"

cat > "$TMP/bin/git" <<'SH'
#!/usr/bin/env bash
case " $* " in *" fetch "*) echo "git fetch" >> "$FAKE/log" ;; *" ls-remote "*) echo "git ls-remote" >> "$FAKE/log" ;; esac
exec "$REAL_GIT" "$@"
SH
# $FAKE/hold: `gh issue edit` waits for $FAKE/go. $FAKE/refuse: it fails.
cat > "$TMP/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "issue edit"*)
    echo "gh assign begins" >> "$FAKE/log"
    if [[ -f "$FAKE/hold" ]]; then while [[ ! -f "$FAKE/go" ]]; do sleep 0.1; done; fi
    if [[ -f "$FAKE/refuse" ]]; then echo 'HTTP 403: "no" access' >&2; exit 1; fi
    echo "gh assign done" >> "$FAKE/log"
    echo "https://github.com/acme/widget/issues/5" ;;
  *projectItems*) echo '{"data":{"repository":{"issue":{"projectItems":{"nodes":[{"id":"ITEM","project":{"id":"PROJ"}}]}}}}}' ;;
  *ProjectV2SingleSelectField*) echo '{"data":{"node":{"field":{"id":"F","options":[{"id":"o1","name":"In progress"}]}}}}' ;;
  *updateProjectV2ItemFieldValue*) echo "gh board done" >> "$FAKE/log"; echo '{}' ;;
esac
SH
cat > "$DEV/.claude/bin/crow" <<'SH'
#!/usr/bin/env bash
echo "crow $1" >> "$FAKE/log"
case "$1" in
  new-session) echo '{"session_id":"11112222-3333-4444-5555-666677778888","agent_runtime":"sdk","agent_kind":"claude-code"}' ;;
  list-worktrees) echo '{"worktrees":[{"branch":"b"}]}' ;;
  start-agent) if [[ -f "$FAKE/nolaunch" ]]; then echo "no runner" >&2; exit 1; fi; echo '{}' ;;
  *) echo '{}' ;;
esac
SH
chmod +x "$TMP/bin/git" "$TMP/bin/gh" "$DEV/.claude/bin/crow"
printf '#!/bin/sh\necho "%s:$PATH"\n' "$TMP/bin" > "$TMP/bin/loginsh"; chmod +x "$TMP/bin/loginsh"
export SHELL="$TMP/bin/loginsh" PATH="$TMP/bin:$PATH"

"$REAL_GIT" init -q -b main "$TMP/src"
"$REAL_GIT" -C "$TMP/src" commit -q --allow-empty -m one
"$REAL_GIT" clone -q --bare "$TMP/src" "$TMP/origin.git"
"$REAL_GIT" clone -q "$TMP/origin.git" "$DEV/Acme/widget"
CLONE="$DEV/Acme/widget"

# A copy with shorter waits, so a stuck `gh` takes seconds here.
FAST="$TMP/setup-fast.sh"
sed -e 's/^HOUSEKEEPING_CALL_LIMIT=.*/HOUSEKEEPING_CALL_LIMIT=${TEST_LIMIT:-30}/' \
    -e 's/^HOUSEKEEPING_WAIT=.*/HOUSEKEEPING_WAIT=${TEST_WAIT:-20}/' "$SETUP_SH" > "$FAST"

fresh() { rm -rf "$FAKE"; mkdir -p "$FAKE"; echo hi > "$DEV/.claude/prompts/crow-prompt-$1.md"; }
# setup <n> [args]: stdout is the result, stderr goes to $TMP/err.
setup() {
  local n="$1"; shift
  bash "$FAST" --dev-root "$DEV" --workspace Acme --repo widget --repo-path "$CLONE" \
    --slug "$n" --branch "feature/$n" --worktree-path "$DEV/Acme/widget-$n" --session-name "$n" \
    --provider github --cli gh --base-branch main --primary \
    --ticket-url https://github.com/acme/widget/issues/5 --ticket-number 5 --ticket-title t \
    --prompt-content "$DEV/.claude/prompts/crow-prompt-$n.md" "$@" 2>"$TMP/err"
}

echo "== all goes well =="
fresh a
out=$(setup a)
check "the result is one line, and ok" "1" "$(grep -c '"status":"ok"' <<< "$out")"
check "and nothing else is on stdout" "1" "$(wc -l <<< "$out" | tr -d ' ')"
lacks "no warnings" "$out" warnings
check "the ticket was assigned" "1" "$(called 'gh assign done')"
check "its board card moved" "1" "$(called 'gh board done')"
contains "their log is passed on" "$(cat "$TMP/err")" "Project status set to In progress"
check "and not kept" "" "$(ls "$DEV/.claude/logs")"

echo "== gh is stuck: the agent starts, and the script doesn't wait for it =="
fresh b; touch "$FAKE/hold"
began=$SECONDS
out=$(TEST_WAIT=1 setup b)     # $(…) reads stdout to the end, as crowd does
contains "ends ok" "$out" '"status":"ok"'
check "while gh is still running" "0" "$(called 'gh assign done')"
check "in little time" "yes" "$([[ $((SECONDS-began)) -lt 15 ]] && echo yes || echo no)"
contains "the result says it is still running" "$out" "still running in the background (log: $DEV/.claude/logs/housekeeping-b-"
touch "$FAKE/go"
wait_for 'gh board done'
check "after the script is gone, the ticket is assigned" "1" "$(called 'gh assign done')"
check "and its board card moved" "1" "$(called 'gh board done')"
check "the agent had started first" "yes" "$(before 'crow start-agent' 'gh assign done')"
rm -rf "$DEV/.claude/logs"

echo "== the caller's process group is killed right after the launch =="
fresh c; touch "$FAKE/hold"
set -m
( setup c > "$TMP/out-c" ) & caller=$!
set +m
wait_for 'crow start-agent'; wait_for 'gh assign begins'
kill -HUP -- "-$caller" 2>/dev/null; kill -KILL -- "-$caller" 2>/dev/null
wait "$caller" 2>/dev/null
touch "$FAKE/go"
wait_for 'gh board done'
check "the ticket is still assigned" "1" "$(called 'gh assign done')"
check "and its board card still moved" "1" "$(called 'gh board done')"
rm -rf "$DEV/.claude/logs"

echo "== gh never answers: it is stopped, and the board card still moves =="
fresh d; touch "$FAKE/hold"
out=$(TEST_LIMIT=1 setup d)
contains "ends ok" "$out" '"status":"ok"'
contains "with the warning in the result" "$out" '"warnings": ["auto-assign failed (log: '
contains "the log says why" "$(cat "$DEV"/.claude/logs/housekeeping-d-*.log)" "gh issue didn't answer within 1s; stopped it"
check "the board card moved" "1" "$(called 'gh board done')"
rm -rf "$DEV/.claude/logs"

echo "== gh refuses =="
fresh e; touch "$FAKE/refuse"
out=$(setup e)
contains "a warning, not a failure" "$out" '"status":"ok"'
contains "in the result" "$out" '"warnings": ["auto-assign failed (log: '
contains "on stderr, as before" "$(cat "$TMP/err")" "[setup.sh] Warning: auto-assign failed"
contains "gh's own words are in the log" "$(cat "$DEV"/.claude/logs/housekeeping-e-*.log)" 'HTTP 403: "no" access'
if command -v jq >/dev/null 2>&1; then
  check "the result is valid JSON" "ok" "$(jq -r .status <<< "$out")"
fi
rm -rf "$DEV/.claude/logs"

echo "== the launch fails: the ticket is still assigned, as before =="
fresh f; touch "$FAKE/nolaunch"
out=$(setup f)
contains "the error is the launch's" "$out" '"step":"launch_agent"'
wait_for 'gh board done'
check "assigned" "1" "$(called 'gh assign done')"
rm -rf "$DEV/.claude/logs"

echo "== no log can be written: assigned before the launch =="
fresh g; touch "$DEV/.claude/logs"
out=$(setup g)
check "ends ok, on one line" "1" "$(wc -l <<< "$out" | tr -d ' ')"
check "assigned first" "yes" "$(before 'gh assign done' 'crow start-agent')"
rm -f "$DEV/.claude/logs"

echo "== nothing to do =="
fresh h
out=$(setup h --skip-assign --skip-project-status)
check "gh isn't called" "0" "$(called 'gh ')"
check "no log is made" "no" "$([[ -e "$DEV/.claude/logs" ]] && echo yes || echo no)"

echo "== a Jira ticket is moved by crow =="
fresh i
echo '{"workspaces":[{"name":"Acme","taskProvider":"jira"}]}' > "$DEV/.claude/config.json"
out=$(setup i)
contains "ends ok" "$out" '"status":"ok"'
check "through transition-ticket" "1" "$(called 'crow transition-ticket')"
check "gh isn't called" "0" "$(called 'gh ')"
echo '{"workspaces":[{"name":"Acme"}]}' > "$DEV/.claude/config.json"

echo "== --fetch-only =="
move_origin() { "$REAL_GIT" -C "$TMP/src" commit -q --allow-empty -m more; "$REAL_GIT" -C "$TMP/src" push -q "$TMP/origin.git" "HEAD:${1:-main}"; }
fresh j; move_origin
check "answers ok" '{"status":"ok"}' "$(bash "$SETUP_SH" --fetch-only --repo-path "$CLONE" 2>/dev/null)"
check "and fetched" "$("$REAL_GIT" -C "$TMP/origin.git" rev-parse main)" "$("$REAL_GIT" -C "$CLONE" rev-parse origin/main)"
check "calling nothing else" "git fetch" "$(cat "$FAKE/log")"
"$REAL_GIT" clone -q "$TMP/origin.git" "$TMP/bad"
"$REAL_GIT" -C "$TMP/bad" remote set-url origin "$TMP/missing.git"
fresh j
out=$(bash "$SETUP_SH" --fetch-only --repo-path "$TMP/bad" 2>/dev/null); status=$?
check "a failure exits 1" "1" "$status"
contains "as git_fetch" "$out" '"step":"git_fetch"'
check "after one try" "1" "$(called 'git fetch')"

echo "== --origin-fetched =="
fresh k
out=$(setup k --skip-assign --skip-project-status --origin-fetched)
contains "ends ok" "$out" '"status":"ok"'
check "with no fetch and no ls-remote" "0" "$(called 'git ')"

fresh l; move_origin pushed-meanwhile
out=$(setup l --skip-assign --skip-project-status --origin-fetched --pr-number 7 \
  --pr-url https://github.com/acme/widget/pull/7 --pr-branch pushed-meanwhile)
contains "a PR branch the clone lacks: ends ok" "$out" '"status":"ok"'
check "after one fetch" "1" "$(called 'git fetch')"
check "on that branch" "pushed-meanwhile" "$("$REAL_GIT" -C "$DEV/Acme/widget-l" rev-parse --abbrev-ref HEAD)"

echo "== a branch already on origin, or once there =="
fresh m; move_origin feature/m
out=$(setup m --skip-assign --skip-project-status)
check "one on origin is tracked" "origin/feature/m" \
  "$("$REAL_GIT" -C "$DEV/Acme/widget-m" rev-parse --abbrev-ref 'feature/m@{upstream}' 2>/dev/null)"
fresh n; move_origin feature/n
"$REAL_GIT" -C "$CLONE" fetch -q origin
"$REAL_GIT" -C "$TMP/origin.git" branch -q -D feature/n
out=$(setup n --skip-assign --skip-project-status)
contains "one deleted there since: ends ok" "$out" '"status":"ok"'
check "origin was asked" "1" "$(called 'git ls-remote')"
check "and the branch starts at main" "$("$REAL_GIT" -C "$CLONE" rev-parse origin/main)" \
  "$("$REAL_GIT" -C "$DEV/Acme/widget-n" rev-parse HEAD)"
fresh o
"$REAL_GIT" -C "$CLONE" config remote.origin.fetch '+refs/heads/main:refs/remotes/origin/main'
out=$(setup o --skip-assign --skip-project-status)
check "a clone that fetches only main still asks" "1" "$(called 'git ls-remote')"

echo
echo "passed: $pass, failed: $fail"
[[ "$fail" -eq 0 ]]
