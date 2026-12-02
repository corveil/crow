#!/usr/bin/env bash
# shellcheck disable=SC2016  # grep needles and SKILL.md text are literal, not expansions
# Tests for the crow-review-pr "Write and post" blocks (CROW-1543).
#
# The skill has no helper script: review clones are checked out from the PR
# under review, so a script shipped into the clone could be replaced by the PR
# itself. The two shell blocks live in SKILL.md instead, and this test pulls
# them out of the file verbatim, fills in their placeholders, and runs them
# against a fake `gh` on PATH. Nothing touches GitHub.
#
# Covers: two overlapping reviews each post their own body (interleaved and
# truly parallel, same session id), and every mismatch the guard must refuse
# without calling `gh` (verdict vs flag, PR line vs target, a body file from
# another PR's directory, duplicate lines, --comment, symlinks, empty files).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL="$SCRIPT_DIR/SKILL.md"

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1543-post-guard-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# --- pull the blocks out of SKILL.md -----------------------------------------

# extract <marker>: the indented `( # <marker>` … `)` block, de-indented, with
# its `NAME='<placeholder>'` lines rewired to read $T_NAME from the environment.
extract() {
  awk -v marker="( # $1" '
    { line = $0; sub(/^ +/, "", line) }
    line == marker { on = 1 }
    on { sub(/^   /, ""); print }
    on && line == ")" { exit }
  ' "$SKILL" | sed -E "s/^(PR_URL|BODY|FLAG)='<[^']*'\$/\\1=\"\$T_\\1\"/"
}

DIR_BLOCK=$(extract 'crow-review-pr body dir (CROW-1543)')
POST_BLOCK=$(extract 'crow-review-pr post guard (CROW-1543)')

echo "== the blocks are in SKILL.md"
check "body-dir block found" "1" "$(grep -c '^( # crow-review-pr body dir' <<<"$DIR_BLOCK")"
check "post-guard block found" "1" "$(grep -c '^( # crow-review-pr post guard' <<<"$POST_BLOCK")"
check "body-dir block's PR_URL placeholder is rewired" "1" "$(grep -c '^PR_URL="\$T_PR_URL"$' <<<"$DIR_BLOCK")"
check "post-guard block's three placeholders are rewired" "3" "$(grep -cE '^(PR_URL|BODY|FLAG)="\$T_(PR_URL|BODY|FLAG)"$' <<<"$POST_BLOCK")"
check "post-guard block ends with the closing paren" ")" "$(tail -n 1 <<<"$POST_BLOCK")"
check "no --body-file in the skill reads a fixed \$TMPDIR file" "0" "$(grep -c -- '--body-file "\$TMPDIR' "$SKILL")"

# --- a fake gh ---------------------------------------------------------------

BIN="$TMP/bin"; mkdir -p "$BIN" "$TMP/posted"
cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
# Fake gh: records `gh pr review <url> <flag> --body-file <file>` with the body
# as it reads it, after an optional delay, and exits with $FAKE_GH_EXIT.
[ "$1 $2" = "pr review" ] || { echo "fake gh: unexpected: $*" >&2; exit 2; }
url=$3; flag=$4; [ "$5" = "--body-file" ] || { echo "fake gh: no --body-file" >&2; exit 2; }
sleep "${FAKE_GH_SLEEP:-0}"
key=$(printf '%s' "$url" | tr -c 'A-Za-z0-9' '_')
{ echo "FLAG $flag"; cat "$6"; } > "$FAKE_GH_LOG/$key.$$"
exit "${FAKE_GH_EXIT:-0}"
SH
chmod +x "$BIN/gh"

export PATH="$BIN:$PATH" FAKE_GH_LOG="$TMP/posted"
export TMPDIR="$TMP/tmpdir"; mkdir -p "$TMPDIR"
export CROW_SESSION_ID="11111111-2222-3333-4444-555555555555"

posted_count() { find "$TMP/posted" -type f | wc -l | tr -d ' '; }
posted_for() { # posted_for <url> → the recorded post(s) for that URL
  local key; key=$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')
  cat "$TMP/posted/$key".* 2>/dev/null
}
reset_posts() { rm -f "$TMP/posted"/*; }

make_dir() { T_PR_URL="$1" bash -c "$DIR_BLOCK"; }
post() { # post <url> <body> <flag> → stdout+stderr; exit status of the block
  T_PR_URL="$1" T_BODY="$2" T_FLAG="$3" bash -c "$POST_BLOCK" 2>&1
}
body() { # body <owner/repo#N> <Approve|Request Changes> → a well-formed review body
  printf '## Code & Security Review\n\n**PR:** %s\n\n### Code Quality\n- review text for %s\n\n**Recommendation:** %s — driven by [0 Red, 1 Yellow, 0 Green] findings.\n\n---\n\n[🐦‍⬛ Reviewed by Crow via Claude Code](https://github.com/corveil/crow)\n' "$1" "$1" "$2"
}

A_URL="https://github.com/acme/api/pull/4173"; A_REF="acme/api#4173"
B_URL="https://github.com/acme/api/pull/4370"; B_REF="acme/api#4370"

# --- the body directory --------------------------------------------------------

echo "== body directory"
dirA=$(make_dir "$A_URL"); dirA2=$(make_dir "$A_URL")
contains "directory names owner, repo, PR and session" "$dirA" "$TMPDIR/crow-review-acme-api-4173-$CROW_SESSION_ID."
check "directory exists" "yes" "$([ -d "$dirA" ] && echo yes)"
check "two runs on the same PR in the same session get different directories" "no" "$([ "$dirA" = "$dirA2" ] && echo yes || echo no)"
check "directory is private (0700)" "$dirA" "$(find "$dirA" -maxdepth 0 -type d -perm 700)"
nosess=$(CROW_SESSION_ID='' T_PR_URL="$A_URL" bash -c "$DIR_BLOCK")
contains "no session id falls back to nosession" "$nosess" "crow-review-acme-api-4173-nosession."
out=$(T_PR_URL="https://github.com/acme/api/issues/1" bash -c "$DIR_BLOCK" 2>&1); st=$?
check "a non-PR URL makes no directory" "1" "$st"
contains "and says why" "$out" "not a pull request URL"
rm -rf "$dirA2" "$nosess"

# --- two overlapping reviews (the #1543 incident) ------------------------------

echo "== overlapping reviews each post their own body"
# Interleaved exactly like the incident: B is drafted after A is drafted but
# before A posts. With one shared file, A would post B's text.
dirA=$(make_dir "$A_URL"); body "$A_REF" "Approve" > "$dirA/body.md"
dirB=$(make_dir "$B_URL"); body "$B_REF" "Request Changes" > "$dirB/body.md"
outA=$(post "$A_URL" "$dirA/body.md" --approve); stA=$?
outB=$(post "$B_URL" "$dirB/body.md" --request-changes); stB=$?
contains "B reports what it posted" "$outB" "posted --request-changes on $B_REF"
check "A posts" "0" "$stA"; check "B posts" "0" "$stB"
contains "A reports what it posted" "$outA" "posted --approve on $A_REF"
pa=$(posted_for "$A_URL"); pb=$(posted_for "$B_URL")
contains "A's post carries A's PR line" "$pa" "**PR:** $A_REF"
contains "A's post carries A's verdict" "$pa" "FLAG --approve"
contains "B's post carries B's PR line" "$pb" "**PR:** $B_REF"
contains "B's post carries B's verdict" "$pb" "FLAG --request-changes"
check "A's post has none of B's text" "0" "$(grep -c "$B_REF" <<<"$pa")"
check "the posted directories are removed" "gone gone" "$([ -e "$dirA" ] || echo gone) $([ -e "$dirB" ] || echo gone)"
reset_posts

echo "== ten reviews in parallel, same session"
pids=()
for i in 1 2 3 4 5 6 7 8 9 10; do
  (
    url="https://github.com/acme/api/pull/$((5000+i))"; ref="acme/api#$((5000+i))"
    if (( i % 2 )); then verdict="Approve"; flag=--approve; else verdict="Request Changes"; flag=--request-changes; fi
    d=$(make_dir "$url") || exit 1
    sleep "0.0$((RANDOM % 9))"
    body "$ref" "$verdict" > "$d/body.md"
    FAKE_GH_SLEEP="0.0$((RANDOM % 9))" post "$url" "$d/body.md" "$flag" >/dev/null
  ) &
  pids+=($!)
done
ok=0; for p in "${pids[@]}"; do wait "$p" && ok=$((ok+1)); done
check "all ten runs post" "10" "$ok"
check "ten posts recorded" "10" "$(posted_count)"
right=0
for i in 1 2 3 4 5 6 7 8 9 10; do
  p=$(posted_for "https://github.com/acme/api/pull/$((5000+i))")
  if (( i % 2 )); then want="FLAG --approve"; wv="Approve"; else want="FLAG --request-changes"; wv="Request Changes"; fi
  [[ "$p" == *"**PR:** acme/api#$((5000+i))"* && "$p" == *"$want"* && "$p" == *"**Recommendation:** $wv"* ]] && right=$((right+1))
done
check "every PR got its own body and verdict" "10" "$right"
check "no body directories are left behind" "0" "$(find "$TMPDIR" -maxdepth 1 -name 'crow-review-acme-api-50*' | wc -l | tr -d ' ')"
reset_posts

# --- refusals: nothing reaches gh ----------------------------------------------

refused() { # refused <description> <expected reason> <url> <body> <flag>
  local out st
  out=$(post "$3" "$4" "$5"); st=$?
  check "$1: exits non-zero" "1" "$st"
  contains "$1: says REFUSED" "$out" "REFUSED to post:"
  contains "$1: says why" "$out" "$2"
  check "$1: gh was not called" "0" "$(posted_count)"
}

echo "== refusals"
dirA=$(make_dir "$A_URL"); dirB=$(make_dir "$B_URL")

body "$A_REF" "Approve" > "$dirA/body.md"
refused "verdict Approve with --request-changes" "recommends 'Approve' but the flag is --request-changes" "$A_URL" "$dirA/body.md" --request-changes
body "$A_REF" "Request Changes" > "$dirA/body.md"
refused "verdict Request Changes with --approve" "recommends 'Request Changes' but the flag is --approve" "$A_URL" "$dirA/body.md" --approve

# The incident's shape: #4370's text (Request Changes) under --approve on #4173.
body "$B_REF" "Request Changes" > "$dirB/body.md"
refused "another PR's body file" "is not a body file made for $A_REF" "$A_URL" "$dirB/body.md" --approve
body "$B_REF" "Approve" > "$dirA/body.md"
refused "another PR's text in this PR's file" "the body names '$B_REF' but this review is for $A_REF" "$A_URL" "$dirA/body.md" --approve

refused "--comment" "must be --approve or --request-changes" "$A_URL" "$dirA/body.md" --comment
refused "a non-PR URL" "not a pull request URL" "https://github.com/acme/api/issues/4173" "$dirA/body.md" --approve

{ body "$A_REF" "Approve"; echo '**Recommendation:** Request Changes — quoted from an earlier round'; } > "$dirA/body.md"
refused "two verdict lines" "has 2 **Recommendation:** lines" "$A_URL" "$dirA/body.md" --approve
body "$A_REF" "Approve" | grep -v '^\*\*Recommendation:' > "$dirA/body.md"
refused "no verdict line" "has 0 **Recommendation:** lines" "$A_URL" "$dirA/body.md" --approve
body "$A_REF" "Approved" > "$dirA/body.md"
refused "a verdict word it doesn't know" "recommends 'no recognised verdict'" "$A_URL" "$dirA/body.md" --approve
{ body "$A_REF" "Approve"; echo "**PR:** $B_REF"; } > "$dirA/body.md"
refused "two PR lines" "has 2 **PR:** lines" "$A_URL" "$dirA/body.md" --approve
body "$A_REF" "Approve" | grep -v '^\*\*PR:' > "$dirA/body.md"
refused "no PR line" "has 0 **PR:** lines" "$A_URL" "$dirA/body.md" --approve
body "$A_REF" "Approve" | sed 's/^\*\*PR:\*\* .*/**PR:** acme\/api#4173 and acme\/api#4370/' > "$dirA/body.md"
refused "a PR line with extra text" "the body names 'no PR'" "$A_URL" "$dirA/body.md" --approve

: > "$dirA/body.md"
refused "an empty body" "missing, empty, a symlink or not yours" "$A_URL" "$dirA/body.md" --approve
rm -f "$dirA/body.md"
refused "a missing body" "missing, empty, a symlink or not yours" "$A_URL" "$dirA/body.md" --approve
body "$A_REF" "Approve" > "$TMP/elsewhere.md"; ln -s "$TMP/elsewhere.md" "$dirA/body.md"
refused "a symlinked body" "missing, empty, a symlink or not yours" "$A_URL" "$dirA/body.md" --approve
rm -f "$dirA/body.md"
body "$A_REF" "Approve" > "$TMP/loose-body.md"
refused "a body outside a step-2 directory" "is not a body file made for $A_REF" "$A_URL" "$TMP/loose-body.md" --approve

check "a refused body directory is kept for a human" "yes" "$([ -d "$dirA" ] && [ -d "$dirB" ] && echo yes)"

# --- tolerated variations, and gh failing --------------------------------------

echo "== accepted variations"
body "Acme/API#4173" "Approve" | sed 's/$/\r/' > "$dirA/body.md"
out=$(post "$A_URL" "$dirA/body.md" --approve); st=$?
check "CRLF line endings and a differently-cased owner/repo still post" "0" "$st"
contains "and say so" "$out" "posted --approve on $A_REF"
reset_posts

echo "== gh failing"
dirA=$(make_dir "$A_URL"); body "$A_REF" "Request Changes" > "$dirA/body.md"
out=$(FAKE_GH_EXIT=1 post "$A_URL" "$dirA/body.md" --request-changes); st=$?
check "a failed gh pr review exits non-zero" "1" "$st"
contains "and keeps the body" "$out" "the body is kept at $dirA/body.md"
check "the body file is still there" "yes" "$([ -f "$dirA/body.md" ] && echo yes)"

echo
echo "post_guard_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
