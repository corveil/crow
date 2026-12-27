#!/usr/bin/env bash
# Unit tests for cascade.sh (CROW-1312): wave layering and plan validation,
# ticket-state classification, cascade-contract drift, the resume point
# (current_wave / to_launch / start_wave), and watch's exit codes.
#
# Drives cascade.sh as a subprocess against a fake `gh` (GraphQL answers from
# fixture files) and a fake `crow` (list-sessions / list-links), so nothing
# touches GitHub or a running daemon.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CASCADE_SH="$SCRIPT_DIR/cascade.sh"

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1312-cascade-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FIX="$TMP/fixtures"
mkdir -p "$FIX"
export FIX

# Fake gh: `-F number=N` → $FIX/issue-N.json, `-F url=…/pull/N` → $FIX/pr-N.json.
# A missing fixture is an outage (exit 1), which is how "unknown" is exercised.
cat > "$TMP/fake-gh" <<'SH'
#!/usr/bin/env bash
f=""
for a in "$@"; do
  case "$a" in
    number=*) f="$FIX/issue-${a#number=}.json" ;;
    url=*)    f="$FIX/pr-${a##*/}.json" ;;
  esac
done
[[ -n "$f" && -f "$f" ]] || { echo "HTTP 502: fake outage" >&2; exit 1; }
cat "$f"
SH
# Fake crow: list-sessions → $FIX/sessions.json, list-links → $FIX/links-<id>.json.
# FAKE_CROW_FAIL makes list-sessions fail; FAKE_CROW_GARBAGE makes it print
# something that is not a session list.
cat > "$TMP/fake-crow" <<'SH'
#!/usr/bin/env bash
case "$1" in
  list-sessions)
    # FAKE_CROW_FAILS=N fails the first N calls (counted in $FIX/crow-fails).
    if [[ -n "${FAKE_CROW_FAILS:-}" ]]; then
      n=$(cat "$FIX/crow-fails" 2>/dev/null || echo 0)
      if (( n < FAKE_CROW_FAILS )); then echo $((n + 1)) > "$FIX/crow-fails"; echo "crow: socket timeout" >&2; exit 1; fi
    fi
    [[ -n "${FAKE_CROW_FAIL:-}" ]] && { echo "crow: socket timeout" >&2; exit 1; }
    [[ -n "${FAKE_CROW_GARBAGE:-}" ]] && { echo '{"error": "no daemon"}'; exit 0; }
    cat "$FIX/sessions.json" ;;
  list-links)    f="$FIX/links-$3.json"; [[ -f "$f" ]] && cat "$f" || echo '{"links":[]}' ;;
  *) exit 1 ;;
esac
SH
# Fake jq, only for the fail-closed tests: FAKE_JQ_VERSION overrides
# `--version`, FAKE_JQ_BREAK makes any program containing that text fail to
# compile (what jq 1.6 did to 1.7-only syntax), and FAKE_JQ_BLANK makes it
# print a blank line and exit 0 — which jq 1.6's `-e` reads as success
# (PR #1313 review). `with_fake_jq bash …` runs the command with `jq` as an
# exported function, not a script named `jq` on PATH: macOS Parental Controls
# refuses an unsigned script run under a real tool's name (CROW-1641).
with_fake_jq() (
  # shellcheck disable=SC2329  # called by the scripts under test, through export -f
  jq() {
    if [[ "${1:-}" == "--version" && -n "${FAKE_JQ_VERSION:-}" ]]; then echo "$FAKE_JQ_VERSION"; return 0; fi
    local a
    for a in "$@"; do
      if [[ -n "${FAKE_JQ_BREAK:-}" && "$a" == *"$FAKE_JQ_BREAK"* ]]; then
        echo "jq: error: syntax error (fake)" >&2; return 3
      fi
      if [[ -n "${FAKE_JQ_BLANK:-}" && "$a" == *"$FAKE_JQ_BLANK"* ]]; then
        echo; return 0
      fi
    done
    command jq "$@"
  }
  export -f jq
  "$@"
)
chmod +x "$TMP/fake-gh" "$TMP/fake-crow"
export GH_BIN="$TMP/fake-gh" CROW_BIN="$TMP/fake-crow"

cascade() { bash "$CASCADE_SH" "$@"; }

U="https://github.com/o/r/issues"

# [hidden,csv] are approvals GitHub keeps only in latestOpinionatedReviews —
# what a re-request does to a standing review (the shape of corveil/crow#1261).
pr_node() { # pr_node <number> <state> <draft> <labels,csv> <requested,csv> <approved,csv> [author] [hidden,csv]
  jq -cn --argjson n "$1" --arg st "$2" --argjson d "$3" --arg l "$4" --arg rq "$5" --arg ap "$6" \
    --arg au "${7:-coder}" --arg hid "${8:-}" '
    def approvals($csv): [$csv | split(",")[] | select(. != "") | {state: "APPROVED", author: {login: .}}];
    {
      number: $n, url: "https://github.com/o/r/pull/\($n)", state: $st, isDraft: $d,
      author: {login: $au},
      labels: {nodes: [$l | split(",")[] | select(. != "") | {name: .}]},
      reviewRequests: {nodes: [$rq | split(",")[] | select(. != "") | {requestedReviewer: {login: .}}]},
      latestReviews: {nodes: approvals($ap)},
      latestOpinionatedReviews: {nodes: (approvals($ap) + approvals($hid))}
    }'
}
issue() { # issue <number> <OPEN|CLOSED> <stateReason|null> [pr-node-json…]
  local n="$1" st="$2" reason="$3"; shift 3
  local prs='[]' p
  for p in "$@"; do prs=$(jq -c --argjson p "$p" '. + [$p]' <<< "$prs"); done
  jq -cn --arg st "$st" --argjson r "$reason" --argjson prs "$prs" \
    '{data: {repository: {issue: {state: $st, stateReason: $r, closedByPullRequestsReferences: {nodes: $prs}}}}}' \
    > "$FIX/issue-$n.json"
}
pr_resource() { # pr_resource <number> <pr-node-json>
  jq -cn --argjson p "$2" '{data: {resource: $p}}' > "$FIX/pr-$1.json"
}

# ─── plan ────────────────────────────────────────────────────────────────────
echo "plan: wave layering"

PLAN="$TMP/plan.json"
cat > "$PLAN" <<JSON
{"epic": {"url": "$U/100", "title": "Epic"}, "gate": "human", "reviewer": "dgershman",
 "tickets": [
  {"id": "o/r#1",  "label": "T1", "url": "$U/1",  "title": "one",   "deps": []},
  {"id": "o/r#2",  "label": "T2", "url": "$U/2",  "title": "two",   "deps": []},
  {"id": "o/r#9",  "label": "X",  "url": "$U/9",  "title": "ext",   "deps": [], "external": true},
  {"id": "o/r#3",  "label": "T3", "url": "$U/3",  "title": "three", "deps": ["o/r#1", "o/r#2"]},
  {"id": "o/r#4",  "label": "T4", "url": "$U/4",  "title": "four",  "deps": ["o/r#1"]},
  {"id": "o/r#5",  "label": "T5", "url": "$U/5",  "title": "five",  "deps": ["o/r#9"]},
  {"id": "o/r#6",  "label": "T6", "url": "$U/6",  "title": "six",   "deps": ["o/r#2"]},
  {"id": "o/r#10", "label": "T10","url": "$U/10", "title": "ten",   "deps": ["o/r#1"]},
  {"id": "o/r#7",  "label": "T7", "url": "$U/7",  "title": "seven", "deps": ["o/r#3"]},
  {"id": "o/r#8",  "label": "T8", "url": "$U/8",  "title": "eight", "deps": ["o/r#3", "o/r#4"]}
 ]}
JSON
out=$(cascade plan --plan-file "$PLAN")
check "plan succeeds" "ok" "$(jq -r .status <<< "$out")"
check "three waves" "3" "$(jq -r .wave_count <<< "$out")"
check "wave 1 = roots incl. external" "T1 T2 X" "$(jq -r '[.waves[0].tickets[].label] | join(" ")' <<< "$out")"
check "wave 2 = deps on wave 1" "T3 T4 T5 T6 T10" "$(jq -r '[.waves[1].tickets[].label] | join(" ")' <<< "$out")"
check "wave 3 = deps on wave 2" "T7 T8" "$(jq -r '[.waves[2].tickets[].label] | join(" ")' <<< "$out")"
check "waves written back to the plan file" "3" "$(jq -r '.tickets[] | select(.id == "o/r#8") | .wave' "$PLAN")"
check "start_wave defaults to 1" "1" "$(jq -r .start_wave "$PLAN")"
again=$(cascade plan --plan-file "$PLAN")
check "re-planning is idempotent" "$(jq -c .waves <<< "$out")" "$(jq -c .waves <<< "$again")"

echo "plan: validation"
cat > "$TMP/cycle.json" <<JSON
{"gate": "auto", "reviewer": "x", "tickets": [
  {"id": "a", "url": "u", "deps": ["b"]}, {"id": "b", "url": "u", "deps": ["a"]}, {"id": "c", "url": "u", "deps": []}]}
JSON
out=$(cascade plan --plan-file "$TMP/cycle.json"); rc=$?
check "cycle exits 2" "2" "$rc"
contains "cycle names its members" "$out" "dependency cycle among: a, b"
check "a failed plan leaves the file unwritten" "null" "$(jq -c .waves "$TMP/cycle.json")"

cat > "$TMP/bad.json" <<JSON
{"gate": "yolo", "reviewer": "", "tickets": [
  {"id": "c", "url": "u", "deps": ["zz", "c"]}, {"id": "c", "url": "u", "deps": []}]}
JSON
out=$(cascade plan --plan-file "$TMP/bad.json"); rc=$?
check "invalid plan exits 2" "2" "$rc"
contains "rejects an unknown gate" "$out" 'gate must be \"human\" or \"auto\" (got yolo)'
contains "requires a reviewer" "$out" "reviewer is required"
contains "rejects a self-dependency" "$out" "c depends on itself"
contains "rejects a dependency outside the plan" "$out" "c depends on zz, which is not in the plan"
contains "rejects duplicate ids" "$out" "duplicate ticket id: c"

: > "$TMP/empty.json"
out=$(cascade status --plan-file "$TMP/empty.json"); rc=$?
check "an empty plan file exits 2" "2" "$rc"
contains "an empty plan file is not an object" "$out" "plan file is not a JSON object"
printf '\n' > "$TMP/blank.json"
out=$(cascade status --plan-file "$TMP/blank.json"); rc=$?
check "a blank plan file exits 2" "2" "$rc"

# ─── status ──────────────────────────────────────────────────────────────────
echo "status: classification, drift, resume point"

issue 1 CLOSED '"COMPLETED"' "$(pr_node 11 MERGED false crow:merge "" dgershman)"
issue 2 CLOSED '"COMPLETED"'                                  # closed by hand, no PR
issue 9 CLOSED '"COMPLETED"' "$(pr_node 19 MERGED false "" "" dgershman)"
issue 3 OPEN null "$(pr_node 13 OPEN false crow:merge "" "")" # human gate: crow:merge before approval, no reviewer
issue 4 OPEN null "$(pr_node 14 OPEN true "" dgershman "")"  # draft
issue 5 OPEN null                                             # PR only via the session's registered link
pr_resource 50 "$(pr_node 50 OPEN false "" dgershman "")"
# issue 6: no fixture → gh fails → unknown
issue 10 OPEN null                                            # nothing yet → launchable
issue 7 CLOSED '"NOT_PLANNED"'
issue 8 OPEN null "$(pr_node 18 CLOSED false "" dgershman "")"

cat > "$FIX/sessions.json" <<JSON
{"sessions": [
  {"id": "S5", "name": "r-5-five", "kind": "work", "status": "active", "is_explore": false, "ticket_url": "$U/5"},
  {"id": "E4", "name": "r-4-explore-four", "kind": "work", "status": "active", "is_explore": true, "ticket_url": "$U/4"},
  {"id": "M", "name": "Manager", "kind": "manager", "status": "active", "is_explore": false, "ticket_url": null}
]}
JSON
echo '{"links": [{"type": "ticket", "url": "'"$U"'/5"}, {"type": "pr", "url": "https://github.com/o/r/pull/50"}]}' > "$FIX/links-S5.json"

st=$(cascade status --plan-file "$PLAN")
state() { jq -r --arg id "$1" '.tickets[] | select(.id == $id) | .state' <<< "$st"; }
field() { jq -r --arg id "$1" ".tickets[] | select(.id == \$id) | $2" <<< "$st"; }

check "merged PR → merged" "merged" "$(state o/r#1)"
check "closed COMPLETED without a PR → closed" "closed" "$(state o/r#2)"
check "closed counts as satisfied" "true" "$(field o/r#2 .satisfied)"
check "external ticket is classified too" "merged" "$(state o/r#9)"
check "open PR → in_review" "in_review" "$(state o/r#3)"
check "open draft PR → draft" "draft" "$(state o/r#4)"
check "session-registered PR is picked up" "in_review" "$(state o/r#5)"
check "session PR number" "50" "$(field o/r#5 '.prs[0].number')"
check "gh outage → unknown" "unknown" "$(state o/r#6)"
contains "unknown carries the error" "$(field o/r#6 .error)" "fake outage"
check "nothing yet → no_pr" "no_pr" "$(state o/r#10)"
check "closed NOT_PLANNED → closed_not_planned" "closed_not_planned" "$(state o/r#7)"
check "closed_not_planned is blocked" "true" "$(field o/r#7 .blocked)"
check "only closed-unmerged PRs → pr_closed" "pr_closed" "$(state o/r#8)"

check "work session matched by ticket_url" "S5" "$(field o/r#5 .session.id)"
check "explore session reported separately" "E4" "$(field o/r#4 .explore_session.id)"
check "explore session is not the work session" "null" "$(field o/r#4 .session)"

contains "human gate: crow:merge before approval is drift" "$(field o/r#3 '.drift | join("|")')" "carries crow:merge before any human approval"
contains "missing reviewer request is drift" "$(field o/r#3 '.drift | join("|")')" "no review request for @dgershman"
check "compliant PR has no drift" "0" "$(field o/r#5 '.drift | length')"
check "a merged PR a human approved has no drift" "0" "$(field o/r#1 '.drift | length')"
check "a session with no merge setting reports none" "null" "$(field o/r#5 .session.autonomy)"

# crow#1977: crow:merge merges nothing on a session set to Hold, so the human
# gate stops watching for it. The rest still applies. On Ship it does.
cp "$FIX/sessions.json" "$TMP/sessions.saved.json"
jq '.sessions += [{"id": "S3", "name": "r-3-three", "kind": "work", "status": "active", "is_explore": false,
                   "ticket_url": "'"$U"'/3", "autonomy": "hold"}]' "$TMP/sessions.saved.json" > "$FIX/sessions.json"
echo '{"links": [{"type": "ticket", "url": "'"$U"'/3"}]}' > "$FIX/links-S3.json"
st=$(cascade status --plan-file "$PLAN")
check "a session's merge setting is reported" "hold" "$(field o/r#3 .session.autonomy)"
check "Hold: crow:merge before approval is not drift" "" \
  "$(field o/r#3 '.drift | map(select(contains("carries crow:merge"))) | join("|")')"
contains "Hold: a missing reviewer request still is" "$(field o/r#3 '.drift | join("|")')" "no review request for @dgershman"
jq '(.sessions[] | select(.id == "S3")).autonomy = "ship"' "$FIX/sessions.json" > "$TMP/s.json" && mv "$TMP/s.json" "$FIX/sessions.json"
st=$(cascade status --plan-file "$PLAN")
contains "Ship: crow:merge before approval is drift" "$(field o/r#3 '.drift | join("|")')" "carries crow:merge before any human approval"
cp "$TMP/sessions.saved.json" "$FIX/sessions.json"
rm -f "$FIX/links-S3.json"
st=$(cascade status --plan-file "$PLAN")

check "wave 1 complete (merged + closed + external)" "true" "$(jq -r '.waves[0].complete' <<< "$st")"
check "current wave is 2" "2" "$(jq -r .current_wave <<< "$st")"
check "to_launch = wave-2 tickets with nothing in flight" '["o/r#10"]' "$(jq -c .to_launch <<< "$st")"
check "cascade not complete" "false" "$(jq -r .complete <<< "$st")"

out=$(cascade watch --plan-file "$PLAN" --wave 2 --interval 0 --timeout 0); rc=$?
check "open wave 2 at timeout exits 10" "10" "$rc"
contains "watch streams contract drift" "$out" \
  "wave 2 · T3 o/r#3 ⚠ contract: PR #13 carries crow:merge before any human approval (human gate)"
contains "watch streams every drift line" "$out" "wave 2 · T3 o/r#3 ⚠ contract: PR #13 has no review request for @dgershman"
contains "watch still streams the state line" "$out" "wave 2 · T3 o/r#3 → in_review (PR #13 open)"

st=$(cascade status --plan-file "$PLAN" --wave 2)
check "--wave narrows the tickets" "5" "$(jq -r '.tickets | length' <<< "$st")"
check "--wave leaves the resume point null" "null" "$(jq -c .current_wave <<< "$st")"

echo "status: a PR that says Part of #N, with no closing link and no session"
# The cascade comments on a ticket when it launches it; here at noon.
mention() { # mention <issue> <owner/repo of the PR> <body> [closes-count] [created] [comment] [state]  → PR #60, which mentions the issue
  jq -cn --argjson p "$(pr_node 60 "${7:-MERGED}" false "" "" dgershman)" --arg r "$2" --arg b "$3" --argjson c "${4:-0}" \
    --arg at "${5:-2026-12-02T13:00:00Z}" --arg cm "${6-<!-- crow-cascade-epic: https://github.com/o/r/issues/100 -->}" \
    '{data: {repository: {issue: {state: "OPEN", stateReason: null, closedByPullRequestsReferences: {nodes: []},
       comments: {nodes: [{createdAt: "2026-12-01T09:00:00Z", body: "hi"}, {createdAt: "2026-12-02T12:00:00Z", body: $cm}]},
       timelineItems: {nodes: [{source: {}}, {source: ($p + {createdAt: $at, body: $b, repository: {nameWithOwner: $r}, closingIssuesReferences: {totalCount: $c}})}]}}}}}' \
    > "$FIX/issue-$1.json"
}
part_of() { mention 10 "$@"; st=$(cascade status --plan-file "$PLAN"); state o/r#10; }
check "Part of #N, merged → merged" "merged" "$(part_of o/r $'Adds it.\r\n\r\nPart of #10\r\nLeft: rotate the key')"
part_of o/r "Part of #10" > /dev/null; st=$(cascade status --plan-file "$PLAN")
check "Part of #N satisfies the ticket" "true" "$(field o/r#10 .satisfied)"
check "and it isn't launched again" "false" "$(jq -c '.to_launch | any(. == "o/r#10")' <<< "$st")"
check "from a sibling repo, by full name" "merged" "$(part_of o/other "part of O/R#10.")"
check "from a sibling repo, by URL" "merged" "$(part_of o/other "- Part of $U/10")"
check "#N in another repo is that repo's issue" "no_pr" "$(part_of o/other "Part of #10")"
check "another number isn't this ticket" "no_pr" "$(part_of o/r "Part of #101")"
check "a mention in prose doesn't count" "no_pr" "$(part_of o/r "This was part of #10 once.")"
check "a stranger's repo can't release a wave" "no_pr" "$(part_of evil/r "Part of o/r#10")"
check "a child's PR that closes its own ticket isn't its parent's" "no_pr" "$(part_of o/r "Part of #10" 1)"
mention 10 o/r "Part of #10"; st=$(cascade status --plan-file "$PLAN")
contains "a counted partial PR still says the ticket is open" "$(field o/r#10 '.notes | join("|")')" "PR #60 merged but does not close the ticket"
check "a note isn't drift" "0" "$(field o/r#10 '.drift | length')"
contains "watch streams the note" "$(cascade watch --plan-file "$PLAN" --wave 2 --interval 0 --timeout 0)" "o/r#10 ⚠ still open: PR #60 merged"
early="First slice.
Part of #10
Left: another PR for the API"
check "a slice merged before the cascade doesn't finish the ticket" "no_pr" "$(part_of o/r "$early" 0 2026-12-02T11:00:00Z)"
mention 10 o/r "$early" 0 2026-12-02T11:00:00Z; st=$(cascade status --plan-file "$PLAN")
check "so its ticket is still launched" "true" "$(jq -c '.to_launch | any(. == "o/r#10")' <<< "$st")"
contains "and the operator is told" "$(field o/r#10 '.notes | join("|")')" "PR #60 (merged) says \`Part of\` this ticket but does not count"
check "nor does an open one from before" "no_pr" "$(part_of o/r "$early" 0 2026-12-02T11:00:00Z "<!-- crow-cascade-epic: x -->" OPEN)"
check "with no cascade comment, a partial PR doesn't count" "no_pr" "$(part_of o/r "Part of #10" 0 2026-12-02T13:00:00Z "")"
cp "$FIX/sessions.json" "$TMP/sessions.saved.json"
jq '.sessions += [{"id": "S10", "kind": "work", "status": "active", "ticket_url": "'"$U"'/10"}]' "$TMP/sessions.saved.json" > "$FIX/sessions.json"
echo '{"links": [{"type": "pr", "url": "https://github.com/o/r/pull/60"}]}' > "$FIX/links-S10.json"
pr_resource 60 "$(pr_node 60 MERGED false "" "" dgershman)"
check "unless its session links it" "merged" "$(part_of o/r "Part of #10" 0 2026-12-02T13:00:00Z "")"
mention 10 o/r "Part of #10" 0 2026-12-02T13:00:00Z ""; st=$(cascade status --plan-file "$PLAN")
check "and then it isn't called uncounted" "0" "$(field o/r#10 '.notes | map(select(contains("does not count"))) | length')"
cp "$TMP/sessions.saved.json" "$FIX/sessions.json"; rm -f "$FIX/links-S10.json"
issue 10 OPEN null
mention 9 o/r "Part of #9"; st=$(cascade status --plan-file "$PLAN")
check "an external ticket waits for its own close" "no_pr" "$(state o/r#9)"
issue 9 CLOSED '"COMPLETED"' "$(pr_node 19 MERGED false "" "" dgershman)"

echo "status: auto gate, self-approval, multiple PRs"
jq '.gate = "auto"' "$PLAN" > "$TMP/auto.json"
issue 3 OPEN null "$(pr_node 13 OPEN false "" dgershman coder)" "$(pr_node 23 OPEN false crow:merge dgershman "")"
st=$(cascade status --plan-file "$TMP/auto.json")
d3=$(field o/r#3 '.drift | join("|")')
contains "auto gate: missing crow:merge is drift" "$d3" "PR #13 is missing the crow:merge label (auto gate)"
contains "self-approval is drift" "$d3" "PR #13 is approved by its own author"
contains "two open PRs is drift" "$d3" "2 open PRs (#13, #23)"
contains "auto gate: session PR without crow:merge is drift" "$(field o/r#5 '.drift | join("|")')" "missing the crow:merge label"

jq '.sessions |= map(if .id == "S5" then .autonomy = "ship" else . end)' "$FIX/sessions.json" > "$TMP/s.json"
cp "$FIX/sessions.json" "$TMP/sessions.saved.json" && mv "$TMP/s.json" "$FIX/sessions.json"
st=$(cascade status --plan-file "$TMP/auto.json")
check "auto gate: on Ship a missing crow:merge is crowd's to add, not drift" "" \
  "$(field o/r#5 '.drift | map(select(contains("crow:merge"))) | join("|")')"
cp "$TMP/sessions.saved.json" "$FIX/sessions.json"

echo "status: start_wave"
jq '.start_wave = 3' "$PLAN" > "$TMP/start3.json"
st=$(cascade status --plan-file "$TMP/start3.json")
check "waves before start_wave are skipped" "true true" "$(jq -r '[.waves[0].skipped, .waves[1].complete] | map(tostring) | join(" ")' <<< "$st")"
check "resume jumps to start_wave" "3" "$(jq -r .current_wave <<< "$st")"
check "pr_closed ticket is relaunchable" '["o/r#8"]' "$(jq -c .to_launch <<< "$st")"

echo "status: leftover open PR after a merge"
issue 1 CLOSED '"COMPLETED"' "$(pr_node 11 MERGED false crow:merge "" dgershman)" \
  "$(pr_node 12 OPEN false crow:merge dgershman "")"
st=$(cascade status --plan-file "$PLAN")
check "a merged PR still satisfies the ticket" "merged" "$(state o/r#1)"
contains "the leftover open PR is drift" "$(field o/r#1 '.drift | join("|")')" \
  "PR #12 still open although #11 already merged this ticket"
check "the wave stays complete" "true" "$(jq -r '.waves[0].complete' <<< "$st")"
issue 1 CLOSED '"COMPLETED"' "$(pr_node 11 MERGED false crow:merge "" dgershman)"

echo "status: PR links from every work session on the ticket"
# The reviewer's repro: the oldest session holds merged PR #51, a later active
# session holds open PR #52 (crow:merge, no reviewer), and neither PR is a
# closing reference on the issue.
cp "$FIX/sessions.json" "$TMP/sessions.bak"
cat > "$FIX/sessions.json" <<JSON
{"sessions": [
  {"id": "S5a", "name": "r-5-five", "kind": "work", "status": "completed", "is_explore": false, "ticket_url": "$U/5"},
  {"id": "S5b", "name": "r-5-five-2", "kind": "work", "status": "active", "is_explore": false, "ticket_url": "$U/5"}
]}
JSON
echo '{"links": [{"type": "pr", "url": "https://github.com/o/r/pull/51"}]}' > "$FIX/links-S5a.json"
echo '{"links": [{"type": "pr", "url": "https://github.com/o/r/pull/52"}]}' > "$FIX/links-S5b.json"
pr_resource 51 "$(pr_node 51 MERGED false "" "" dgershman)"
pr_resource 52 "$(pr_node 52 OPEN false crow:merge "" "")"
st=$(cascade status --plan-file "$PLAN")
check "PRs from both sessions are collected" "51 52" "$(field o/r#5 '[.prs[].number] | map(tostring) | join(" ")')"
check "the merged one satisfies the ticket" "merged" "$(state o/r#5)"
check "status reports the active session" "S5b" "$(field o/r#5 .session.id)"
d5=$(field o/r#5 '.drift | join("|")')
contains "the later session's open PR is leftover drift" "$d5" "PR #52 still open although #51 already merged this ticket"
contains "and its premature crow:merge is drift" "$d5" "PR #52 carries crow:merge before any human approval"
mv "$TMP/sessions.bak" "$FIX/sessions.json"
rm -f "$FIX/links-S5a.json" "$FIX/links-S5b.json"

echo "status: merged without a human approval"
issue 1 CLOSED '"COMPLETED"' "$(pr_node 11 MERGED false "" dgershman "")"
st=$(cascade status --plan-file "$PLAN")
contains "human gate: merged with no approval is drift" "$(field o/r#1 '.drift | join("|")')" \
  "PR #11 merged without an approval from anyone but its author (human gate)"
check "it still satisfies the ticket" "true" "$(field o/r#1 .satisfied)"
issue 1 CLOSED '"COMPLETED"' "$(pr_node 11 MERGED false "" "" coder)"
st=$(cascade status --plan-file "$PLAN")
contains "an approval from the author alone doesn't count" "$(field o/r#1 '.drift | join("|")')" \
  "PR #11 merged without an approval from anyone but its author"
# corveil/crow#1261: the approval survives only in latestOpinionatedReviews,
# and its author has been re-requested.
issue 1 CLOSED '"COMPLETED"' "$(pr_node 11 MERGED false "" dgershman "" coder dgershman)"
st=$(cascade status --plan-file "$PLAN")
check "an approval hidden by a re-request still counts" "0" "$(field o/r#1 '.drift | length')"
issue 3 OPEN null "$(pr_node 13 OPEN false crow:merge dgershman "" coder dgershman)"
st=$(cascade status --plan-file "$PLAN")
check "a hidden approval also clears the crow:merge check" "0" "$(field o/r#3 '.drift | length')"
issue 3 OPEN null "$(pr_node 13 OPEN false crow:merge "" "")"
issue 1 CLOSED '"COMPLETED"' "$(pr_node 11 MERGED false "" "" coder)"
st=$(cascade status --plan-file "$TMP/auto.json")
check "auto gate: no merged-without-approval drift" "0" "$(field o/r#1 '[.drift[] | select(test("merged without"))] | length')"
issue 1 CLOSED '"COMPLETED"' "$(pr_node 11 MERGED false crow:merge "" dgershman)"

echo "fail closed: crow unreachable"
out=$(FAKE_CROW_FAIL=1 bash "$CASCADE_SH" status --plan-file "$PLAN"); rc=$?
check "a failed list-sessions exits 2" "2" "$rc"
check "a failed list-sessions is an error object" "error" "$(jq -r .status <<< "$out")"
contains "names list-sessions" "$out" "crow list-sessions failed"
check "and offers nothing to launch" "null" "$(jq -c .to_launch <<< "$out")"
out=$(FAKE_CROW_GARBAGE=1 bash "$CASCADE_SH" status --plan-file "$PLAN"); rc=$?
check "an unreadable session list exits 2" "2" "$rc"
contains "an unreadable session list is named" "$out" "crow list-sessions failed"
out=$(FAKE_CROW_FAIL=1 bash "$CASCADE_SH" watch --plan-file "$PLAN" --wave 1 --interval 0 --timeout 60); rc=$?
check "watch with crow unreachable exits 2" "2" "$rc"
contains "watch says why" "$out" "WAVE 1 status unavailable 5 times in a row — crow list-sessions failed"
rm -f "$FIX/crow-fails"
out=$(FAKE_CROW_FAILS=4 bash "$CASCADE_SH" watch --plan-file "$PLAN" --wave 1 --interval 0 --timeout 60); rc=$?
check "watch rides out four failed polls in a row" "0" "$rc"
contains "and then reads the wave" "$out" "WAVE 1 COMPLETE"
rm -f "$FIX/crow-fails"

echo "fail closed: a jq that can't run the status filter"
out=$(FAKE_JQ_BREAK="def classify" with_fake_jq bash "$CASCADE_SH" status --plan-file "$PLAN"); rc=$?
check "status exits 2" "2" "$rc"
check "status prints an error object" "error" "$(jq -r .status <<< "$out")"
contains "status names the failure" "$out" "status filter failed"
out=$(FAKE_JQ_BREAK="def classify" with_fake_jq bash "$CASCADE_SH" watch --plan-file "$PLAN" --wave 1 --interval 0 --timeout 60); rc=$?
check "watch on a complete wave exits 2, not 0" "2" "$rc"
contains "watch says status is unavailable" "$out" "WAVE 1 status unavailable"
if [[ "$out" == *"COMPLETE"* ]]; then
  fail=$((fail+1)); echo "  FAIL: watch released a wave it could not read"
else
  pass=$((pass+1)); echo "  ok: watch never releases a wave it could not read"
fi
out=$(FAKE_JQ_BLANK="def classify" with_fake_jq bash "$CASCADE_SH" status --plan-file "$PLAN"); rc=$?
check "a blank status line exits 2" "2" "$rc"
check "a blank status line becomes an error object" "error" "$(jq -r .status <<< "$out")"
out=$(FAKE_JQ_BLANK="def classify" with_fake_jq bash "$CASCADE_SH" watch --plan-file "$PLAN" --wave 1 --interval 0 --timeout 60); rc=$?
check "watch on a blank status exits 2" "2" "$rc"
if [[ "$out" == *"COMPLETE"* ]]; then
  fail=$((fail+1)); echo "  FAIL: watch released a wave on a blank status line"
else
  pass=$((pass+1)); echo "  ok: watch never releases a wave on a blank status line"
fi
out=$(FAKE_JQ_VERSION="jq-1.5" with_fake_jq bash "$CASCADE_SH" status --plan-file "$PLAN"); rc=$?
check "jq older than 1.6 exits 2" "2" "$rc"
contains "names the jq requirement" "$out" "jq 1.6 or newer is required (found jq-1.5"
out=$(FAKE_JQ_VERSION="jq-1.6" with_fake_jq bash "$CASCADE_SH" status --plan-file "$PLAN"); rc=$?
check "jq 1.6 passes the version gate" "0" "$rc"

# ─── watch ───────────────────────────────────────────────────────────────────
echo "watch: exit codes"

out=$(cascade watch --plan-file "$PLAN" --wave 1 --interval 0 --timeout 60); rc=$?
check "complete wave exits 0" "0" "$rc"
contains "names the next wave to release" "$out" "WAVE 1 COMPLETE — release wave 2: T3 o/r#3"
contains "streams ticket states" "$out" "wave 1 · T1 o/r#1 → merged (PR #11 merged)"

out=$(cascade watch --plan-file "$PLAN" --wave 3 --interval 0 --timeout 0); rc=$?
check "open wave at timeout exits 10" "10" "$rc"
contains "timeout says to re-arm" "$out" "re-arm the watcher"

issue 8 CLOSED '"NOT_PLANNED"'
out=$(cascade watch --plan-file "$PLAN" --wave 3 --interval 0 --timeout 60); rc=$?
check "every open ticket blocked exits 3" "3" "$rc"
contains "blocked names the tickets" "$out" "o/r#7, o/r#8"

issue 7 CLOSED '"COMPLETED"' "$(pr_node 17 MERGED false "" "" dgershman)"
issue 8 CLOSED '"COMPLETED"' "$(pr_node 28 MERGED false "" "" dgershman)"
out=$(cascade watch --plan-file "$PLAN" --wave 3 --interval 0 --timeout 60); rc=$?
check "last wave complete exits 0" "0" "$rc"
contains "last wave says the cascade is done" "$out" "that was the last wave"

out=$(cascade watch --plan-file "$PLAN" --interval 0); rc=$?
check "watch without --wave exits 2" "2" "$rc"
out=$(cascade bogus --plan-file "$PLAN"); rc=$?
check "unknown subcommand exits 2" "2" "$rc"

echo
echo "cascade_test: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
