#!/usr/bin/env bash
# Unit tests for scripts/parity.sh: a gate is skipped only when it passed on
# exactly its current inputs, a file it reads but doesn't list fails it, and one
# failing gate neither hides nor stops the others. Runs a copy of the script in
# a throwaway clone with made-up gates.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

pass=0; fail=0
check() { # check <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    pass=$((pass+1)); echo "  ok: $1"
  else
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    expected: [$2]"; echo "    actual:   [$3]"
  fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-parity-test.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT
unset CI PARITY_VERBOSE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export PARITY_JOBS=2 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

R="$TMP/repo"
mkdir -p "$R/scripts" "$R/a" "$R/ab" "$R/b"
cp "$SCRIPT_DIR/parity.sh" "$R/scripts/parity.sh"
echo one > "$R/a/in.txt"; echo near > "$R/ab/in.txt"; echo two > "$R/b/in.txt"
printf 'ignored.txt\n' > "$R/.gitignore"
g() { git -C "$1" -c user.name=t -c user.email=t@example.com "${@:2}" >/dev/null 2>&1; }
g "$R" init; g "$R" add -A; g "$R" commit -m init

# Each gate notes that it ran, then passes unless its input says "bad".
export RAN="$TMP/ran"
export PARITY_GATES_FILE="$TMP/gates"
cat > "$PARITY_GATES_FILE" <<'GATES'
gate A|a|echo A >> "$RAN"; ! grep -q bad a/in.txt
gate B|b|echo B >> "$RAN"; ! grep -q bad b/in.txt
gate W|-|echo W >> "$RAN"; test -f a/in.txt -a -f b/in.txt
GATES

ran="" rc=0 out=""
run() { # run <root> [args…] → $ran (the gates that ran, sorted), $rc, $out
  : > "$RAN"
  out=$(bash "$1/scripts/parity.sh" "${@:2}" 2>&1); rc=$?
  ran=$(sort "$RAN" | tr -d '\n')
}

run "$R"; check "the first run runs every gate" "ABW 0" "$ran $rc"
run "$R"; check "nothing changed: only the whole-tree gate runs" "W 0" "$ran $rc"
echo more >> "$R/ab/in.txt"
run "$R"; check "a folder whose name only starts with an input's is not that input" "W 0" "$ran $rc"
echo changed > "$R/a/in.txt"
run "$R"; check "an edited input runs its gate, and only that one" "AW 0" "$ran $rc"
g "$R" add -A; g "$R" commit -m edit
run "$R"; check "committing the content that passed runs nothing" "W 0" "$ran $rc"
touch "$R/a/in.txt"
run "$R"; check "a new mtime alone runs nothing" "W 0" "$ran $rc"
echo new > "$R/b/new.txt"
run "$R"; check "a new untracked file in an input folder runs its gate" "BW 0" "$ran $rc"
rm "$R/b/new.txt"
run "$R"; check "and removing it returns to the content that passed" "W 0" "$ran $rc"
echo x > "$R/b/ignored.txt"
run "$R"; check "a file git ignores is not an input" "W 0" "$ran $rc"
chmod +x "$R/b/in.txt"
run "$R"; check "the executable bit is part of the content" "BW 0" "$ran $rc"
chmod -x "$R/b/in.txt"

echo bad > "$R/a/in.txt"
run "$R"; check "a failing gate fails the run" "AW 1" "$ran $rc"
check "and is named on the last line" "  gate A" "$(tail -1 <<< "$out")"
run "$R"; check "a failure is never remembered" "AW 1" "$ran $rc"
echo bad > "$R/b/in.txt"
run "$R"; check "one failure doesn't stop the other gates" "ABW 1" "$ran $rc"
g "$R" checkout -- .
run "$R"; check "reverting both returns to content that passed" "W 0" "$ran $rc"

run "$R" --fresh; check "--fresh runs every gate" "ABW 0" "$ran $rc"
echo fresh > "$R/a/in.txt"; run "$R" --fresh
run "$R"; check "and remembers what passed" "W 0" "$ran $rc"
g "$R" checkout -- .
: > "$RAN"; CI=true bash "$R/scripts/parity.sh" >/dev/null 2>&1
check "CI runs every gate" "ABW" "$(sort "$RAN" | tr -d '\n')"
run "$R" "gate b" --fresh; check "a word picks gates, in any case" "B 0" "$ran $rc"
run "$R" nothing-like-this; check "a word that matches no gate is an error, not a pass" " 2" "$ran $rc"

g "$R" worktree add "$TMP/wt" -b other
run "$TMP/wt"; check "another worktree of the clone shares the passes" "W 0" "$ran $rc"

sed -i.bak 's/^gate B.*/&; true/' "$PARITY_GATES_FILE"
run "$R"; check "a changed command runs its gate again" "BW 0" "$ran $rc"
find "$R/.git/crow-parity" -type f -exec touch -t 202001010000 {} +
run "$R"; check "a pass over a week old is not used" "ABW 0" "$ran $rc"

echo 'gate U|a|cat b/in.txt' > "$PARITY_GATES_FILE"
run "$R"; check "reading a file the gate doesn't list fails it" "1" "$rc"
# The first run of gate E edits the real input after the gate's copy was taken.
export LATE="$R/a/in.txt" ONCE="$TMP/once"
cat > "$PARITY_GATES_FILE" <<'GATES'
gate E|a|echo E >> "$RAN"; [[ -e "$ONCE" ]] || { : > "$ONCE"; echo late >> "$LATE"; }
GATES
run "$R"; run "$R"; check "content edited while a gate ran isn't credited with its pass" "E 0" "$ran $rc"
run "$R"; check "and is once the gate has run on it" " 0" "$ran $rc"

# A gate may be skipped here only because CI always runs it, so every gate's
# script must be a step in ci.yml (a comment naming it doesn't count).
CI_YML="$SCRIPT_DIR/../.github/workflows/ci.yml"
missing=$(unset PARITY_GATES_FILE; bash "$SCRIPT_DIR/parity.sh" --list \
  | sed -n 's/^    .*bash \([^ ]*\.sh\)$/\1/p' | sort -u | while read -r s; do
    grep -v '^ *#' "$CI_YML" | grep -E "bash $s( |\$)" >/dev/null || echo "$s"
  done)
check "every gate also runs in CI" "" "$missing"

echo "parity_test: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
