#!/usr/bin/env bash
# shellcheck disable=SC2034
# Tests for setup.sh's fetch step (crow#1934): one fetch at a time per clone,
# one retry, and git's own error, without credentials, in the result.
#
# Sources setup.sh (main is guarded) and runs setup_worktree in subshells
# against throwaway local repos. A `git` wrapper on PATH records each fetch's
# start and end, and can fail or hold it; everything else goes to the real git.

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1934-fetch-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# No operator git config: commit signing or a url rewrite would leak in.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

REAL_GIT="$(command -v git)"
export REAL_GIT FAKE="$TMP/fake"
mkdir -p "$TMP/bin" "$FAKE"
cat > "$TMP/bin/git" <<'SH'
#!/usr/bin/env bash
# In $FAKE: `log` gets start/end lines; `fail` holds how many fetches still
# fail; `barrier` holds how many must be running before any goes on; `hang`
# makes a fetch wait until the file is gone.
if [[ " $* " != *" fetch "* ]]; then exec "$REAL_GIT" "$@"; fi
echo start >> "$FAKE/log"
if [[ -f "$FAKE/hang" ]]; then
  echo $$ > "$FAKE/hung"
  while [[ -f "$FAKE/hang" ]]; do sleep 0.1; done
fi
if [[ -f "$FAKE/barrier" ]]; then
  for _ in $(seq 100); do
    [[ $(grep -c start "$FAKE/log") -ge $(cat "$FAKE/barrier") ]] && { touch "$FAKE/met"; break; }
    sleep 0.1
  done
fi
[[ ! -f "$FAKE/slow" ]] || sleep 0.3
left=$(cat "$FAKE/fail" 2>/dev/null || echo 0)
if [[ "$left" -gt 0 ]]; then
  echo $((left-1)) > "$FAKE/fail"
  cat "$FAKE/stderr" >&2
  status=1
else
  "$REAL_GIT" "$@"; status=$?
fi
echo end >> "$FAKE/log"
exit "$status"
SH
chmod +x "$TMP/bin/git"
PATH="$TMP/bin:$PATH"

reset_fake() { rm -rf "$FAKE"; mkdir -p "$FAKE"; }

# new_clone <name>: an origin with one commit, and a clone of it.
new_clone() {
  "$REAL_GIT" init -q -b main "$TMP/$1-src"
  "$REAL_GIT" -C "$TMP/$1-src" commit -q --allow-empty -m one
  "$REAL_GIT" clone -q --bare "$TMP/$1-src" "$TMP/$1.git"
  "$REAL_GIT" clone -q "$TMP/$1.git" "$TMP/$1"
}
move_origin() { # move_origin <name>
  "$REAL_GIT" -C "$TMP/$1-src" commit -q --allow-empty -m more
  "$REAL_GIT" -C "$TMP/$1-src" push -q "$TMP/$1.git" main
}

# shellcheck disable=SC1090
source "$SETUP_SH"
BASE_BRANCH=main
FETCH_RETRY_DELAY=0

# setup <repo path> <id>: fetch and create the worktree, then the result JSON.
setup() {
  ( REPO_PATH="$1"; WORKTREE_PATH="$TMP/wt-$2"; BRANCH="feature/$2"
    SESSION_RUNTIME=terminal; SESSION_ID=S
    setup_worktree && emit_result ) 2>"$TMP/err-$2"
}

echo "== parallel setups in one clone, origin moved =="
new_clone one
"$REAL_GIT" -C "$TMP/one" worktree add -q "$TMP/one-linked" -b linked
move_origin one
touch "$FAKE/slow"
setup "$TMP/one" a > "$TMP/out-a" & pa=$!
setup "$TMP/one" b > "$TMP/out-b" & pb=$!
setup "$TMP/one-linked" c > "$TMP/out-c" & pc=$!
wait "$pa" "$pb" "$pc"
for id in a b c; do
  contains "setup $id passes the fetch" "$(cat "$TMP/out-$id")" '"status":"ok"'
  lacks "setup $id needed no retry" "$(cat "$TMP/out-$id")" 'retries'
done
check "fetches ran one at a time, linked worktree included" \
  "start end start end start end" "$(tr '\n' ' ' < "$FAKE/log" | sed 's/ $//')"
check "origin/main moved" "$("$REAL_GIT" -C "$TMP/one.git" rev-parse main)" \
  "$("$REAL_GIT" -C "$TMP/one" rev-parse origin/main)"

echo "== different clones fetch in parallel =="
reset_fake
new_clone two
echo 2 > "$FAKE/barrier"
setup "$TMP/one" d > "$TMP/out-d" & pa=$!
setup "$TMP/two" e > "$TMP/out-e" & pb=$!
wait "$pa" "$pb"
check "both fetches were running at once" "yes" "$([[ -f "$FAKE/met" ]] && echo yes || echo no)"

echo "== fails once, then succeeds =="
reset_fake
echo 1 > "$FAKE/fail"
echo "error: cannot lock ref 'refs/remotes/origin/main'" > "$FAKE/stderr"
out=$(setup "$TMP/one" f)
contains "ends ok" "$out" '"status":"ok"'
contains "names the retry" "$out" '"retries": ["git-fetch"]'

echo "== keeps failing =="
reset_fake
echo 9 > "$FAKE/fail"
printf '%s\n' "fatal: C:\\x\tunable to access 'https://user:s3/cr@et@example.com/a.git?private_token=t0k': no \"route\"" > "$FAKE/stderr"
out=$(setup "$TMP/one" g)
contains "step is git_fetch" "$out" '"step":"git_fetch"'
contains "names the retry" "$out" '"retries": ["git-fetch"]'
contains "carries git's error" "$out" "unable to access 'https://example.com/a.git'"
check "tried twice" "2" "$(grep -c start "$FAKE/log")"
for secret in s3 cr@et user: t0k; do
  lacks "no $secret in the result" "$out" "$secret"
  lacks "no $secret in the log" "$(cat "$TMP/err-g")" "$secret"
done
if command -v jq >/dev/null 2>&1; then
  check "the result is valid JSON" "git_fetch" "$(jq -r .step <<< "$out")"
fi

reset_fake
new_clone bad
"$REAL_GIT" -C "$TMP/bad" remote set-url origin "$TMP/missing.git"
out=$(setup "$TMP/bad" h)
contains "a bad remote ends as git_fetch" "$out" '"step":"git_fetch"'
contains "with git's own words" "$out" "missing.git"

reset_fake
echo 9 > "$FAKE/fail"
{ printf 'x%.0s' $(seq 2000); echo; echo "fatal: the end"; } > "$FAKE/stderr"
out=$(setup "$TMP/one" i)
contains "a long error keeps its end" "$out" "fatal: the end"
check "and is cut" "yes" "$([[ ${#out} -lt 700 ]] && echo yes || echo no)"

reset_fake
echo 1 > "$FAKE/fail"
echo "error: x" > "$FAKE/stderr"
out=$(RETRIES='"other"'; setup "$TMP/one" m)
contains "a retry of another kind is kept beside it" "$out" '"retries": ["other", "git-fetch"]'

echo "== no flock(1), no perl, no lock file: the fetch still runs =="
mkdir -p "$TMP/noflock" "$TMP/noperl"
printf '#!/bin/sh\ntouch "%s/flock-used"\nexit 127\n' "$TMP" > "$TMP/noflock/flock"
printf '#!/bin/sh\ntouch "%s/perl-tried"\nexit 127\n' "$TMP" > "$TMP/noperl/perl"
chmod +x "$TMP/noflock/flock" "$TMP/noperl/perl"

lockless() { # lockless <description> <id>: moves origin, sets up, checks the ref
  reset_fake
  move_origin one
  contains "$1: ends ok" "$(setup "$TMP/one" "$2")" '"status":"ok"'
  check "$1: fetched once" "1" "$(grep -c start "$FAKE/log")"
  check "$1: origin/main moved" "$("$REAL_GIT" -C "$TMP/one.git" rev-parse main)" \
    "$("$REAL_GIT" -C "$TMP/one" rev-parse origin/main)"
}
OLD_PATH="$PATH"
PATH="$TMP/noflock:$OLD_PATH"; lockless "no flock(1)" n
check "flock(1) is never called" "no" "$([[ -e "$TMP/flock-used" ]] && echo yes || echo no)"
PATH="$TMP/noperl:$OLD_PATH"; lockless "no usable perl" o
check "the broken perl was the one found" "yes" "$([[ -e "$TMP/perl-tried" ]] && echo yes || echo no)"
PATH="$OLD_PATH"
rm -f "$TMP/one/.git/crow-fetch.lock"
mkdir "$TMP/one/.git/crow-fetch.lock"
lockless "a lock file that can't be opened" p
rmdir "$TMP/one/.git/crow-fetch.lock"

echo "== a lone setup, deterministic dispatch off: as before the lock =="
# The whole script, run as /crow-workspace and /crow-batch-workspace run it: no
# dispatch setting in the config (off is the default). The expected result is
# what setup.sh printed before crow#1934, byte for byte.
reset_fake
new_clone lone
move_origin lone
mkdir -p "$TMP/dev/.claude/bin" "$TMP/dev/Acme" "$TMP/home" "$TMP/nosleep"
echo '{"workspaces":[{"name":"Acme"}]}' > "$TMP/dev/.claude/config.json"
cat > "$TMP/dev/.claude/bin/crow" <<'SH'
#!/bin/sh
case "$1" in
  new-session) echo '{"session_id":"11112222-3333-4444-5555-666677778888","agent_runtime":"terminal"}' ;;
  *) echo '{}' ;;
esac
SH
printf '#!/bin/sh\necho "$@" >> "%s/slept"\n' "$TMP" > "$TMP/nosleep/sleep"
chmod +x "$TMP/dev/.claude/bin/crow" "$TMP/nosleep/sleep"
began=$SECONDS
out=$(HOME="$TMP/home" PATH="$TMP/nosleep:$PATH" bash "$SETUP_SH" \
  --dev-root "$TMP/dev" --workspace Acme --repo lone --repo-path "$TMP/lone" \
  --slug 1-x --branch feature/lone-1-x --worktree-path "$TMP/dev/Acme/lone-1-x" \
  --session-name lone-1-x --provider github --cli gh --base-branch main \
  --skip-launch --skip-assign --skip-project-status 2>"$TMP/err-lone")
check "same result, field for field" \
  "{\"status\":\"ok\",\"session_id\":\"11112222-3333-4444-5555-666677778888\",\"runtime\":\"terminal\",\"worktree_path\":\"$TMP/dev/Acme/lone-1-x\",\"branch\":\"feature/lone-1-x\"}" \
  "$out"
check "one fetch" "1" "$(grep -c start "$FAKE/log")"
check "no pause was added" "" "$(cat "$TMP/slept" 2>/dev/null)"
check "nor a wait for the lock" "yes" "$([[ $((SECONDS-began)) -lt 20 ]] && echo yes || echo no)"
check "the worktree starts at the fetched origin/main" \
  "$("$REAL_GIT" -C "$TMP/lone.git" rev-parse main)" \
  "$("$REAL_GIT" -C "$TMP/dev/Acme/lone-1-x" rev-parse HEAD)"

echo "== a holder that dies, or hangs, doesn't block later setups =="
reset_fake
touch "$FAKE/hang"
set -m # its own process group, so the whole setup can be killed at once
setup "$TMP/one" j > /dev/null & holder=$!
set +m
for _ in $(seq 100); do [[ -s "$FAKE/hung" ]] && break; sleep 0.1; done
check "the lock is held" "held" \
  "$(perl -MFcntl=:flock -e 'open(my $f, ">>", shift); print flock($f, LOCK_EX|LOCK_NB) ? "free" : "held"' "$TMP/one/.git/crow-fetch.lock")"
kill -9 -- "-$holder" 2>/dev/null
wait "$holder" 2>/dev/null
rm -f "$FAKE/hang"
began=$SECONDS
out=$(setup "$TMP/one" k)
contains "after a kill -9 the next setup passes" "$out" '"status":"ok"'
check "without waiting out the lock" "yes" "$([[ $((SECONDS-began)) -lt 20 ]] && echo yes || echo no)"

perl -MFcntl=:flock -e 'open(my $f, ">>", shift); flock($f, LOCK_EX); open(my $r, ">", shift); close $r; sleep 60' \
  "$TMP/one/.git/crow-fetch.lock" "$TMP/locked" & holder=$!
for _ in $(seq 100); do [[ -f "$TMP/locked" ]] && break; sleep 0.1; done
out=$(FETCH_LOCK_WAIT=1; setup "$TMP/one" l)
contains "a hung holder is waited for only so long" "$out" '"status":"ok"'
contains "and the log says so" "$(cat "$TMP/err-l")" "fetching anyway"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null

echo
echo "passed: $pass, failed: $fail"
[[ "$fail" -eq 0 ]]
