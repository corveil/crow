#!/usr/bin/env bash
# Unit tests for brief.sh (CROW-1367): config defaults, fetch's sub-issue
# graph batching, scope's epic grouping and assignment rules (deterministic
# claims), the PR snapshot, the burndown, compose's carry-forward, the card
# format check, build's publish guards and escaping, readback's round closing,
# auto kick-off's litmus, gates and labelling (#1608), the shared job state
# pull and push (#1709), and the DEFERRED / memory / corveil safety rails.
#
# Drives brief.sh as a subprocess against a fake `gh` (answers from fixture
# files, logs every call), a fake `crow` and a fake `corveil`, so nothing
# touches GitHub, claude.ai or a running daemon. When node is on PATH the
# built page's data block is parsed back and its inline script syntax-checked.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIEF_SH="$SCRIPT_DIR/brief.sh"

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
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    [$2] should not contain [$3]"
  fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1367-brief-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FIX="$TMP/fixtures"
mkdir -p "$FIX"
export FIX

# Fake gh. `issue list -R o/n --state S` → $FIX/issues-o__n-S.json; `pr list
# -R o/n --state S` → $FIX/prs-o__n-S.json; `pr checks N -R o/n` →
# $FIX/checks-o__n-N.json (exit code from .rc; a .none file means "no checks
# reported"); `api graphql` answers the aliased issues from $FIX/graph-o__n.json
# (a graph-fail-o__n file makes it fail). A missing fixture is an outage.
# autokick's one-issue re-read (`api graphql` naming closedByPullRequestsReferences)
# → $FIX/view-o__n-N.json; `issue edit URL` succeeds unless
# $FIX/edit-fail-o__n-N exists, and --add-label fails "not found" while
# $FIX/label-missing-o__n exists (`label create … -R o/n` removes it), and
# fails 422 while $FIX/label-fail-o__n-N exists.
# `api user` prints the signed-in login: $FIX/viewer, else jdoe (fails while
# $FIX/viewer-fail exists).
# Every call is appended to $FIX/gh.log.
cat > "$TMP/fake-gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FIX/gh.log"
sub="$1 $2"
repo=""; state=""; q=""
for ((i = 1; i <= $#; i++)); do
  a="${!i}"; j=$((i + 1))
  case "$a" in
    -R) repo="${!j}" ;;
    --state) state="${!j}" ;;
    query=*) q="${a#query=}" ;;
  esac
done
case "$sub" in
  "issue list")
    f="$FIX/issues-${repo//\//__}-$state.json"
    [[ -f "$f" ]] || { echo "HTTP 502: fake outage" >&2; exit 1; }
    cat "$f" ;;
  "pr list")
    f="$FIX/prs-${repo//\//__}-$state.json"
    [[ -f "$f" ]] || { echo "HTTP 502: fake outage" >&2; exit 1; }
    cat "$f" ;;
  "pr checks")
    f="$FIX/checks-${repo//\//__}-$3.json"
    if [[ -f "$f.none" ]]; then echo "no checks reported on the 'topic' branch" >&2; exit 1; fi
    [[ -f "$f" ]] || { echo "HTTP 502: fake outage" >&2; exit 1; }
    cat "$f"
    exit "$(cat "$f.rc" 2>/dev/null || echo 0)" ;;
  "api graphql")
    r=$(sed -E 's/.*repository\(owner: "([^"]+)", name: "([^"]+)"\).*/\1__\2/' <<<"$q")
    if [[ "$q" == *closedByPullRequestsReferences* ]]; then
      n=$(grep -oE 'i[0-9]+: issue' <<<"$q" | grep -oE '[0-9]+')
      [[ -f "$FIX/view-$r-$n.json" ]] || { echo "HTTP 502: fake outage" >&2; exit 1; }
      jq -c --arg a "i$n" '{data: {r: {($a): .}}}' "$FIX/view-$r-$n.json"
      exit 0
    fi
    [[ -f "$FIX/graph-fail-$r" ]] && { echo "GraphQL: Field 'subIssuesSummary' doesn't exist on type 'Issue'" >&2; exit 1; }
    nums=$(grep -oE 'i[0-9]+: issue' <<<"$q" | grep -oE '[0-9]+' | paste -sd, -)
    jq -c --arg nums "$nums" '($nums | split(",") | map(tonumber)) as $n
      | {data: {r: (reduce (.[] | select(.number as $x | ($n | index($x)) != null)) as $i ({}; .["i\($i.number)"] = $i))}}' "$FIX/graph-$r.json" ;;
  "issue edit")
    r=$(sed -E 's#^https?://github\.com/([^/]+)/([^/]+)/issues/([0-9]+)$#\1__\2-\3#' <<<"$3")
    [[ -f "$FIX/edit-fail-$r" ]] && { echo "HTTP 403: Resource not accessible by integration" >&2; exit 1; }
    if [[ "$4" == "--add-label" && -f "$FIX/label-missing-${r%-*}" ]]; then echo "failed to update: '$5' not found" >&2; exit 1; fi
    if [[ "$4" == "--add-label" && -f "$FIX/label-fail-$r" ]]; then echo "HTTP 422: Validation Failed" >&2; exit 1; fi
    exit 0 ;;
  "api user")
    [[ -f "$FIX/viewer-fail" ]] && { echo "HTTP 401: Bad credentials" >&2; exit 1; }
    cat "$FIX/viewer" 2>/dev/null || echo jdoe ;;
  "label create")
    rm -f "$FIX/label-missing-${5//\//__}"
    exit 0 ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 1 ;;
esac
SH
cat > "$TMP/fake-crow" <<'SH'
#!/usr/bin/env bash
case "$1" in
  list-sessions) [[ -f "$FIX/sessions.json" ]] || { echo "crow.sock unreachable" >&2; exit 1; }; cat "$FIX/sessions.json" ;;
  automation) [[ "$2" == "get" && -f "$FIX/automation.json" ]] || { echo "crow.sock unreachable" >&2; exit 1; }; cat "$FIX/automation.json" ;;
  *) echo "fake crow: unexpected call: $*" >&2; exit 1 ;;
esac
SH
cat > "$TMP/fake-corveil" <<'SH'
#!/usr/bin/env bash
printf '{"capture_off":"%s","args":"%s"}\n' "${CORVEIL_NO_CAPTURE:-}" "$*"
SH
chmod +x "$TMP/fake-gh" "$TMP/fake-crow" "$TMP/fake-corveil"
export GH_BIN="$TMP/fake-gh" CROW_BIN="$TMP/fake-crow" CORVEIL_BIN="$TMP/fake-corveil"

brief() { bash "$BRIEF_SH" "$@"; }
rc_of() { "$@" >/dev/null 2>&1; echo $?; }

CONFIG="$TMP/config.json"
cat > "$CONFIG" <<'JSON'
{"title": "Acme Backlog Brief", "repos": ["acme/api", "acme/web"], "operator": "jdoe",
 "release": {"name": "v2.4", "date": "2026-11-02"}, "defer_label": "P3", "cadence": {"round_hours": 24}}
JSON

# ─── config ──────────────────────────────────────────────────────────────────
echo "config"
out=$(brief config --config "$CONFIG")
check "config is ok" "ok" "$(jq -r .status <<<"$out")"
check "partial cadence keeps the other defaults" "60 24 10 60" "$(jq -r '.config.cadence | "\(.check_minutes) \(.round_hours) \(.active_minutes) \(.idle_minutes)"' <<<"$out")"
check "kickoff defaults" "10 20" "$(jq -r '.config.kickoff | "\(.wave_size) \(.min_free_pct)"' <<<"$out")"
check "ontology defaults to auto" "auto" "$(jq -r .config.ontology <<<"$out")"
expect_config_error() { # expect_config_error <description> <jq edit> <needle>
  jq "$2" "$CONFIG" > "$TMP/bad-config.json"
  local o rc
  o=$(brief config --config "$TMP/bad-config.json"); rc=$?
  check "$1: exits 1" "1" "$rc"
  contains "$1: says why" "$o" "$3"
}
expect_config_error "no repos" '.repos = []' 'repos must be a non-empty array'
expect_config_error "repo not owner/name" '.repos = ["api"]' 'owner/name'
expect_config_error "repo twice" '.repos = ["acme/api", "ACME/api"]' 'listed more than once'
expect_config_error "no operator" 'del(.operator)' "GitHub login"
expect_config_error "check too often" '.cadence.check_minutes = 1' 'check_minutes'
expect_config_error "bad daily_at" '.cadence.daily_at = "8am"' 'daily_at must be HH:MM'
expect_config_error "huge wave" '.kickoff.wave_size = 50' 'wave_size'
expect_config_error "bad release" '.release = {"date": "soon"}' 'release must be'
check "missing config is a usage error" "2" "$(rc_of brief config --config "$TMP/nope.json")"

# ─── fetch ───────────────────────────────────────────────────────────────────
echo "fetch"
# acme/api has 45 open issues (two GraphQL batches); acme/web's graph query fails.
jq -n '[range(1; 46) | {number: ., title: "Issue \(.)", body: "", labels: [], assignees: [], url: "https://github.com/acme/api/issues/\(.)", createdAt: "2026-10-01T00:00:00Z", updatedAt: "2026-10-01T00:00:00Z"}]' > "$FIX/issues-acme__api-open.json"
jq -n '[range(1; 46) | {number: ., state: "OPEN", parent: null, subIssuesSummary: {total: 0, completed: 0}, subIssues: {nodes: []}}]' > "$FIX/graph-acme__api.json"
echo '[{"number":1,"createdAt":"2026-10-01T00:00:00Z","closedAt":null,"stateReason":null}]' > "$FIX/issues-acme__api-all.json"
echo '[{"number":5,"title":"Web","body":"","labels":[],"assignees":[],"url":"https://github.com/acme/web/issues/5"}]' > "$FIX/issues-acme__web-open.json"
echo '[]' > "$FIX/issues-acme__web-all.json"
touch "$FIX/graph-fail-acme__web"
: > "$FIX/gh.log"
out=$(brief fetch --config "$CONFIG" --out "$TMP/backlog-fetch")
check "fetch is ok" "ok" "$(jq -r .status <<<"$out")"
check "45 open issues and 45 graph nodes for acme/api" "45 45" "$(jq -r '.repos[0] | "\(.open) \(.graph)"' <<<"$out")"
check "the graph is fetched in batches of 40" "2" "$(grep '^api graphql' "$FIX/gh.log" | grep -c 'name: "api"' | tr -d ' ')"
check "graph nodes carry their repo" "acme/api" "$(jq -r '.[44].repo' "$TMP/backlog-fetch/acme__api/graph.json")"
contains "a host without sub-issues is a warning, not a failure" "$(jq -r '.warnings[0]' <<<"$out")" "acme/web: no sub-issue graph"
check "its graph is empty" "[]" "$(jq -c . "$TMP/backlog-fetch/acme__web/graph.json")"
check "meta.json names the repos" '["acme/api","acme/web"]' "$(jq -c .repos "$TMP/backlog-fetch/meta.json")"
rm "$FIX/issues-acme__web-all.json"
check "an issue-list outage fails fetch" "2" "$(rc_of brief fetch --config "$CONFIG" --out "$TMP/backlog-fetch2")"

# ─── scope ───────────────────────────────────────────────────────────────────
echo "scope"
BACKLOG="$TMP/backlog"
mkdir -p "$BACKLOG/acme__api" "$BACKLOG/acme__web"
cat > "$BACKLOG/acme__api/open.json" <<'JSON'
[
 {"number":10,"title":"Epic: Billing exports","labels":[{"name":"epic"}],"assignees":[],"body":"- [ ] #11\n- [ ] acme/web#5\n- [ ] #12\n- [ ] #40\n- [ ] #4","url":"https://github.com/acme/api/issues/10","createdAt":"2026-09-01T00:00:00Z","updatedAt":"2026-10-20T00:00:00Z"},
 {"number":11,"title":"CSV export endpoint","labels":[],"assignees":[],"body":"","url":"https://github.com/acme/api/issues/11"},
 {"number":12,"title":"Export audit log","labels":[],"assignees":[{"login":"sam"}],"body":"","url":"https://github.com/acme/api/issues/12"},
 {"number":20,"title":"Epic: Search rewrite","labels":[],"assignees":[{"login":"sam"}],"body":"","url":"https://github.com/acme/api/issues/20"},
 {"number":21,"title":"Search index migration","labels":[],"assignees":[{"login":"jdoe"}],"body":"","url":"https://github.com/acme/api/issues/21","createdAt":"2026-09-03T00:00:00Z","updatedAt":"2026-10-20T00:00:00Z"},
 {"number":22,"title":"Search ranking","labels":[],"assignees":[],"body":"","url":"https://github.com/acme/api/issues/22"},
 {"number":30,"title":"Rate-limit header typo","labels":[{"name":"bug"}],"assignees":[],"body":"PR #99 and step #1 are related","url":"https://github.com/acme/api/issues/30"},
 {"number":31,"title":"Someone else's","labels":[],"assignees":[{"login":"sam"}],"body":"","url":"https://github.com/acme/api/issues/31"},
 {"number":40,"title":"Shared export schema","labels":[],"assignees":[],"body":"","url":"https://github.com/acme/api/issues/40"},
 {"number":41,"title":"Epic: nested under billing","labels":[{"name":"Epic"}],"assignees":[],"body":"#42","url":"https://github.com/acme/api/issues/41"},
 {"number":42,"title":"Grandchild","labels":[],"assignees":[],"body":"","url":"https://github.com/acme/api/issues/42"}
]
JSON
cat > "$BACKLOG/acme__api/graph.json" <<'JSON'
[
 {"repo":"acme/api","number":10,"state":"OPEN","parent":null,"subIssuesSummary":{"total":4,"completed":2},"subIssues":{"nodes":[{"number":11,"state":"OPEN","repository":{"nameWithOwner":"acme/api"}},{"number":41,"state":"OPEN","repository":{"nameWithOwner":"acme/api"}}]}},
 {"repo":"acme/api","number":20,"state":"OPEN","parent":null,"subIssuesSummary":{"total":2,"completed":0},"subIssues":{"nodes":[]}},
 {"repo":"acme/api","number":21,"state":"OPEN","parent":{"number":20,"state":"OPEN","repository":{"nameWithOwner":"ACME/API"}},"subIssuesSummary":{"total":0,"completed":0},"subIssues":{"nodes":[]}},
 {"repo":"acme/api","number":22,"state":"OPEN","parent":{"number":20,"state":"OPEN","repository":{"nameWithOwner":"acme/api"}},"subIssuesSummary":{"total":0,"completed":0},"subIssues":{"nodes":[]}}
]
JSON
cat > "$BACKLOG/acme__web/open.json" <<'JSON'
[
 {"number":5,"title":"Export button","labels":[],"assignees":[],"body":"","url":"https://github.com/acme/web/issues/5"},
 {"number":7,"title":"Dark mode contrast","labels":[],"assignees":[{"login":"JDoe"}],"body":"","url":"https://github.com/acme/web/issues/7"},
 {"number":8,"title":"[EPIC] Onboarding","labels":[],"assignees":[],"body":"Covers api#40, web#7 and https://github.com/acme/api/issues/30","url":"https://github.com/acme/web/issues/8"}
]
JSON
echo '[]' > "$BACKLOG/acme__web/graph.json"
out=$(brief scope --config "$CONFIG" --backlog "$BACKLOG")
check "scope is ok" "ok" "$(jq -r .status <<<"$out")"
check "epics are the units, largest first" "acme/api#10 acme/web#8" "$(jq -r '[.epics[].key] | join(" ")' <<<"$out")"
check "sub-issues, body refs (#N, owner/name#N) and a nested epic's children join the root epic" \
  "acme/api#11 acme/api#40 acme/api#41 acme/api#42 acme/web#5" "$(jq -r '[.epics[0].children[].key] | join(" ")' <<<"$out")"
check "an issue named by two epics goes to the first in key order" "acme/api#10" \
  "$(jq -r '[.epics[] | select(any(.children[]; .key == "acme/api#40")) | .key] | join(" ")' <<<"$out")"
check "an issue URL and a configured repo's short name both resolve" "acme/api#30 acme/web#7" "$(jq -r '[.epics[1].children[].key] | join(" ")' <<<"$out")"
check "a #N that isn't an open issue is ignored" "false" "$(jq '[.epics[].children[].key] | index("acme/api#4") != null' <<<"$out")"
check "epic progress comes from the sub-issue summary" "2/4" "$(jq -r '.epics[0].progress | "\(.closed)/\(.total)"' <<<"$out")"
check "a child assigned elsewhere is out" "child of acme/api#10, assigned to someone else" "$(jq -r '.excluded[] | select(.key == "acme/api#12") | .why' <<<"$out")"
check "an epic assigned elsewhere is out" "epic assigned to someone else" "$(jq -r '.excluded[] | select(.key == "acme/api#20") | .why' <<<"$out")"
check "and takes its unassigned children with it" "in epic acme/api#20, which is assigned to someone else" "$(jq -r '.excluded[] | select(.key == "acme/api#22") | .why' <<<"$out")"
check "but the operator's own child stays in, freestanding" "acme/api#21" "$(jq -r '[.free[].key] | join(" ")' <<<"$out")"
check "a freestanding ticket assigned elsewhere is out" "assigned to someone else" "$(jq -r '.excluded[] | select(.key == "acme/api#31") | .why' <<<"$out")"
check "the operator match ignores case (JDoe)" "false" "$(jq '[.excluded[].key] | index("acme/web#7") != null' <<<"$out")"
check "counts" '{"open":14,"in_scope":10,"epics":2,"epic_children":7,"free":1,"excluded":4}' "$(jq -c .counts <<<"$out")"
out2=$(brief scope --config "$CONFIG" --backlog "$BACKLOG")
check "scope is deterministic" "$out" "$out2"
SCOPE="$TMP/scope.json"
out=$(brief scope --config "$CONFIG" --backlog "$BACKLOG" --out "$SCOPE")
check "--out writes the file and prints counts" "10" "$(jq -r .counts.in_scope <<<"$out")"
check "the file holds the full scope" "2" "$(jq '.epics | length' "$SCOPE")"
check "scope without fetch output fails" "2" "$(rc_of brief scope --config "$CONFIG" --backlog "$TMP/empty-backlog")"

# ─── prs ─────────────────────────────────────────────────────────────────────
echo "prs"
cat > "$FIX/prs-acme__api-open.json" <<'JSON'
[
 {"number":51,"title":"Fix rate-limit header","url":"https://github.com/acme/api/pull/51","isDraft":false,"reviewDecision":"APPROVED","labels":[],"createdAt":"2026-10-20T00:00:00Z","headRefName":"fix/30","body":"Closes #30","author":{"login":"jdoe"},"mergeable":"MERGEABLE"},
 {"number":52,"title":"Billing CSV","url":"https://github.com/acme/api/pull/52","isDraft":false,"reviewDecision":"APPROVED","labels":[{"name":"crow:merge"}],"createdAt":"2026-10-21T00:00:00Z","headRefName":"feat/11","body":"Fixes: https://github.com/acme/api/issues/11","author":{"login":"jdoe"},"mergeable":"MERGEABLE"},
 {"number":53,"title":"WIP","url":"https://github.com/acme/api/pull/53","isDraft":true,"reviewDecision":"","labels":[],"createdAt":"2026-10-22T00:00:00Z","headRefName":"wip","body":"refs acme/web#5","author":{"login":"jdoe"},"mergeable":"UNKNOWN"},
 {"number":54,"title":"Failing","url":"https://github.com/acme/api/pull/54","isDraft":false,"reviewDecision":"REVIEW_REQUIRED","labels":[],"createdAt":"2026-10-22T00:00:00Z","headRefName":"x","body":"","author":{"login":"jdoe"},"mergeable":"MERGEABLE"},
 {"number":55,"title":"No checks","url":"https://github.com/acme/api/pull/55","isDraft":false,"reviewDecision":"APPROVED","labels":[],"createdAt":"2026-10-22T00:00:00Z","headRefName":"y","body":"","author":{"login":"jdoe"},"mergeable":"MERGEABLE"},
 {"number":56,"title":"Only reviewed","url":"https://github.com/acme/api/pull/56","isDraft":false,"reviewDecision":"APPROVED","labels":[],"createdAt":"2026-10-22T00:00:00Z","headRefName":"z","body":"","author":{"login":"jdoe"},"mergeable":"MERGEABLE"}
]
JSON
echo '[]' > "$FIX/prs-acme__web-open.json"
echo '[{"name":"build","bucket":"pass"},{"name":"lint","bucket":"skipping"},{"name":"crow/reviewing","bucket":"pass"}]' > "$FIX/checks-acme__api-51.json"
echo '[{"name":"build","bucket":"pending"}]' > "$FIX/checks-acme__api-52.json"; echo 8 > "$FIX/checks-acme__api-52.json.rc"
echo '[{"name":"build","bucket":"pass"},{"name":"e2e","bucket":"fail"}]' > "$FIX/checks-acme__api-54.json"; echo 1 > "$FIX/checks-acme__api-54.json.rc"
touch "$FIX/checks-acme__api-55.json.none"
echo '[{"name":"crow/reviewing","bucket":"pass"}]' > "$FIX/checks-acme__api-56.json"
echo '[{"number":49,"title":"Older fix","url":"https://github.com/acme/api/pull/49","mergedAt":"2026-10-25T10:00:00Z","author":{"login":"sam"}}]' > "$FIX/prs-acme__api-merged.json"
echo '[]' > "$FIX/prs-acme__web-merged.json"
cat > "$FIX/sessions.json" <<'JSON'
{"sessions":[
 {"id":"S-1","name":"web-7-dark-mode","status":"active","ticket_url":"https://github.com/acme/web/issues/7"},
 {"id":"S-2","name":"api-30","status":"inReview","ticket_url":"https://github.com/acme/api/issues/30"},
 {"id":"S-3","name":"done","status":"completed","ticket_url":"https://github.com/acme/api/issues/21"}
]}
JSON
: > "$FIX/gh.log"
out=$(brief prs --config "$CONFIG" --scope "$SCOPE" --merged-since 2026-10-24T00:00:00Z)
check "prs is ok" "ok" "$(jq -r .status <<<"$out")"
check "check states from the latest runs" "green pending not_read failing none none" "$(jq -r '[.prs[].checks] | join(" ")' <<<"$out")"
check "failing check names" '["e2e"]' "$(jq -c '.prs[] | select(.number == 54) | .failing' <<<"$out")"
check "drafts aren't read for checks" "0" "$(grep -c '^pr checks 53' "$FIX/gh.log" | tr -d ' ')"
check "ready to merge: approved, green, mergeable, no crow:merge" '["acme/api#51"]' "$(jq -c .ready_to_merge <<<"$out")"
check "links: Closes #N, Fixes: URL, refs owner/name#N" "acme/api#30 acme/api#11 acme/web#5" "$(jq -r '[.prs[].links[].key] | join(" ")' <<<"$out")"
check "in flight by PR and by live session; a completed session isn't" \
  "acme/api#11=PR approved, crow:merge acme/api#30=PR approved acme/web#5=PR draft acme/web#7=In progress (Crow)" \
  "$(jq -r '[.in_flight[] | "\(.key)=\(.state)"] | join(" ")' <<<"$out")"
check "a PR's issue also carries its live session" "S-2" "$(jq -r '.in_flight[] | select(.key == "acme/api#30") | .session' <<<"$out")"
check "merged since" "acme/api#49" "$(jq -r '[.merged_since[].key] | join(" ")' <<<"$out")"
check "sessions were read" "true" "$(jq -r .sessions_read <<<"$out")"
# crowd leaves crow:merge off a Ship PR that has ci:full, and merges it itself.
sessions_51() { # sessions_51 <setting>
  jq --arg m "$1" '.sessions += [{"id": "S-4", "name": "api-51", "kind": "work", "status": "inReview", "autonomy": $m,
    "links": [{"type": "pr", "url": "https://github.com/ACME/api/pull/51"}]}]' "$FIX/sessions.json" > "$FIX/sessions.next" \
    && cp "$FIX/sessions.json" "$FIX/sessions.off" && mv "$FIX/sessions.next" "$FIX/sessions.json"
}
sessions_51 ship
out=$(brief prs --config "$CONFIG" --scope "$SCOPE")
check "a PR set to Ship isn't the operator's to merge, even with no crow:merge" "[] 0" \
  "$(jq -r '"\(.ready_to_merge) \(.counts.ready_to_merge)"' <<<"$out")"
mv "$FIX/sessions.off" "$FIX/sessions.json"
sessions_51 ask
out=$(brief prs --config "$CONFIG" --scope "$SCOPE")
check "one on Ask me still is" '["acme/api#51"]' "$(jq -c .ready_to_merge <<<"$out")"
rm "$FIX/sessions.off" "$FIX/sessions.json"
out=$(brief prs --config "$CONFIG" --scope "$SCOPE")
check "an unreadable Crow is reported, not guessed" "false" "$(jq -r .sessions_read <<<"$out")"
check "without --merged-since nothing is listed" "0" "$(jq -r '.merged_since | length' <<<"$out")"
check "a bad --merged-since is refused" "2" "$(rc_of brief prs --config "$CONFIG" --scope "$SCOPE" --merged-since yesterday)"

# ─── stats ───────────────────────────────────────────────────────────────────
echo "stats"
cat > "$BACKLOG/acme__api/history.json" <<'JSON'
[{"number":1,"createdAt":"2026-10-01T00:00:00Z","closedAt":null},
 {"number":2,"createdAt":"2026-10-01T00:00:00Z","closedAt":"2026-10-25T12:00:00Z"},
 {"number":3,"createdAt":"2026-10-25T09:00:00.000Z","closedAt":null}]
JSON
echo '[{"number":5,"createdAt":"2026-09-01T00:00:00Z","closedAt":null}]' > "$BACKLOG/acme__web/history.json"
out=$(brief stats --config "$CONFIG" --backlog "$BACKLOG" --scope "$SCOPE" --days 3 --now 2026-10-26T08:00:00Z)
check "three UTC days ending today" '["2026-10-24","2026-10-25","2026-10-26"]' "$(jq -c .days <<<"$out")"
check "open at each day's end" '[2,2,2]' "$(jq -c '.series["acme/api"]' <<<"$out")"
check "opened / closed in the last 7 days" "1 1" "$(jq -r '"\(.opened_7d) \(.closed_7d)"' <<<"$out")"
check "scope counts ride along" "10 4" "$(jq -r '"\(.in_scope) \(.excluded)"' <<<"$out")"

# ─── cards ───────────────────────────────────────────────────────────────────
# One full card per section, in the operator's format.
CARDS="$TMP/cards.json"
cat > "$CARDS" <<'JSON'
[
 {"section":"waiting","kind":"pr","key":"PR acme/api#51","url":"https://github.com/acme/api/pull/51","repo":"acme/api",
  "title":"Merge the <rate-limit> header fix","rec":"kickoff","rec_why":"Approved and green.","effort":"Minutes","timing":"before-release",
  "summary":"PR #51 fixes the header typo. It is approved and every check passed.",
  "who_notices":{"today":"API clients get no `X-RateLimit-Remaining`.","after":"They get it.","asked_by":"Support, from a customer ticket","internal":false},
  "pros":["One line"],"cons":["None found"],"risk":{"level":"low","if_wrong":"The old name stays.","undo":"Revert.","notice":"The contract test."},
  "why_now":"The release cut is 2 Nov.","buttons":{"go":{"label":"I'll merge it","hint":"you merge"},"drop":{"label":"Close the PR"}},
  "evidence":["`gh pr checks 51`: 2 pass (latest runs)"]},
 {"section":"kickoff","kind":"epic","key":"acme/api#10","slug":"api-10","url":"https://github.com/acme/api/issues/10","title":"Epic: Billing exports",
  "rec":"kickoff","effort":"1-2 weeks","timing":"any-time","summary":"Five open children add CSV export.",
  "who_notices":{"today":"Finance exports by hand.","after":"One click.","asked_by":"Finance","internal":true},
  "pros":["Saves a day a month"],"cons":["Touches billing"],"risk":{"level":"medium","if_wrong":"Wrong totals.","undo":"Flag off.","notice":"Monthly reconcile."},
  "why_now":"Nothing blocks it.","decisions":[{"question":"Include refunds?","suggested":"Yes, as negative rows."}],"children":["acme/api#11"],"progress":{"closed":2,"total":4}},
 {"section":"watch","key":"acme/web#7","title":"Dark mode contrast","rec":"defer","effort":"Hours","timing":"after 2026-11-02",
  "summary":"Two buttons miss 4.5:1 in dark mode.","who_notices":{"today":"Dark-mode users.","after":"Nobody.","asked_by":"Design review","internal":true},
  "pros":["Accessibility"],"cons":["Not urgent"],"risk":{"level":"low","if_wrong":"Colors look off.","undo":"Revert.","notice":"Screenshot test."},"why_now":"It can wait for the release."},
 {"section":"close","key":"acme/web#9","title":"Old IE banner","rec":"close","rec_why":"Already removed.","effort":"Minutes","timing":"any-time",
  "summary":"The banner was removed in #61.","who_notices":{"today":"Nobody.","after":"Nobody.","asked_by":"A past audit","internal":true},
  "pros":["Clears the list"],"cons":["None"],"risk":{"level":"low","if_wrong":"Reopen it.","undo":"Reopen.","notice":"n/a"},
  "why_now":"Done already.","evidence":["`git grep ie-banner origin/main`: no hits"]}
]
JSON
ROUND="$TMP/round.json"
# shellcheck disable=SC2016  # the backticks are card markup, not command substitution
echo '{"round_id":"r20261026","round":"2026-10-26","lede":"Four cards. Lead with the merge.","method":["Read each against `origin/main`."]}' > "$ROUND"

# ─── compose ─────────────────────────────────────────────────────────────────
echo "compose"
R1="$TMP/r1/brief.json"
out=$(brief compose --config "$CONFIG" --round "$ROUND" --cards "$CARDS" --now 2026-10-26T08:00:00Z --out "$R1")
check "compose is ok" "ok" "$(jq -r .status <<<"$out")"
check "ids are <round_id>-<slug>; slug defaults to the key" \
  "r20261026-pr-acme-api-51 r20261026-api-10 r20261026-acme-web-7 r20261026-acme-web-9" "$(jq -r '[.cards[].id] | join(" ")' "$R1")"
check "slug is not kept on the card" "false" "$(jq '.cards[1] | has("slug")' "$R1")"
check "title and release come from config" "Acme Backlog Brief v2.4" "$(jq -r '"\(.title) \(.release.name)"' "$R1")"
check "context defaults to the repos" "acme/api · acme/web" "$(jq -r .context "$R1")"
check "generated_at defaults to now" "2026-10-26T08:00:00Z" "$(jq -r .generated_at "$R1")"
# jq 1.6 on macOS reads a DST date through local time (an hour late); brief.sh
# parses times itself, so a DST zone changes nothing (PR #1368 review).
TZ=America/New_York brief compose --config "$CONFIG" --round "$ROUND" --cards "$CARDS" --now 2026-10-26T08:00:00Z --out "$TMP/r1-ny/brief.json" >/dev/null
check "a DST time zone doesn't shift generated_at" "2026-10-26T08:00:00Z 2026-10-26" "$(jq -r '"\(.generated_at) \(.round)"' "$TMP/r1-ny/brief.json")"
check "a first round has no carry" "false" "$(jq 'has("carry")' "$R1")"
check "sections in the report" '{"waiting":1,"kickoff":1,"watch":1,"close":1}' "$(jq -c .sections <<<"$out")"
jq '.[0].id = "x"' "$CARDS" > "$TMP/bad-cards.json"
o=$(brief compose --config "$CONFIG" --round "$ROUND" --cards "$TMP/bad-cards.json" --out "$TMP/never.json"); rc=$?
check "a card with its own id is refused" "1" "$rc"
contains "and says compose derives ids" "$o" "compose derives it"
check "nothing written on error" "no" "$([[ -e "$TMP/never.json" ]] && echo yes || echo no)"
jq '.[1].summary = ""' "$CARDS" > "$TMP/bad-cards.json"
o=$(brief compose --config "$CONFIG" --round "$ROUND" --cards "$TMP/bad-cards.json" --out "$TMP/never.json"); rc=$?
check "compose validates the card format" "1" "$rc"
contains "naming the card" "$o" "card 2 (r20261026-api-10): summary is required"
check "--prev-brief without --decisions is refused" "2" "$(rc_of brief compose --config "$CONFIG" --round "$ROUND" --cards "$CARDS" --prev-brief "$R1" --out "$TMP/never.json")"
check "--decisions without --prev-brief is refused" "2" "$(rc_of brief compose --config "$CONFIG" --round "$ROUND" --cards "$CARDS" --decisions "$TMP" --out "$TMP/never.json")"
echo '{}' > "$TMP/obj-cards.json"
check "cards must be an array" "2" "$(rc_of brief compose --config "$CONFIG" --round "$ROUND" --cards "$TMP/obj-cards.json" --out "$TMP/never.json")"

# Round 1 decisions: the merge is go, the epic has only a note, the close
# went against its recommendation, the watch card is untouched.
D1="$TMP/raw1/decisions"
mkdir -p "$D1"
echo '{"status":"go","note":"","by":"u_operator0000000000000","at":"2026-10-26T09:00:00.123Z","ticket":null,"result":null}' > "$D1/r20261026-pr-acme-api-51.json"
echo '{"status":null,"note":"Refunds yes, but ask finance first","by":"u_operator0000000000000","at":"2026-10-26T09:05:00Z"}' > "$D1/r20261026-api-10.json"
echo '{"status":"later","note":"Keep it open for now","by":"u_operator0000000000000","at":"2026-10-26T09:06:00Z"}' > "$D1/r20261026-acme-web-9.json"
echo '{"status":"go"}' > "$D1/r20261025-older-round.json"

# Round 2: one new card, and the watch card re-studied under its old slug.
jq '[.[2] | .slug = "acme-web-7" | .summary = "Still two buttons; one more found."]
    + [.[3] | .key = "acme/api#77" | .title = "Remove the v1 shim"]' "$CARDS" > "$TMP/cards2.json"
echo '{"round_id":"r20261027","round":"2026-10-27","history_entry":{"go":"1: PR #51 merged"}}' > "$TMP/round2.json"
cat > "$TMP/stats.json" <<'JSON'
{"status":"ok","days":["2026-10-26","2026-10-27"],"order":["acme/api","acme/web"],"series":{"acme/api":[9,8],"acme/web":[3,3]},
 "open_total":11,"in_scope":7,"excluded":4,"epics":2,"epic_children":3,"free":2,"opened_7d":2,"closed_7d":5}
JSON
R2="$TMP/r2/brief.json"
out=$(brief compose --config "$CONFIG" --round "$TMP/round2.json" --cards "$TMP/cards2.json" --stats "$TMP/stats.json" \
      --prev-brief "$R1" --decisions "$D1" --now 2026-10-27T08:00:00Z --out "$R2")
check "round 2 composes" "ok" "$(jq -r .status <<<"$out")"
check "decided and noted cards are not carried" "r20261027-acme-web-7 r20261027-acme-api-77" "$(jq -r '[.cards[].id] | join(" ")' "$R2")"
check "a re-studied undecided card keeps where it came from" "r20261026" "$(jq -r '.cards[0].carried_from' "$R2")"
check "and takes the new content" "Still two buttons; one more found." "$(jq -r '.cards[0].summary' "$R2")"
check "report: refreshed, decided, noted" '["acme-web-7"] ["r20261026-pr-acme-api-51","r20261026-acme-web-9"] ["r20261026-api-10"]' \
  "$(jq -c '.refreshed, .decided_prev, .noted_prev' <<<"$out" | paste -sd' ' -)"
check "carry basis: the previous round's docs as id@at" \
  '["r20261026-acme-web-9@2026-10-26T09:06:00Z","r20261026-api-10@2026-10-26T09:05:00Z","r20261026-pr-acme-api-51@2026-10-26T09:00:00.123Z"]' \
  "$(jq -c .carry.basis "$R2")"
check "an auto history row, merged with history_entry" '{"round":"2026-10-26","go":"1: PR #51 merged","later":"1","drop":"0","carried":"0","open_after":"7"}' \
  "$(jq -c '.history[0]' "$R2")"
check "kpis from stats" "7|2 / 5|net −3|down|2" "$(jq -r '[.stats.kpis[0].value, .stats.kpis[1].value, .stats.kpis[1].delta, .stats.kpis[1].dir, .stats.kpis[2].value] | join("|")' "$R2")"
check "burndown from stats" '[8,3]' "$(jq -c '[.burndown.series["acme/api"][1], .burndown.series["acme/web"][1]]' "$R2")"
check "stats_basis kept for the next delta" "7" "$(jq -r .stats_basis.in_scope "$R2")"

# Round 3 from round 2 with nothing decided: the untouched new card is
# carried, the carried card keeps its first round, and a retired slug drops.
D2="$TMP/raw2/decisions"; mkdir -p "$D2"
echo '[]' > "$TMP/cards3.json"
echo '{"round_id":"r20261028","round":"2026-10-28","retire":[{"slug":"acme-api-77","why":"closed by hand"}]}' > "$TMP/round3.json"
jq '.in_scope = 5' "$TMP/stats.json" > "$TMP/stats3.json"
out=$(brief compose --config "$CONFIG" --round "$TMP/round3.json" --cards "$TMP/cards3.json" --stats "$TMP/stats3.json" \
      --prev-brief "$R2" --decisions "$D2" --now 2026-10-28T08:00:00Z --out "$TMP/r3/brief.json")
check "carried cards keep their first round" "r20261028-acme-web-7=r20261026" "$(jq -r '[.cards[] | "\(.id)=\(.carried_from)"] | join(" ")' "$TMP/r3/brief.json")"
check "retire drops an undecided card" '["acme-api-77"]' "$(jq -c .retired <<<"$out")"
check "the delta compares with the last brief's in-scope count" "−2 since the last brief|down" "$(jq -r '.stats.kpis[0] | "\(.delta)|\(.dir)"' "$TMP/r3/brief.json")"
check "a carried-cards kpi" "1" "$(jq -r '.stats.kpis[] | select(."label" == "carried from an earlier brief") | .value' "$TMP/r3/brief.json")"
check "history accumulates" "2" "$(jq '.history | length' "$TMP/r3/brief.json")"
o=$(brief compose --config "$CONFIG" --round "$TMP/round2.json" --cards "$TMP/cards3.json" --prev-brief "$R2" --decisions "$D2" --out "$TMP/never.json"); rc=$?
check "a new round needs a new round_id" "1" "$rc"
contains "and says so" "$o" "a new round needs a new id"

# ─── check (the card format) ─────────────────────────────────────────────────
echo "check"
out=$(brief check --brief "$R1")
check "the composed brief checks clean" "ok" "$(jq -r .status <<<"$out")"
check "no warnings" "[]" "$(jq -c .warnings <<<"$out")"
expect_card_error() { # expect_card_error <description> <jq edit on .cards[1]> <needle>
  jq ".cards[1] |= ($2)" "$R1" > "$TMP/bad-brief.json"
  local o rc
  o=$(brief check --brief "$TMP/bad-brief.json"); rc=$?
  check "$1: exits 1" "1" "$rc"
  contains "$1: says why" "$o" "$3"
}
expect_card_error "no summary" 'del(.summary)' 'summary is required: what it is, in 1-3 plain sentences'
expect_card_error "no who_notices" 'del(.who_notices)' 'who_notices is required'
expect_card_error "who_notices without after" 'del(.who_notices.after)' 'who_notices.after is required'
expect_card_error "who_notices without asked_by" '.who_notices.asked_by = " "' 'who_notices.asked_by is required'
expect_card_error "internal must be a boolean" '.who_notices.internal = "yes"' 'who_notices.internal must be true or false'
expect_card_error "no pros" '.pros = []' 'pros needs at least one pro'
expect_card_error "no cons" 'del(.cons)' 'cons needs at least one con'
expect_card_error "no risk" 'del(.risk)' 'risk is required'
expect_card_error "bad risk level" '.risk.level = "spicy"' 'risk.level must be low, medium or high'
expect_card_error "risk without undo" 'del(.risk.undo)' 'risk.undo is required'
expect_card_error "no why_now" 'del(.why_now)' 'why_now is required'
expect_card_error "a decision without a suggested answer" '.decisions = [{"question": "Refunds?"}]' 'every decision carries a suggested answer'
expect_card_error "no effort" 'del(.effort)' 'effort is required'
expect_card_error "bad timing" '.timing = "soon"' 'timing must be before-release, any-time'
expect_card_error "bad rec" '.rec = "maybe"' 'rec must be kickoff, defer or close'
expect_card_error "bad section" '.section = "misc"' 'section must be one of waiting, kickoff, watch, close'
expect_card_error "an id from another round" '.id = "r20261025-api-10"' 'every id carries its round id'
expect_card_error "the reserved general id" '.id = "r20261026-general"' 'reserved for the general notes box'
expect_card_error "a close with no evidence" '.rec = "close" | .section = "close" | del(.evidence)' 'a close needs verified evidence'
expect_card_error "the old user_effect name" '.user_effect = "x"' 'user_effect is the old name'
expect_card_error "the old risk_profile name" '.risk_profile = {}' 'risk_profile is the old name'
expect_card_error "a long button label" '.buttons = {"go": {"label": "Kick this off right now please, all of it"}}' 'longer than 40 characters'
expect_card_error "a bad url" '.url = "javascript:alert(1)"' 'url must be an http(s) URL'
jq '.cards[1].id = .cards[0].id' "$R1" > "$TMP/bad-brief.json"
contains "duplicate ids are refused" "$(brief check --brief "$TMP/bad-brief.json")" 'is used more than once'
jq 'del(.generated_at)' "$R1" > "$TMP/bad-brief.json"
contains "generated_at is required" "$(brief check --brief "$TMP/bad-brief.json")" 'generated_at must be an ISO 8601 UTC time'
jq '.burndown = {days: ["a", "b"], order: ["acme/api"], series: {"acme/api": [1]}}' "$R1" > "$TMP/bad-brief.json"
contains "a burndown series must match its days" "$(brief check --brief "$TMP/bad-brief.json")" 'one number per day'
jq '.cards[1].summary = "One. Two. Three. Four." | del(.release)' "$R1" > "$TMP/warn-brief.json"
out=$(brief check --brief "$TMP/warn-brief.json")
contains "a long summary is a warning" "$(jq -c .warnings <<<"$out")" 'summary runs past 3 sentences'
contains "before-release without a release is a warning" "$(jq -c .warnings <<<"$out")" 'names no release'

# ─── build ───────────────────────────────────────────────────────────────────
echo "build"
PAGE="$TMP/out/page.html"
o=$(brief build --brief "$R1" --out "$PAGE"); rc=$?
check "build needs a decisions read or --first-publish" "2" "$rc"
contains "and says so" "$o" "build needs --decisions"
out=$(brief build --brief "$R1" --out "$PAGE" --first-publish)
check "a first publish builds" "ok" "$(jq -r .status <<<"$out")"
html=$(cat "$PAGE")
lacks "placeholders are replaced" "$html" "__BRIEF_"
contains "the title lands in <title>" "$html" "<title>Acme Backlog Brief</title>"
lacks "card text can't close the data script" "$html" "Merge the <rate-limit>"
# The needle is built at run time and matched with awk index(): bash 3.2's
# [[ == ]] and some greps read its backslash as an escape.
bs=$(printf '\134')
check "< is escaped in the data block" "1" \
  "$(NEEDLE="Merge the ${bs}u003crate-limit>" awk 'index($0, ENVIRON["NEEDLE"]) {c++} END {print c + 0}' "$PAGE")"
contains "the page reads the db through claude.use" "$html" 'c.use("db")'
contains "decisions collection" "$html" 'db.collection("decisions")'
contains "rounds collection for the done button" "$html" 'db.collection("rounds")'
contains "existing docs are merged" "$html" 'ref.update(patch)'
if command -v node >/dev/null 2>&1; then
  rt=$(node -e '
    const fs = require("fs");
    const h = fs.readFileSync(process.argv[1], "utf8");
    const m = h.match(/<script type="application\/json" id="brief-data">\n([\s\S]*?)\n<\/script>/);
    const d = JSON.parse(m[1]);
    new Function(h.split("<script>\n")[1].split("</script>")[0]);
    console.log(d.cards[0].title.startsWith("Merge the <rate") + " " + d.cards.length);
  ' "$PAGE" 2>&1)
  check "data round-trips and the page script parses (node)" "true 4" "$rt"
else
  echo "  skip: node not on PATH (data round-trip + script parse)"
fi
jq '.title = "A & B <x>"' "$R1" > "$TMP/title-brief.json"
brief build --brief "$TMP/title-brief.json" --out "$TMP/out/title.html" --first-publish >/dev/null
contains "the title is HTML-escaped" "$(cat "$TMP/out/title.html")" "<title>A &amp; B &lt;x&gt;</title>"
jq 'del(.cards[0].summary)' "$R1" > "$TMP/bad-brief.json"
check "an invalid brief writes no page" "1" "$(rc_of brief build --brief "$TMP/bad-brief.json" --out "$TMP/never.html" --first-publish)"
check "no page for it" "no" "$([[ -e "$TMP/never.html" ]] && echo yes || echo no)"
grep -v '^__BRIEF_DATA__$' "$SCRIPT_DIR/page.html" > "$TMP/broken-template.html"
contains "a damaged template is refused" "$(brief build --brief "$R1" --out "$TMP/never.html" --first-publish --template "$TMP/broken-template.html")" 'template must have exactly one line'
o=$(brief build --brief "$R2" --out "$TMP/never.html" --first-publish); rc=$?
check "a brief that carries cards is never a first publish" "2" "$rc"
contains "and says to pass --decisions" "$o" "pass --decisions"

# The republish guards, with the round-1 decisions as the fresh read.
o=$(brief build --brief "$R1" --out "$PAGE" --decisions "$D1"); rc=$?
check "a directory with no mark-read marker is no read" "4 no_read" "$rc $(jq -r .reason <<<"$o")"
o=$(brief mark-read --decisions "$D1" --count 3); rc=$?
check "mark-read refuses a count that doesn't match the files" "1" "$rc"
contains "and says the list didn't land" "$o" "the list returned 3 docs but"
check "mark-read records the read" "ok 4" "$(brief mark-read --decisions "$D1" --count 4 | jq -r '"\(.status) \(.count)"')"
check "the marker isn't read as a decision doc" "4" "$(brief readback --brief "$R1" --decisions "$D1" --now 2026-10-26T10:00:00Z | jq '([.cards[] | select(.status != null or .note != "")] | length) + .other_rounds')"
out=$(brief build --brief "$R1" --out "$PAGE" --decisions "$D1" --now 2026-10-26T09:10:00Z); rc=$?
check "a write in the last 10 minutes holds the publish" "3" "$rc"
check "hold says the operator is answering" "operator_active 360" "$(jq -r '"\(.reason) \(.retry_after_seconds)"' <<<"$out")"
check "--active-minutes 0 disables the hold" "0" "$(rc_of brief build --brief "$R1" --out "$PAGE" --decisions "$D1" --active-minutes 0 --now 2026-10-26T09:10:00Z)"
out=$(brief build --brief "$R1" --out "$PAGE" --decisions "$D1" --now 2026-10-26T10:00:00Z)
check "an idle operator: the republish goes ahead" "ok false" "$(jq -r '"\(.status) \(.guard.active)"' <<<"$out")"
out=$(brief build --brief "$R2" --out "$PAGE" --decisions "$D1" --now 2026-10-27T08:30:00Z)
check "a new round over unchanged decisions builds" "ok false" "$(jq -r '"\(.status) \(.guard.stale)"' <<<"$out")"
cp -R "$D1" "$TMP/raw1-changed"
echo '{"status":"drop","note":"","by":"u_operator0000000000000","at":"2026-10-27T08:10:00Z"}' > "$TMP/raw1-changed/r20261026-acme-web-7.json"
brief mark-read --decisions "$TMP/raw1-changed" --count 5 >/dev/null
out=$(brief build --brief "$R2" --out "$PAGE" --decisions "$TMP/raw1-changed" --now 2026-10-27T09:30:00Z); rc=$?
check "decisions that changed since compose stop the publish" "4" "$rc"
check "naming the card" "decisions_changed [\"r20261026-acme-web-7\"]" "$(jq -c '"\(.reason) \(.changed | tojson)"' <<<"$out" | jq -r .)"
mkdir -p "$TMP/old-read"
cp "$D1"/*.json "$TMP/old-read/"
brief mark-read --decisions "$TMP/old-read" --count 4 >/dev/null
touch -t 202001010000 "$TMP/old-read"/.read.json
out=$(brief build --brief "$R1" --out "$PAGE" --decisions "$TMP/old-read" --now 2026-10-26T10:00:00Z); rc=$?
check "an old read stops the publish" "4" "$rc"
check "as old_read" "old_read" "$(jq -r .reason <<<"$out")"
mkdir -p "$TMP/empty-read"
check "an empty directory alone is not a read" "4" "$(rc_of brief build --brief "$R1" --out "$PAGE" --decisions "$TMP/empty-read")"
brief mark-read --decisions "$TMP/empty-read" --count 0 >/dev/null
check "an empty, recorded read (no decisions yet) is fine" "0" "$(rc_of brief build --brief "$R1" --out "$PAGE" --decisions "$TMP/empty-read")"
echo '[{"id":"r20261026-api-10","data":{"status":null,"note":"","at":"2026-10-26T09:05:00Z"},"version":2}]' > "$TMP/list.json"
check "a saved list file proves itself" "0" "$(rc_of brief build --brief "$R1" --out "$PAGE" --decisions "$TMP/list.json" --now 2026-10-26T10:00:00Z)"

# The cards as data (CROW-1708): the envelope in docs/decision-pages.md, in
# published/items.json next to the page.
echo "items as data"
SLUG="$TMP/acme-brief"
out=$(brief build --brief "$R1" --out "$SLUG/page.html" --first-publish)
DATA="$SLUG/published/items.json"
check "build writes the cards next to the page" "yes" "$([[ -f "$DATA" ]] && echo yes || echo no)"
contains "and reports where" "$(jq -r .items_out <<<"$out")" "acme-brief/published/items.json"
check "the envelope" \
  '{"contract":"decision-page/1","surface":"crow-backlog-brief","title":"Acme Backlog Brief","run_id":"r20261026","run_at":"2026-10-26T08:00:00Z","page_url":null}' \
  "$(jq -c 'del(.items)' "$DATA")"
check "one item per card, ids are the decision doc ids" "$(jq -c '[.cards[].id]' "$R1")" "$(jq -c '[.items[].id]' "$DATA")"
check "every item has every field" \
  '[["choices","evidence","group","id","recommend","risk","summary","title","url"]]' "$(jq -c '[.items[] | keys] | unique' "$DATA")"
check "choices match the card's buttons: custom labels, then defaults" \
  '[{"value":"go","label":"I'"'"'ll merge it","hint":"you merge"},{"value":"later","label":"Deprioritize","hint":"relabel, off the brief"},{"value":"drop","label":"Close the PR","hint":null}]' \
  "$(jq -c '.items[0].choices' "$DATA")"
check "a card with no custom buttons gets the defaults" \
  '["Kick off now","Deprioritize","Close ticket"]' "$(jq -c '[.items[1].choices[] | ."label"]' "$DATA")"
check "the recommendation is the choice it matches, in the card's words" \
  '{"choice":"go","text":"I'"'"'ll merge it","why":"Approved and green."}' "$(jq -c '.items[0].recommend' "$DATA")"
check "defer and close map to later and drop" '["go","later","drop"]' "$(jq -c '[.items[1:][] | .recommend.choice]' "$DATA")"
check "risk keeps its level and reads as text" \
  '{"level":"low","text":"If it'"'"'s wrong: The old name stays. · Undo: Revert. · We'"'"'d notice: The contract test."}' \
  "$(jq -c '.items[0].risk' "$DATA")"
check "url, group and evidence carry over" \
  '["https://github.com/acme/api/pull/51","waiting",["`gh pr checks 51`: 2 pass (latest runs)"]]' "$(jq -c '.items[0] | [.url, .group, .evidence]' "$DATA")"
check "a card with no url or evidence" '[null,"watch",[]]' "$(jq -c '.items[2] | [.url, .group, .evidence]' "$DATA")"
jq '.cards |= reverse' "$R1" > "$TMP/reversed-brief.json"
brief build --brief "$TMP/reversed-brief.json" --out "$TMP/reversed/page.html" --first-publish >/dev/null
check "items are in page order: by section, not file order" '["waiting","kickoff","watch","close"]' \
  "$(jq -c '[.items[].group]' "$TMP/reversed/published/items.json")"
printf 'https://claude.ai/artifact/Brief01\n' > "$SLUG/artifact-url"
out=$(brief build --brief "$R1" --out "$SLUG/page.html" --first-publish)
check "page_url comes from artifact-url next to the page" "https://claude.ai/artifact/Brief01 https://claude.ai/artifact/Brief01" \
  "$(jq -r .page_url <<<"$out") $(jq -r .page_url "$DATA")"
printf 'https://claude.ai/artifact/Other\n' > "$TMP/url.txt"
brief build --brief "$R1" --out "$SLUG/page.html" --first-publish --url-file "$TMP/url.txt" --items-out "$TMP/elsewhere/items.json" >/dev/null
check "--url-file and --items-out override the defaults" "https://claude.ai/artifact/Other" "$(jq -r .page_url "$TMP/elsewhere/items.json")"
printf 'nope\n' > "$SLUG/artifact-url"
cp "$DATA" "$TMP/data-before.json"
o=$(brief build --brief "$R1" --out "$SLUG/page.html" --first-publish); rc=$?
check "an artifact-url without a URL exits 2" "2" "$rc"
contains "and says why" "$o" "holds no http(s) URL"
check "and leaves the last items in place" "$(cat "$TMP/data-before.json")" "$(cat "$DATA")"
rm -f "$SLUG/artifact-url"
cp "$R1" "$TMP/r1-copy.json"
check "--items-out may never overwrite the brief" "2" \
  "$(rc_of brief build --brief "$TMP/r1-copy.json" --out "$SLUG/page.html" --first-publish --items-out "$TMP/r1-copy.json")"
check "which stays as it was" "$(cat "$R1")" "$(cat "$TMP/r1-copy.json")"
rm -f "$DATA"
check "a held publish writes no items" "3 no" \
  "$(rc_of brief build --brief "$R1" --out "$SLUG/page.html" --decisions "$D1" --now 2026-10-26T09:10:00Z) $([[ -e "$DATA" ]] && echo yes || echo no)"
check "an invalid brief writes no items" "1 no" \
  "$(rc_of brief build --brief "$TMP/bad-brief.json" --out "$SLUG/page.html" --first-publish) $([[ -e "$DATA" ]] && echo yes || echo no)"

# ─── readback ────────────────────────────────────────────────────────────────
echo "readback"
echo '{"status":"maybe","note":5,"ticket":"not a url"}' > "$D1/r20261026-gone.json"
echo '{"note":"Also look at the docs","by":"u_operator0000000000000","at":"2026-10-26T09:07:00Z"}' > "$D1/r20261026-general.json"
echo '{"status":"go","note":"","by":"u_operator0000000000000","at":"2026-10-26T09:00:00Z","result":"Merged by the operator."}' > "$TMP/r51-done.json"
R_DIR="$TMP/raw1/rounds"; mkdir -p "$R_DIR"
out=$(brief readback --brief "$R1" --decisions "$D1" --rounds "$R_DIR" --now 2026-10-26T10:00:00Z)
check "readback is ok" "ok" "$(jq -r .status <<<"$out")"
check "counts" '{"cards":4,"go":1,"later":1,"drop":0,"noted":1,"undecided":1,"notes":2,"against_rec":1,"done_by_claude":0,"pending":0,"earlier_to_act":0}' "$(jq -c .counts <<<"$out")"
check "a note with no button is noted, not undecided" '["r20261026-api-10"]' "$(jq -c .noted <<<"$out")"
check "untouched cards carry forward" '["r20261026-acme-web-7"]' "$(jq -c .carry_forward <<<"$out")"
check "to act: decided or noted, no result yet" '["r20261026-pr-acme-api-51","r20261026-api-10","r20261026-acme-web-9"]' "$(jq -c .to_act <<<"$out")"
check "a decision against its recommendation is flagged" '[{"id":"r20261026-acme-web-9","rec":"close","status":"later"}]' "$(jq -c .against_rec <<<"$out")"
check "the general note" "Also look at the docs" "$(jq -r .general_note.note <<<"$out")"
check "a doc for a card not on the page is an orphan" "r20261026-gone" "$(jq -r '[.orphans[].id] | join(" ")' <<<"$out")"
check "earlier rounds' docs are counted, not joined" "1" "$(jq -r .other_rounds <<<"$out")"
check "bad fields are reported" "status note ticket" "$(jq -r '[.invalid[].field] | join(" ")' <<<"$out")"
check "people" '["u_operator0000000000000"]' "$(jq -c .people <<<"$out")"
check "not done and young: not ready to act" "false null" "$(jq -r '.round | "\(.ready_to_act) \(.closed)"' <<<"$out")"
contains "says what it waits for" "$(jq -r .round.waiting <<<"$out")" "has not pressed done"
echo '{"done":true,"at":"2026-10-26T09:30:00Z","by":"u_operator0000000000000"}' > "$R_DIR/r20261026.json"
out=$(brief readback --brief "$R1" --decisions "$D1" --rounds "$R_DIR" --now 2026-10-26T10:00:00Z)
check "done closes the round" "true done u_operator0000000000000" "$(jq -r '.round | "\(.ready_to_act) \(.closed) \(.done_by)"' <<<"$out")"
rm "$R_DIR/r20261026.json"
out=$(brief readback --brief "$R1" --decisions "$D1" --rounds "$R_DIR" --now 2026-10-27T09:00:00Z)
check "a day old and idle: the round goes stale" "true stale" "$(jq -r '.round | "\(.ready_to_act) \(.closed)"' <<<"$out")"
echo '{"status":"go","note":"","by":"u_operator0000000000000","at":"2026-10-27T08:45:00Z"}' > "$D1/r20261026-acme-web-7.json"
out=$(brief readback --brief "$R1" --decisions "$D1" --now 2026-10-27T09:00:00Z)
check "but not while someone wrote in the last hour" "false 15" "$(jq -r '.round | "\(.ready_to_act) \(.idle_minutes)"' <<<"$out")"
check "--round-hours and --idle-minutes tune it" "true stale" "$(brief readback --brief "$R1" --decisions "$D1" --now 2026-10-27T09:00:00Z --idle-minutes 10 | jq -r '.round | "\(.ready_to_act) \(.closed)"')"
cp "$TMP/r51-done.json" "$D1/r20261026-pr-acme-api-51.json"
out=$(brief readback --brief "$R1" --decisions "$D1" --now 2026-10-26T10:00:00Z)
check "a card with a result is done, not to act" "false" "$(jq '.to_act | index("r20261026-pr-acme-api-51") != null' <<<"$out")"
check "its result is joined" "Merged by the operator." "$(jq -r '.cards[0].result' <<<"$out")"
{
  echo '{"id":"r20261026-api-10","data":{"status":"drop","note":"","by":"u_operator0000000000000","at":"2026-10-26T09:00:00Z"},"version":7}'
  echo '{"id":"r20261026-acme-web-9","data":{"status":"go","note":"x"},"version":3}'
} > "$TMP/inline.jsonl"
out=$(brief readback --brief "$R1" --decisions "$TMP/inline.jsonl" --now 2026-10-26T10:00:00Z)
check "the inline list output carries versions" "7 3" "$(jq -r '[.cards[] | select(.version != null) | .version] | join(" ")' <<<"$out")"
check "readback needs --decisions" "2" "$(rc_of brief readback --brief "$R1")"

# Ages across the 1 Nov DST change, in a DST zone, are exact.
jq '.generated_at = "2026-10-31T12:00:00Z"' "$R1" > "$TMP/dst-brief.json"
mkdir -p "$TMP/dst-read"
out=$(TZ=America/New_York brief readback --brief "$TMP/dst-brief.json" --decisions "$TMP/dst-read" --now 2026-11-02T12:00:00Z)
check "a round's age across a DST change is exact" "48" "$(jq -r .round.age_hours <<<"$out")"
jq '.generated_at = "2026-13-01T00:00:00Z"' "$R1" > "$TMP/bad-brief.json"
contains "an impossible time is refused" "$(brief check --brief "$TMP/bad-brief.json")" "generated_at must be an ISO 8601 UTC time"

# Interim results. "Pending: …" keeps a card on the to-act list; only a final
# result takes it off (PR #1368 review).
P1="$TMP/pending1/decisions"; mkdir -p "$P1"
echo '{"status":"go","note":"","by":"u_operator0000000000000","at":"2026-10-26T09:00:00Z","result":"Pending: waiting for free memory"}' > "$P1/r20261026-pr-acme-api-51.json"
echo '{"status":null,"note":"Refunds yes, but ask finance first","by":"u_operator0000000000000","at":"2026-10-26T09:05:00Z"}' > "$P1/r20261026-api-10.json"
echo '{"status":"later","note":"","by":"u_operator0000000000000","at":"2026-10-26T09:06:00Z","result":"Relabelled P3 with a comment."}' > "$P1/r20261026-acme-web-9.json"
out=$(brief readback --brief "$R1" --decisions "$P1" --now 2026-10-26T10:00:00Z)
check "a Pending: result stays to act" '["r20261026-pr-acme-api-51","r20261026-api-10"]' "$(jq -c .to_act <<<"$out")"
check "and is listed as pending" "r20261026-pr-acme-api-51" "$(jq -r '[.pending[].id] | join(" ")' <<<"$out")"
check "only final results count as done" "1 1" "$(jq -r '"\(.counts.done_by_claude) \(.counts.pending)"' <<<"$out")"

# The next round carries unfinished actions in `earlier`, under their old ids.
out=$(brief compose --config "$CONFIG" --round "$TMP/round2.json" --cards "$TMP/cards3.json" --prev-brief "$R1" --decisions "$P1" \
      --now 2026-10-27T08:00:00Z --out "$TMP/rp2/brief.json")
check "unfinished actions are carried as earlier" '["r20261026-pr-acme-api-51","r20261026-api-10"]' "$(jq -c .earlier <<<"$out")"
check "a finished one is not" "false" "$(jq '[.earlier[].id] | index("r20261026-acme-web-9") != null' "$TMP/rp2/brief.json")"
check "earlier entries keep their round and buttons" "r20261026 I'll merge it" "$(jq -r '.earlier[0] | "\(.round) \(.buttons.go.label)"' "$TMP/rp2/brief.json")"
check "the brief with earlier entries checks clean" "ok" "$(brief check --brief "$TMP/rp2/brief.json" | jq -r .status)"
P2="$TMP/pending2/decisions"; mkdir -p "$P2"
cp "$P1"/*.json "$P2/"
out=$(brief readback --brief "$TMP/rp2/brief.json" --decisions "$P2" --now 2026-10-27T09:00:00Z)
check "earlier actions are to act even while the new round is open" "false 2" "$(jq -r '"\(.round.ready_to_act) \(.earlier_to_act | length)"' <<<"$out")"
check "with their state joined" "Pending: waiting for free memory" "$(jq -r '.earlier[0].result' <<<"$out")"
echo '{"status":"go","note":"","by":"u_operator0000000000000","at":"2026-10-26T09:00:00Z","result":"Started session api-51"}' > "$P2/r20261026-pr-acme-api-51.json"
echo '{"round_id":"r20261028","round":"2026-10-28"}' > "$TMP/round3b.json"
out=$(brief compose --config "$CONFIG" --round "$TMP/round3b.json" --cards "$TMP/cards3.json" --prev-brief "$TMP/rp2/brief.json" --decisions "$P2" \
      --now 2026-10-28T08:00:00Z --out "$TMP/rp3/brief.json")
check "an earlier action stays carried until its result is final" '["r20261026-api-10"]' "$(jq -c .earlier <<<"$out")"

# ─── auto kick-off: litmus / autokick / compose (#1608) ──────────────────────
echo "auto kick-off"
AK="$TMP/ak"
export BRIEF_FREE_PCT=50
for r in acme__api acme__web; do mv "$FIX/prs-$r-open.json" "$FIX/prs-$r-open.json.saved"; echo '[]' > "$FIX/prs-$r-open.json"; done
mkdir -p "$AK/backlog/acme__api" "$AK/backlog/acme__web"
# A diagnosed ticket that meets the ticket standard, and its variations.
ak_body() { # ak_body [confidence] [extra line]
  # shellcheck disable=SC2016  # the backticks are ticket markup
  printf '## Observation\n\n> it breaks\n\n## Diagnosis\n\n- **Code:** `a.go:1`\n- **Confidence:** `%s`. Read the code.\n\n## Shape\n\nOne ticket. %s\n\n## Acceptance and verification\n\n**Done when**\n\n- [ ] fixed\n\n**Verify after release**\n\n- **It works**\n  - needs: `agent`\n  - how: `crow list-sessions`\n  - expect: it works\n' "${1:-high}" "${2:-}"
}
ak_issue() { # ak_issue <n> <created day> <labels csv> <assignee or ""> <body> — one open issue as gh prints it
  jq -cn --argjson n "$1" --arg day "$2" --arg labels "$3" --arg who "$4" --arg body "$5" '
    {number: $n, title: "Issue \($n)", body: $body, url: "https://github.com/acme/api/issues/\($n)",
     labels: [$labels | split(",")[] | select(length > 0) | {name: .}],
     assignees: (if $who == "" then [] else [{login: $who}] end),
     createdAt: "2026-11-\($day)T00:00:00Z", updatedAt: "2026-11-\($day)T00:00:00Z"}'
}
GOOD=$(ak_body)
{
  echo '['
  ak_issue 101 01 "triaged,bug" "" "$GOOD"; echo ','
  ak_issue 102 02 "triaged" "" "$(ak_body medium)"; echo ','
  ak_issue 103 03 "bug" "" "$GOOD"; echo ','
  ak_issue 104 04 "triaged,breaking-change" "" "$GOOD"; echo ','
  ak_issue 105 05 "triaged" "" "$(ak_body high 'Depends on #101.')"; echo ','
  ak_issue 106 06 "triaged" "JDoe" "$GOOD"; echo ','
  ak_issue 107 07 "triaged" "sam" "$GOOD"; echo ','
  ak_issue 108 08 "triaged,P3" "" "$GOOD"; echo ','
  ak_issue 109 09 "triaged" "" "$GOOD"; echo ','
  ak_issue 110 10 "triaged,epic" "" $'## Diagnosis\n\n**Confidence:** `high`\n\n## Shape\n\nAn epic.\n\n- [ ] #111\n- [ ] #112'; echo ','
  ak_issue 111 11 "triaged" "" "$(ak_body high 'Part of #110.')"; echo ','
  ak_issue 112 12 "triaged" "" "$(ak_body high 'Part of #110. Depends on T1.')"; echo ','
  ak_issue 113 13 "triaged" "" "${GOOD%%\*\*Verify after release*}"; echo ','
  ak_issue 114 14 "Triaged" "" "$(ak_body | sed 's/$/\r/')"; echo ','
  ak_issue 115 15 "triaged,crow:auto" "" "$GOOD"; echo ','
  ak_issue 116 16 "triaged,security" "" "$GOOD"; echo ','
  ak_issue 117 17 "triaged" "" "$(ak_body low)"; echo ','
  ak_issue 118 18 "triaged" "" "$GOOD"; echo ','
  ak_issue 119 19 "triaged" "" "$GOOD"; echo ','
  ak_issue 120 20 "triaged" "" "$GOOD"; echo ','
  ak_issue 121 21 "triaged" "" "$GOOD"; echo ','
  # shellcheck disable=SC2016  # the backticks are ticket markup
  ak_issue 122 22 "triaged" "" "$(ak_body medium '**Confidence:** `high` per the reporter.')"; echo ','
  # shellcheck disable=SC2016
  ak_issue 123 23 "triaged" "" "$(ak_body high '**Confidence:** `high`, quoted.' | grep -v '^- \*\*Confidence')"; echo ','
  ak_issue 124 24 "triaged" "" "${GOOD%%\*\*Verify after release*}"$'There are no **Verify after release** checks yet.\n'; echo ','
  ak_issue 125 25 "triaged" "" "${GOOD/\*\*Verify after release\*\*/**Verify after release:**}"
  echo ']'
} > "$AK/backlog/acme__api/open.json"
ak_issue 201 01 "triaged" "" "$GOOD" | jq '[. + {url: "https://github.com/acme/web/issues/201", createdAt: "2026-10-01T00:00:00Z"}]' \
  > "$AK/backlog/acme__web/open.json"
# Who wrote each issue and who commented, as fetch's graph has it: the repo's
# own people, except an outside author (#118), an outside commenter (#119),
# too many comments to read (#120), and no graph row at all (#121). The
# operator wrote #201, with no association to the repo.
jq '[ .[] | {repo: "acme/api", number, author: {login: "sam"}, authorAssociation: "MEMBER", comments: {totalCount: 0, nodes: []}}
      | select(.number != 121)
      | if .number == 118 then .author.login = "mallory" | .authorAssociation = "NONE"
        elif .number == 119 then .comments = {totalCount: 2, nodes: [{author: {login: "sam"}, authorAssociation: "MEMBER"}, {author: {login: "Eve"}, authorAssociation: "CONTRIBUTOR"}]}
        elif .number == 120 then .comments = {totalCount: 150, nodes: [range(100) | {author: {login: "sam"}, authorAssociation: "OWNER"}]}
        else . end ]' "$AK/backlog/acme__api/open.json" > "$AK/backlog/acme__api/graph.json"
echo '[{"repo":"acme/web","number":201,"author":{"login":"JDoe"},"authorAssociation":"NONE","comments":{"totalCount":1,"nodes":[{"author":{"login":"jdoe"},"authorAssociation":"NONE"}]}}]' \
  > "$AK/backlog/acme__web/graph.json"
brief scope --config "$CONFIG" --backlog "$AK/backlog" --out "$AK/scope.json" >/dev/null
cat > "$AK/prs.json" <<'JSON'
{"status":"ok","sessions_read":true,"in_flight":[{"key":"acme/api#109","state":"PR in review","url":"https://github.com/acme/api/issues/109","title":"Issue 109"}]}
JSON
ak_settings() { # ak_settings <enabled> <watcher> [limit] [excludeTicketRepos json]
  jq -n --argjson e "$1" --argjson w "$2" --argjson l "${3:-3}" --argjson x "${4:-[]}" \
    '{automation: {auto_create_watcher_enabled: $w, auto_kickoff: {enabled: $e, daily_limit: $l}, config_readable: true,
                   defaults: {exclude_ticket_repos: $x}}}' > "$FIX/automation.json"
}
ak_settings true true
echo '{"sessions":[]}' > "$FIX/sessions.json"
LOGF="$AK/state/auto-kickoff.jsonl"
NOW_AK=2026-12-08T08:00:00Z

out=$(brief litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json" --log "$LOGF" --now "$NOW_AK")
check "litmus is ok and the round may start up to 3" "ok on 3" "$(jq -r '"\(.status) \(.auto_kickoff.state) \(.auto_kickoff.budget)"' <<<"$out")"
check "passing tickets, oldest first" "acme/web#201 acme/api#101 acme/api#106 acme/api#111 acme/api#114 acme/api#125" "$(jq -r '[.pass[].key] | join(" ")' <<<"$out")"
fails() { jq -r --arg k "$1" '.fail[] | select(.key == $k) | .failed | join("; ")' <<<"$out"; }
check "confidence below high fails" "confidence is \`medium\`, not \`high\`" "$(fails acme/api#102)"
check "low confidence fails too" "confidence is \`low\`, not \`high\`" "$(fails acme/api#117)"
check "not triaged fails" "not labelled \`triaged\`" "$(fails acme/api#103)"
check "a breaking label fails, by word" "labelled \`breaking-change\`" "$(fails acme/api#104)"
check "a security label fails" "labelled \`security\`" "$(fails acme/api#116)"
check "Depends on fails: a later wave" "depends on other tickets (wave 2 or later): \`/crow-cascade-epic\` starts it" "$(fails acme/api#105)"
check "Depends on a T label fails too" "depends on other tickets (wave 2 or later): \`/crow-cascade-epic\` starts it" "$(fails acme/api#112)"
check "the defer label fails" "deprioritized (\`P3\`)" "$(fails acme/api#108)"
check "in flight fails" "already in flight: PR in review" "$(fails acme/api#109)"
contains "an epic fails" "$(fails acme/api#110)" "an epic: \`/crow-cascade-epic\` starts its waves"
check "no Verify after release fails" "no **Verify after release** checks" "$(fails acme/api#113)"
check "already crow:auto fails" "already labelled \`crow:auto\`" "$(fails acme/api#115)"
check "someone else's ticket is out of scope, so never checked" "" "$(jq -r '.fail[] | select(.key == "acme/api#107") | .key' <<<"$out")"
check "a wave-1 sub-ticket passes, named as one" "true" "$(jq '.pass[] | select(.key == "acme/api#111") | .checks | contains("a wave-1 sub-ticket of acme/api#110")' <<<"$out")"
check "the operator's own ticket passes (case-insensitive)" "true" "$(jq '.pass[] | select(.key == "acme/api#106") | .checks | contains("assigned to the operator")' <<<"$out")"
check "CRLF bodies and a Triaged label pass" "true" "$(jq '[.pass[].key] | index("acme/api#114") != null' <<<"$out")"
check "an outside author fails, whoever triaged it" "written by @mallory (\`NONE\`), who isn't an owner, member or collaborator of the repo" "$(fails acme/api#118)"
check "a comment from outside the repo's people fails" "commented on by @Eve, outside the repo's owners, members and collaborators" "$(fails acme/api#119)"
check "too many comments to check fails" "more than 100 comments, too many to check who wrote them" "$(fails acme/api#120)"
check "who wrote it, unread (no graph), fails" "who wrote it could not be read; who commented could not be read" "$(fails acme/api#121)"
check "the operator's own ticket and comments pass, whatever their association" "true" "$(jq '[.pass[].key] | index("acme/web#201") != null' <<<"$out")"
check "a Confidence outside the diagnosis doesn't count" "confidence is \`medium\`, not \`high\`" "$(fails acme/api#122)"
check "a Confidence only outside the diagnosis is none" "no **Confidence** in its diagnosis" "$(fails acme/api#123)"
check "Verify after release named in prose isn't the checks" "no **Verify after release** checks" "$(fails acme/api#124)"
contains "what passed names the trust line" "$(jq -r '.pass[0].checks' <<<"$out")" "written and commented on only by the repo's own people"
check "the standard's own **Verify after release:** form passes" "true" "$(jq '[.pass[].key] | index("acme/api#125") != null' <<<"$out")"
check "counts" '{"checked":25,"pass":6,"fail":19}' "$(jq -c .counts <<<"$out")"
# A paused Crow session still holds its ticket, for litmus as for autokick.
echo '{"sessions":[{"id":"S-7","name":"api-114","status":"paused","ticket_url":"https://github.com/acme/api/issues/114"}]}' > "$FIX/sessions.json"
out=$(brief litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json" --log "$LOGF" --now "$NOW_AK")
check "a paused session is in flight in litmus too" "already in flight: Crow session api-114 (paused)" "$(fails acme/api#114)"
echo '{"sessions":[]}' > "$FIX/sessions.json"

ak_gate() { brief litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json" --log "$LOGF" --now "$NOW_AK" | jq -r '"\(.auto_kickoff.state) \(.auto_kickoff.budget)"'; }
ak_settings false true;  check "off by default: nothing starts" "off 0" "$(ak_gate)"
ak_settings true false;  check "the crow:auto watcher off: nothing starts" "watcher_off 0" "$(ak_gate)"
ak_settings true true
mv "$FIX/sessions.json" "$FIX/sessions.json.off"
check "Crow sessions unread: nothing starts" "sessions_unread 0" "$(ak_gate)"
mv "$FIX/sessions.json.off" "$FIX/sessions.json"
mv "$FIX/automation.json" "$FIX/automation.json.off"
check "settings unread (Crow down): nothing starts" "unread 0" "$(ak_gate)"
mv "$FIX/automation.json.off" "$FIX/automation.json"
jq '.automation.config_readable = false' "$FIX/automation.json" > "$FIX/a.json" && mv "$FIX/a.json" "$FIX/automation.json"
check "an undecodable config.json: nothing starts" "unread 0" "$(ak_gate)"
ak_settings true true 99
check "the limit is clamped to 25, and one round starts at most kickoff.wave_size" "on 25 10" \
  "$(brief litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json" --log "$LOGF" --now "$NOW_AK" | jq -r '.auto_kickoff | "\(.state) \(.daily_limit) \(.budget)"')"
mem_gate() { # mem_gate <free pct> — the litmus gate with that much memory free
  BRIEF_FREE_PCT="$1" bash "$BRIEF_SH" litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json" --log "$LOGF" --now "$NOW_AK"
}
check "too little free memory: nothing starts" "memory_low 0" "$(mem_gate 5 | jq -r '"\(.auto_kickoff.state) \(.auto_kickoff.budget)"')"
contains "and says so, with the floor" "$(mem_gate 5 | jq -r .auto_kickoff.message)" "under the 20% floor"
check "free memory unreadable: nothing starts" "memory_low 0" "$(mem_gate lots | jq -r '"\(.auto_kickoff.state) \(.auto_kickoff.budget)"')"
echo SAM > "$FIX/viewer"
check "gh signed in as someone other than the operator: nothing starts" "viewer_mismatch 0" "$(ak_gate)"
contains "and says whose issues the watcher starts" "$(brief litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json" --log "$LOGF" --now "$NOW_AK" | jq -r .auto_kickoff.message)" "starts only issues assigned to @SAM"
echo JDoe > "$FIX/viewer"
check "the same login in another case is the operator" "on" "$(ak_gate | cut -d' ' -f1)"
rm -f "$FIX/viewer"; touch "$FIX/viewer-fail"
check "gh's account unreadable: nothing starts" "viewer_unread 0" "$(ak_gate)"
rm -f "$FIX/viewer-fail"
# A repo the crow:auto watcher skips (excludeTicketRepos, by its own rule).
ak_settings true true 3 '["ACME/W*"]'
out=$(brief litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json" --log "$LOGF" --now "$NOW_AK")
check "a ticket in a repo the watcher skips fails, naming the setting" \
  "in acme/web, which \`excludeTicketRepos\` (\`ACME/W*\`) hides from the \`crow:auto\` watcher, so a label would start nothing" "$(fails acme/web#201)"
check "the other repo's tickets still pass" "acme/api#101 acme/api#106 acme/api#111 acme/api#114 acme/api#125" "$(jq -r '[.pass[].key] | join(" ")' <<<"$out")"
ak_settings true true 3 '["*/WEB", "acme/api-old"]'
check "a suffix glob skips it too; a near name doesn't" "false true" \
  "$(brief litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json" --log "$LOGF" --now "$NOW_AK" | jq -r '[.pass[].key] | "\(index("acme/web#201") != null) \(index("acme/api#101") != null)"')"
ak_settings true true
ak_settings true true 2
mkdir -p "$(dirname "$LOGF")"
printf '%s\n' '{"at":"2026-12-07T09:00:00Z","key":"acme/api#1","result":"labelled crow:auto"}' \
  '{"at":"2026-12-07T07:00:00Z","key":"acme/api#2","result":"labelled crow:auto"}' \
  '{"at":"2026-12-07T10:00:00Z","key":"acme/api#3","result":"failed: HTTP 403"}' > "$LOGF"
check "only labelled lines in the last 24 hours count" "on 1" "$(ak_gate)"
echo '{"at":"2026-12-08T07:00:00Z","key":"acme/api#4","result":"labelled crow:auto"}' >> "$LOGF"
check "the limit reached: nothing starts" "limit_reached 0" "$(ak_gate)"
echo '{"at": "2026-12-08T07:' >> "$LOGF"
check "an unreadable log line stops it rather than undercounting" "log_unreadable 0" "$(ak_gate)"
rm -f "$LOGF"
ak_settings true true 3

# autokick re-reads each pick on GitHub before labelling it.
ak_view() { # ak_view <owner__name> <n> <jq edit> — the issue as autokick's GraphQL re-read returns it
  local dir="$AK/backlog/${1}"
  jq -c --argjson n "$2" --slurpfile g "$dir/graph.json" "
    .[] | select(.number == \$n)
    | . + ([\$g[0][] | select(.number == \$n) | {author, authorAssociation, comments}] | .[0] // {})
    | . + {state: \"OPEN\", closedByPullRequestsReferences: {nodes: []}}
    | $3
    | .labels = {nodes: .labels} | .assignees = {nodes: .assignees}" "$dir/open.json" > "$FIX/view-$1-$2.json"
}
for n in 101 106 111 114; do ak_view acme__api "$n" '.'; done
ak_view acme__web 201 '.'
# Since the fetch, #101 picked up a security label.
ak_view acme__api 101 '.labels += [{name: "security"}]'
cat > "$AK/picks.json" <<'JSON'
[{"key":"acme/web#201","why":"Users hit it daily; the fix is one function."},
 {"key":"acme/api#101","why":"Small and contained."},
 {"key":"acme/api#106","why":"Already yours."},
 {"key":"acme/api#111","why":"Wave 1 of billing."},
 {"key":"acme/api#114","why":"Also good."}]
JSON
: > "$FIX/gh.log"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" \
      --round-id r20261208 --now "$NOW_AK" --out "$AK/autokick.json")
check "autokick is ok" "ok on" "$(jq -r '"\(.status) \(.auto_kickoff.state)"' <<<"$out")"
check "started up to the limit, in the picks' order" '["acme/web#201","acme/api#106","acme/api#111"]' "$(jq -c .started <<<"$out")"
check "a pick that fails the re-check is skipped, with why" "fails the litmus now: labelled \`security\`" "$(jq -r '.skipped[] | select(.key == "acme/api#101") | .why' <<<"$out")"
check "a pick past the limit is held" '["acme/api#114"]' "$(jq -c .held <<<"$out")"
check "the unassigned ticket is assigned to the operator first" "1" "$(grep -c '^issue edit https://github.com/acme/web/issues/201 --add-assignee jdoe' "$FIX/gh.log" | tr -d ' ')"
check "the operator's own ticket isn't reassigned" "0" "$(grep -c 'issues/106 --add-assignee' "$FIX/gh.log" | tr -d ' ')"
check "each started ticket is labelled crow:auto" "3" "$(grep -c -- '--add-label crow:auto' "$FIX/gh.log" | tr -d ' ')"
check "nothing is labelled for the skipped or held picks" "0" "$(grep -cE 'issues/(101|114) --add-label' "$FIX/gh.log" | tr -d ' ')"
check "the log has one line per started ticket" "3" "$(wc -l < "$LOGF" | tr -d ' ')"
check "each log line names the round, the reason and the litmus" "r20261208|Users hit it daily; the fix is one function.|labelled crow:auto|true" \
  "$(head -1 "$LOGF" | jq -r '"\(.round_id)|\(.why)|\(.result)|\(.assigned)"')"
contains "and what passed" "$(head -1 "$LOGF")" "Verify after release"
check "the full result is in --out" "3 1 1" "$(jq -r '"\(.started | length) \(.held | length) \(.skipped | length)"' "$AK/autokick.json")"
check "with its message" "Started 3 this round: 3 of 3 in the last 24 hours. 1 more passed and wait for a later round." "$(jq -r .auto_kickoff.message "$AK/autokick.json")"
check "the lock is released" "no" "$([[ -e "$LOGF.lock" ]] && echo yes || echo no)"

: > "$FIX/gh.log"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "a second run the same day starts nothing" "limit_reached []" "$(jq -c '"\(.auto_kickoff.state) \(.started)"' <<<"$out" | jq -r .)"
check "and calls GitHub for nothing" "0" "$(wc -l < "$FIX/gh.log" | tr -d ' ')"

# A day later: the log still remembers what it started.
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261209 --now 2026-12-09T09:00:00Z)
check "a ticket already in the log is never labelled twice" "already started automatically: it is in the log" "$(jq -r '.skipped[] | select(.key == "acme/web#201") | .why' <<<"$out")"
check "the next day starts the one held over" '["acme/api#114"]' "$(jq -c '[.started[].key]' <<<"$out")"

# A live Crow session, a ticket outside the scope, a repo without the label, a refused edit.
rm -f "$LOGF"
cat > "$FIX/sessions.json" <<'JSON'
{"sessions":[{"id":"S-9","name":"api-111","status":"paused","ticket_url":"https://github.com/ACME/api/issues/111"},
             {"id":"S-8","name":"old","status":"completed","ticket_url":"https://github.com/acme/api/issues/114"}]}
JSON
touch "$FIX/label-missing-acme__web"
touch "$FIX/edit-fail-acme__api-106"
echo '[{"key":"acme/web#201","why":"a"},{"key":"acme/api#106","why":"b"},{"key":"acme/api#111","why":"c"},{"key":"acme/api#107","why":"d"},{"key":"acme/api#114","why":"e"}]' > "$AK/picks2.json"
: > "$FIX/gh.log"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks2.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "a live session (any status but completed or archived) is in flight" "fails the litmus now: already in flight: Crow session api-111 (paused)" \
  "$(jq -r '.skipped[] | select(.key == "acme/api#111") | .why' <<<"$out")"
check "a pick outside the round's scope is skipped" "not in this round's scope" "$(jq -r '.skipped[] | select(.key == "acme/api#107") | .why' <<<"$out")"
check "a repo without crow:auto gets the label created, then labelled" "1 2" \
  "$(grep -c '^label create crow:auto -R acme/web' "$FIX/gh.log" | tr -d ' ') $(grep -c 'issues/201 --add-label' "$FIX/gh.log" | tr -d ' ')"
contains "a refused edit fails, with why" "$(jq -r '.failed[] | select(.key == "acme/api#106") | .why' <<<"$out")" "HTTP 403"
check "started: the label-created one and the completed-session one" '["acme/web#201","acme/api#114"]' "$(jq -c '[.started[].key]' <<<"$out")"
check "a failure is logged but doesn't count toward the limit" "2 1" \
  "$(grep -c '"labelled crow:auto"' "$LOGF" | tr -d ' ') $(grep -c '"failed: ' "$LOGF" | tr -d ' ')"
rm -f "$FIX/edit-fail-acme__api-106"
echo '{"sessions":[]}' > "$FIX/sessions.json"

# A pick in a repo the watcher skips is never labelled, nor read.
rm -f "$LOGF"; ak_settings true true 3 '["acme/web"]'
: > "$FIX/gh.log"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "autokick skips a pick in a repo the watcher skips, saying why" \
  "in acme/web, which \`excludeTicketRepos\` (\`acme/web\`) hides from the \`crow:auto\` watcher, so a label would start nothing" \
  "$(jq -r '.skipped[] | select(.key == "acme/web#201") | .why' <<<"$out")"
check "without touching it on GitHub, and the next picks start" "0 0 [\"acme/api#106\",\"acme/api#111\",\"acme/api#114\"]" \
  "$(grep -c 'i201: issue' "$FIX/gh.log" | tr -d ' ') $(grep -c 'issues/201 ' "$FIX/gh.log" | tr -d ' ') $(jq -c '[.started[].key]' <<<"$out")"
rm -f "$LOGF"; ak_settings true true

# A label refused after the assignment went on: the assignment is undone.
rm -f "$LOGF"; touch "$FIX/label-fail-acme__web-201"
echo '[{"key":"acme/web#201","why":"a"}]' > "$AK/picks-201.json"
: > "$FIX/gh.log"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks-201.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
contains "a refused label fails, with why" "$(jq -r '.failed[0].why' <<<"$out")" "HTTP 422"
check "the operator assigned for it is removed again" "1" "$(grep -c '^issue edit https://github.com/acme/web/issues/201 --remove-assignee jdoe' "$FIX/gh.log" | tr -d ' ')"
check "and the log says the ticket isn't left assigned" "false" "$(jq -r .assigned "$LOGF")"
rm -f "$FIX/label-fail-acme__web-201" "$LOGF"

# Read on GitHub right before labelling: open PRs opened since prs ran, and
# who has commented since the fetch.
rm -f "$LOGF"
ak_view acme__web 201 '.closedByPullRequestsReferences.nodes = [{number: 77, state: "OPEN", repository: {nameWithOwner: "someone/fork"}}]'
ak_view acme__api 106 '.comments = {totalCount: 1, nodes: [{author: {login: "eve"}, authorAssociation: "NONE"}]}'
jq -n '[{number: 88, url: "https://github.com/acme/web/pull/88", body: "Refs acme/api#111: a first pass."}]' > "$FIX/prs-acme__web-open.json"
echo '[{"key":"acme/web#201","why":"a"},{"key":"acme/api#106","why":"b"},{"key":"acme/api#111","why":"c"},{"key":"acme/api#114","why":"d"}]' > "$AK/picks3.json"
: > "$FIX/gh.log"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks3.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "an open PR that would close it, opened since prs ran, is in flight" "fails the litmus now: already in flight: open PR someone/fork#77" \
  "$(jq -r '.skipped[] | select(.key == "acme/web#201") | .why' <<<"$out")"
check "so is an open PR in a configured repo that refs it" "fails the litmus now: already in flight: open PR acme/web#88" \
  "$(jq -r '.skipped[] | select(.key == "acme/api#111") | .why' <<<"$out")"
check "a comment from outside the repo's people since the fetch fails" "fails the litmus now: commented on by @eve, outside the repo's owners, members and collaborators" \
  "$(jq -r '.skipped[] | select(.key == "acme/api#106") | .why' <<<"$out")"
check "the clear one starts" '["acme/api#114"]' "$(jq -c '[.started[].key]' <<<"$out")"
check "nothing is labelled for the others" "0" "$(grep -cE 'issues/(201|106|111) --add-label' "$FIX/gh.log" | tr -d ' ')"
check "open PRs are re-read in every configured repo for each pick that passes the re-read" "4" "$(grep -c '^pr list' "$FIX/gh.log" | tr -d ' ')"
rm -f "$LOGF"
rm "$FIX/prs-acme__api-open.json"
echo '[{"key":"acme/api#114","why":"d"}]' > "$AK/picks4.json"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks4.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
contains "open PRs that can't be re-read fail the pick" "$(jq -r '.failed[] | select(.key == "acme/api#114") | .why' <<<"$out")" "could not re-read open PRs in acme/api"
check "and nothing starts" "0" "$(jq '.started | length' <<<"$out")"
echo '[]' > "$FIX/prs-acme__api-open.json"; echo '[]' > "$FIX/prs-acme__web-open.json"
ak_view acme__web 201 '.'; ak_view acme__api 106 '.'

# One round starts at most kickoff.wave_size, as Phase 7's kickoffs do.
rm -f "$LOGF"
jq '.kickoff = {wave_size: 2, min_free_pct: 20}' "$CONFIG" > "$AK/config-wave.json"
out=$(brief autokick --config "$AK/config-wave.json" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "a wave of 2 starts 2 of the 3 allowed" '["acme/web#201","acme/api#106"]' "$(jq -c '[.started[].key]' <<<"$out")"
check "and holds the rest for a later round, saying why" "this round started 2, the most one round starts (\`kickoff.wave_size\`)" \
  "$(jq -r '.held[] | select(.key == "acme/api#111") | .why' <<<"$out")"

# A log that can't be written stops autokick before any label goes on.
rm -f "$LOGF"; : > "$LOGF"; chmod 444 "$LOGF"
: > "$FIX/gh.log"
if [[ ! -w "$LOGF" ]]; then
  o=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK"); rc=$?
  check "an unwritable log: autokick fails before labelling anything" "2 0" "$rc $(grep -c -- '--add-label' "$FIX/gh.log" | tr -d ' ')"
  contains "and says so" "$o" "cannot write the log"
  check "and releases its lock" "no" "$([[ -e "$LOGF.lock" ]] && echo yes || echo no)"
fi
chmod 644 "$LOGF"; rm -f "$LOGF"

# Gates and bad picks.
rm -f "$LOGF"
ak_settings false true
: > "$FIX/gh.log"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "off: every pick is held and GitHub is untouched" "off 5 0" "$(jq -r '"\(.auto_kickoff.state) \(.held | length)"' <<<"$out") $(wc -l < "$FIX/gh.log" | tr -d ' ')"
check "with the setting named" "true" "$(jq '.auto_kickoff.message | contains("Settings → Automation")' <<<"$out")"
ak_settings true true
rm "$FIX/sessions.json"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "Crow sessions unreadable now: nothing starts" "sessions_unread 0" "$(jq -r '"\(.auto_kickoff.state) \(.started | length)"' <<<"$out")"
echo '{"sessions":[]}' > "$FIX/sessions.json"
mkdir -p "$LOGF.lock"; touch -t 202001010000 "$LOGF.lock"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "a stale lock (10+ minutes) is taken over" "ok" "$(jq -r .status <<<"$out")"
mkdir -p "$LOGF.lock" "$LOGF.lock.takeover"; touch -t 202001010000 "$LOGF.lock" "$LOGF.lock.takeover"
out=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF" --round-id r20261208 --now "$NOW_AK")
check "so is a stale lock whose takeover crashed, and neither is left behind" "ok no no" \
  "$(jq -r .status <<<"$out") $([[ -e "$LOGF.lock" ]] && echo yes || echo no) $([[ -e "$LOGF.lock.takeover" ]] && echo yes || echo no)"
expect_picks_error() { # expect_picks_error <description> <picks json> <needle>
  printf '%s\n' "$2" > "$AK/bad-picks.json"
  local o rc
  o=$(brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/bad-picks.json" --log "$LOGF" --round-id r20261208); rc=$?
  check "$1: exits 1" "1" "$rc"
  contains "$1: says why" "$o" "$3"
}
expect_picks_error "picks not an array" '{"key":"acme/api#1"}' "must be a JSON array"
expect_picks_error "a pick without why" '[{"key":"acme/api#101"}]' "why is required"
expect_picks_error "a pick that isn't owner/name#N" '[{"key":"101","why":"x"}]' "key must be owner/name#N"
expect_picks_error "a pick twice" '[{"key":"acme/api#101","why":"x"},{"key":"ACME/api#101","why":"y"}]' "picked more than once"
check "autokick needs --round-id" "2" "$(rc_of brief autokick --config "$CONFIG" --scope "$AK/scope.json" --prs "$AK/prs.json" --picks "$AK/picks.json" --log "$LOGF")"
check "litmus needs --log" "2" "$(rc_of brief litmus --config "$CONFIG" --backlog "$AK/backlog" --scope "$AK/scope.json" --prs "$AK/prs.json")"

# compose puts what started on the brief, and never on a card.
out=$(brief compose --config "$CONFIG" --round "$ROUND" --cards "$CARDS" --autokick "$AK/autokick.json" --now 2026-10-26T08:00:00Z --out "$AK/brief.json")
check "compose with --autokick is ok" "ok" "$(jq -r .status <<<"$out")"
check "the brief lists what started, with why" "acme/web#201|Users hit it daily; the fix is one function." "$(jq -r '.auto_kickoff.started[0] | "\(.key)|\(.why)"' "$AK/brief.json")"
check "and what was held" '["acme/api#114"]' "$(jq -c '[.auto_kickoff.held[].key]' "$AK/brief.json")"
check "and the round's message" "true" "$(jq '.auto_kickoff.message | startswith("Started 3 this round")' "$AK/brief.json")"
check "the brief checks clean" "ok" "$(brief check --brief "$AK/brief.json" | jq -r .status)"
jq '. + [{"section":"kickoff","key":"acme/api#106","title":"Again","rec":"kickoff","effort":"Hours","timing":"any-time","summary":"Dup.",
  "who_notices":{"today":"a","after":"b","asked_by":"c","internal":true},"pros":["p"],"cons":["c"],
  "risk":{"level":"low","if_wrong":"a","undo":"b","notice":"c"},"why_now":"now"}]' "$CARDS" > "$AK/cards-dup.json"
o=$(brief compose --config "$CONFIG" --round "$ROUND" --cards "$AK/cards-dup.json" --autokick "$AK/autokick.json" --out "$AK/never.json"); rc=$?
check "a card for a ticket that started automatically is refused" "1" "$rc"
contains "and says why" "$o" "auto kick-off started it this round"
# An undecided card from the last round whose ticket just started isn't carried.
jq '.started = [{"key":"acme/web#7","url":"https://github.com/acme/web/issues/7","title":"Dark mode contrast","why":"x","checks":"y"}]' "$AK/autokick.json" > "$AK/autokick-web7.json"
mkdir -p "$AK/empty-decisions"
echo '{"round_id":"r20261027","round":"2026-10-27"}' > "$AK/round2.json"
out=$(brief compose --config "$CONFIG" --round "$AK/round2.json" --cards "$TMP/cards3.json" --prev-brief "$R1" --decisions "$AK/empty-decisions" \
      --autokick "$AK/autokick-web7.json" --now 2026-10-27T08:00:00Z --out "$AK/brief2.json")
check "a carried card that started automatically is retired" '["r20261026-acme-web-7"]' "$(jq -c .auto_retired <<<"$out")"
check "the rest still carry" "false true" "$(jq -r '[.cards[].key] | "\(index("acme/web#7") != null) \(index("acme/web#9") != null)"' "$AK/brief2.json")"
jq '.auto_kickoff.started = "lots"' "$AK/brief.json" > "$AK/bad-brief.json"
contains "a malformed auto_kickoff fails the check" "$(brief check --brief "$AK/bad-brief.json")" "auto_kickoff must be"

# The page shows the section.
out=$(brief build --brief "$AK/brief.json" --out "$AK/page.html" --first-publish)
check "a brief with auto kick-off builds" "ok" "$(jq -r .status <<<"$out")"
contains "the page has the Started automatically section" "$(cat "$AK/page.html")" 'id="auto-sec"'
if command -v node >/dev/null 2>&1; then
  rt=$(node -e '
    const fs = require("fs");
    const h = fs.readFileSync(process.argv[1], "utf8");
    const m = h.match(/<script type="application\/json" id="brief-data">\n([\s\S]*?)\n<\/script>/);
    const d = JSON.parse(m[1]);
    new Function(h.split("<script>\n")[1].split("</script>")[0]);
    console.log(d.auto_kickoff.started.map(function (s) { return s.key; }).join(","));
  ' "$AK/page.html" 2>&1)
  check "auto kick-off data round-trips (node)" "acme/web#201,acme/api#106,acme/api#111" "$rt"
fi

for r in acme__api acme__web; do mv "$FIX/prs-$r-open.json.saved" "$FIX/prs-$r-open.json"; done
unset BRIEF_FREE_PCT

# ─── deferred ────────────────────────────────────────────────────────────────
echo "deferred"
mkrepo() { # mkrepo <dir> <origin url> <file> <content>
  mkdir -p "$1"
  git -C "$1" init -q
  git -C "$1" remote add origin "$2"
  printf '%s\n' "$4" > "$1/$3"
  git -C "$1" add -A
  git -C "$1" -c user.email=t@example.com -c user.name=t commit -qm init
  git -C "$1" update-ref refs/remotes/origin/main HEAD
  git -C "$1" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
}
mkrepo "$TMP/git-api" "https://github.com/acme/api.git" "main.go" $'// DEFERRED(#12): drop the shim\n// DEFERRED(#123): unrelated'
mkrepo "$TMP/git-web" "git@github.com:acme/web.git" "app.ts" $'// DEFERRED(acme/api#12): web side\n// DEFERRED(#12): web\'s own #12'
echo '// DEFERRED(#12): only in the working tree' >> "$TMP/git-api/main.go"
out=$(brief deferred --issue acme/api#12 --repo-path "$TMP/git-api" --repo-path "$TMP/git-web")
check "markers on the default branch, in its own repo and cross-repo" "2 false" "$(jq -r '"\(.count) \(.clear)"' <<<"$out")"
check "where they are" "main.go:1 app.ts:1" "$(jq -r '[.markers[] | "\(.file):\(.line)"] | join(" ")' <<<"$out")"
check "#12 doesn't match #123, nor another repo's bare #12, nor the working tree" "2" "$(jq -r '.markers | length' <<<"$out")"
check "the ref came from origin/HEAD" "origin/main" "$(jq -r '.searched[0].ref' <<<"$out")"
out=$(brief deferred --issue acme/api#5 --repo-path "$TMP/git-api")
check "no markers: clear" "0 true" "$(jq -r '"\(.count) \(.clear)"' <<<"$out")"
out=$(brief deferred --issue acme/api#5 --repo-path "$TMP/git-api" --ref origin/nope)
check "a missing ref is an error, never clear" "false 1" "$(jq -r '"\(.clear) \(.errors | length)"' <<<"$out")"
out=$(brief deferred --issue acme/api#5 --repo-path "$TMP/not-a-repo")
check "a path that isn't a checkout is an error, never clear" "false" "$(jq -r .clear <<<"$out")"
check "--issue must be owner/name#N" "2" "$(rc_of brief deferred --issue 12 --repo-path "$TMP/git-api")"

# ─── state (#1709) ───────────────────────────────────────────────────────────
echo "state"
SD="$TMP/state-brief"; SS="$TMP/job-state/backlog-brief/acme"
mkdir -p "$SD/rounds/r20261026/raw" "$SD/rounds/r20261025"
echo '{"repos": ["acme/api"]}' > "$SD/config.json"
echo 'https://claude.ai/artifact/abc' > "$SD/artifact-url"
echo 'r20261026' > "$SD/current-round"
for f in round cards brief; do echo '{"f": "'"$f"'"}' > "$SD/rounds/r20261026/$f.json"; done
echo '[]' > "$SD/rounds/r20261026/scope.json"
echo '{}' > "$SD/rounds/r20261026/raw/doc.json"
echo '{}' > "$SD/rounds/r20261025/brief.json"
echo '<html>' > "$SD/page.html"
out=$(brief state pull --brief-dir "$SD" --state-dir "$SS")
check "pull with nothing saved yet copies nothing" "ok 0 null" "$(jq -r '"\(.status) \(.files | length) \(.round)"' <<<"$out")"
check "and keeps the local brief" "r20261026" "$(cat "$SD/current-round")"
out=$(brief state push --brief-dir "$SD" --state-dir "$SS")
check "push keeps the config, the URL, the round and its round, cards and brief" \
  "artifact-url config.json current-round rounds/r20261026/brief.json rounds/r20261026/cards.json rounds/r20261026/round.json" \
  "$(cd "$SS" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ' | sed 's/ $//')"
check "and says which round" "ok r20261026 6" "$(jq -r '"\(.status) \(.round) \(.files | length)"' <<<"$out")"
OD="$TMP/other-brief"
out=$(brief state pull --brief-dir "$OD" --state-dir "$SS")
check "pull on the other machine restores the page's URL" "https://claude.ai/artifact/abc" "$(cat "$OD/artifact-url")"
check "and the round's brief and cards" '{"f": "brief"} {"f": "cards"}' \
  "$(cat "$OD/rounds/r20261026/brief.json") $(cat "$OD/rounds/r20261026/cards.json")"
echo 'r20261027' > "$OD/current-round"
mkdir -p "$OD/rounds/r20261027"
for f in round cards brief; do echo '{"n": 2}' > "$OD/rounds/r20261027/$f.json"; done
brief state push --brief-dir "$OD" --state-dir "$SS" >/dev/null
check "push keeps only the current round" "r20261027" "$(ls "$SS/rounds")"
out=$(brief state pull --brief-dir "$SD" --state-dir "$SS")
check "the saved state wins over an older local round" "r20261027 r20261026" \
  "$(cat "$SD/current-round") $(jq -r .replaced_round <<<"$out")"
check "and pull leaves the rest of the brief folder alone" "<html>" "$(cat "$SD/page.html")"
echo '../../etc' > "$SS/current-round"
o=$(brief state pull --brief-dir "$SD" --state-dir "$SS"); rc=$?
check "a saved round id that isn't a plain name is refused" "1" "$rc"
contains "and says so" "$o" "not a round id"
check "and nothing was copied" "r20261027" "$(cat "$SD/current-round")"
echo 'r20261027' > "$SS/current-round"
echo 'not json' > "$SS/rounds/r20261027/cards.json"
o=$(brief state pull --brief-dir "$SD" --state-dir "$SS"); rc=$?
check "a saved JSON file that doesn't parse is refused" "1" "$rc"
contains "naming it" "$o" "rounds/r20261027/cards.json is not valid JSON"
echo 'secret' > "$TMP/secret"
rm "$OD/config.json" && ln -s "$TMP/secret" "$OD/config.json"
o=$(brief state push --brief-dir "$OD" --state-dir "$SS"); rc=$?
check "a symlink is never pushed" "1" "$rc"
contains "and says why" "$o" "config.json is a symlink"
check "state needs pull or push" "2" "$(rc_of brief state sync --brief-dir "$SD" --state-dir "$SS")"
check "and both folders" "2" "$(rc_of brief state pull --brief-dir "$SD")"
JD="$TMP/job-state-ended"
o=$(CROW_JOB_STATE_DIR="$JD" brief state push --brief-dir "$SD" --state-dir "$JD/backlog-brief/acme"); rc=$?
check "push after Crow saved the run and removed its folder is refused" "1" "$rc"
contains "and says the run has ended" "$o" "this shared job run has ended"
check "and the folder isn't made again" "no" "$([[ -e "$JD" ]] && echo yes || echo no)"
o=$(CROW_JOB_STATE_DIR="$JD" brief state pull --brief-dir "$SD" --state-dir "$JD/backlog-brief/acme"); rc=$?
check "so is pull" "1" "$rc"
mkdir -p "$JD"
check "while the run's folder is there, push works" "0" \
  "$(CROW_JOB_STATE_DIR="$JD" rc_of brief state push --brief-dir "$SD" --state-dir "$JD/backlog-brief/acme")"

# ─── memory ──────────────────────────────────────────────────────────────────
echo "memory"
check "enough free memory" "true 45" "$(BRIEF_FREE_PCT=45 brief memory --min-free 20 | jq -r '"\(.ok) \(.free_pct)"')"
check "too little" "false" "$(BRIEF_FREE_PCT=12 brief memory --min-free 20 | jq -r .ok)"
check "unknown is not ok" "false unknown" "$(BRIEF_FREE_PCT=lots brief memory | jq -r '"\(.ok) \(.source)"')"
check "the host's own reading parses" "true" "$(brief memory --min-free 0 | jq -r '.ok or (.source == "unknown")')"

# ─── corveil ─────────────────────────────────────────────────────────────────
echo "corveil"
out=$(brief corveil search "billing exports")
check "reads run with CORVEIL_NO_CAPTURE=1" "1" "$(jq -r .capture_off <<<"$out")"
check "and pass --no-capture explicitly, then their arguments" "search --no-capture billing exports" "$(jq -r .args <<<"$out")"
check "whoami takes no --no-capture flag" "whoami" "$(brief corveil whoami | jq -r .args)"
o=$(brief corveil search x --no-capture=false); rc=$?
check "a caller can't turn capture back on" "2" "$rc"
contains "and says why" "$o" "sets --no-capture itself"
o=$(brief corveil ontology merge a b); rc=$?
check "a write verb is refused" "2" "$rc"
contains "naming the read verbs" "$o" "read verbs only"
o=$(CORVEIL_BIN="$TMP/no-such-corveil" bash "$BRIEF_SH" corveil whoami); rc=$?
check "no CLI: skip the ontology (exit 3)" "3 skipped" "$rc $(jq -r .status <<<"$o")"

echo
echo "brief_test: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
