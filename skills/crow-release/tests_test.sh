#!/usr/bin/env bash
# Unit tests for tests.sh (CROW-1724): case validation and checks
# routing, the page's Tests tab (coverage, sections, the customer split), the
# card (which tests Crow is told of, what it says is approved), the tally of a results dump (operator-set statuses,
# bad docs, every dump shape, superseded), merging agent result sources into
# write batches, the waiting_on groups and the results mirror (CROW-1775),
# the gaps carry-over (CROW-1747), sources against a real git repo with a fake
# gh, the regression set and the fix cases built from it (CROW-1778), and the
# Corveil profile's helpers, local_stack.sh's guards included (fake docker and
# curl), sign-in, signed-in contexts and the loopback probe (CROW-1776,
# a fake Playwright), and ops checks (CROW-1777): their fields, baselines,
# the when schedule, re-checks, the later checks that Crow keeps the clock of
# (crow#2021), what a daily job of the older skill has left (fake crow), and the
# Corveil Logs Insights runner (fake aws).
#
# Nothing touches Crow, claude.ai or GitHub. The page itself is tested in
# release_test.sh.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RT_SH="$SCRIPT_DIR/tests.sh"
REL_SH="$SCRIPT_DIR/release.sh"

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1724-tests.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

rt() { bash "$RT_SH" "$@"; }

# A synthetic release: acme/api v2.4.0, PRs 51-55, with a customer label
# "globex" on 54 and 55 and two customer sections.
RUN="$TMP/run"
mkdir -p "$RUN/cases" "$RUN/prs"
printf '51\n52 53\n54\n55\n' > "$RUN/prs/list.txt"
cat > "$RUN/release.json" <<'JSON'
{
  "product": "Acme <API>",
  "repo": "acme/api", "tag": "v2.4.0", "prev_tag": "v2.3.0", "published": "2026-12-01",
  "section_order": ["Gateway", "Docs"],
  "area_aliases": {"doc": "Docs", "proxy": "Gateway"},
  "customer": {"name": "Globex", "label": "globex", "prs": [54, 55], "section_order": ["Globex: billing", "Globex: SSO"],
               "blurb": "Globex asked for these; send them the results."},
  "smoke": [
    {"id": "smoke-version", "title": "Prod runs the tag", "steps": ["Open /version."], "expected": ["version is v2.4.0"],
     "checks": [{"expect": 0, "how": "public", "needs": "none"}]}
  ]
}
JSON
cat > "$RUN/cases/a-gateway.json" <<'JSON'
[
  {"id": "retry-after", "area": "Proxy / rate limits", "title": "Retry-After on 429s </script><!-- x", "prs": [51], "issues": [40],
   "what_changed": "429s carry Retry-After.", "where": "GET /limited", "setup": ["a key"],
   "steps": ["curl -sI https://api.example.com/limited"], "expected": ["Retry-After is set", "No body change"],
   "testability": "api", "risk": "low",
   "checks": [{"expect": 0, "how": "public", "needs": "none"}, {"expect": 1, "how": "api", "needs": "auth-read", "note": "diff the body"}]},
  {"id": "staff-sessions", "area": "gateway", "title": "Staff sessions", "prs": [52, 53],
   "what_changed": "12-hour sessions.", "steps": ["Sign in as staff."], "expected": ["Signed out after 12 h"],
   "checks": [{"expect": 0, "how": "human", "needs": "member"}]}
]
JSON
cat > "$RUN/cases/b-customer.json" <<'JSON'
{"cases": [
  {"id": "globex-invoice", "area": "Billing", "title": "Invoice export", "prs": [54],
   "what_changed": "CSV export.", "steps": ["Export."], "expected": ["A CSV"],
   "checks": [{"expect": 0, "how": "browser-auth", "needs": "auth-read"}]},
  {"id": "globex-sso", "area": "Globex: SSO", "title": "SSO for Globex", "prs": [55],
   "what_changed": "SAML.", "steps": ["Sign in."], "expected": ["Signed in", "Audit row"]},
  {"id": "docs-page", "area": "Documentation", "title": "Docs page", "prs": [],
   "what_changed": "New page.", "steps": ["Open it."], "expected": ["It renders"],
   "checks": [{"expect": 0, "how": "browser-public", "needs": "none"}]}
]}
JSON

# mutate <case file> <jq filter> → a copy of $RUN with the filter applied to
# that file. It runs in $(...), so each copy gets its own mktemp directory.
mutate() {
  local d
  d=$(mktemp -d "$TMP/mut.XXXXXX")
  cp -R "$RUN/." "$d/"
  jq "$2" "$RUN/cases/$1" > "$d/cases/$1"
  printf '%s' "$d"
}

echo "== check-cases =="
out=$(rt check-cases --dir "$RUN"); rc=$?
check "valid cases exit 0" "0" "$rc"
check "counts cases, files and smoke" '{"cases":5,"files":2,"smoke":1}' "$(jq -c '{cases, files, smoke}' <<<"$out")"
check "counts routing by how" '{"api":1,"browser-auth":1,"browser-public":1,"human":1,"public":1}' "$(jq -cS '.routing.how' <<<"$out")"
check "counts routing by needs" '{"auth-read":2,"member":1,"none":2}' "$(jq -cS '.routing.needs' <<<"$out")"
check "counts unrouted cases" "1" "$(jq -r '.unrouted' <<<"$out")"
warns=$(jq -r '.warnings | join(" | ")' <<<"$out")
contains "warns about a case with no checks" "$warns" "b-customer.json case 2 (globex-sso): no checks"
lacks "a fully routed case gets no warning" "$warns" "retry-after"

d=$(mutate a-gateway.json '.[0].checks[1].needs = "root" | .[0].checks[0].how = "telepathy" | .[1].checks[0].expect = 3')
out=$(rt check-cases --dir "$d"); rc=$?
check "an invalid checks.needs exits 1" "1" "$rc"
errs=$(jq -r '.errors | join(" | ")' <<<"$out")
contains "names the bad needs" "$errs" "a-gateway.json case 1 (retry-after): check 2: needs must be one of none, auth-read, prod-write"
contains "names the bad how" "$errs" "check 1: how must be one of public, browser-public, api, cli, ci, local, browser-auth, human, env"
contains "names an expect out of range" "$errs" "case 2 (staff-sessions): check 1: expect must be the 0-based index of an expected result (0 to 0)"

d=$(mutate a-gateway.json '.[0].checks = [{"expect": 0, "how": "public", "needs": "none"}]')
out=$(rt check-cases --dir "$d"); rc=$?
check "an expected result with no check is a warning, not an error" "0" "$rc"
contains "names the unrouted expected result" "$(jq -r '.warnings | join(" | ")' <<<"$out")" "retry-after): expected[1] has no check (add one with expect: 1)"

d=$(mutate a-gateway.json '.[1].id = "retry-after" | del(.[0].title) | .[0].steps = [] | .[0].prs = ["51"] | .[0].risk = "huge" | .[0].testability = "vibes"')
out=$(rt check-cases --dir "$d"); rc=$?
check "schema errors exit 1" "1" "$rc"
errs=$(jq -r '.errors | join(" | ")' <<<"$out")
contains "a duplicate id fails" "$errs" 'id "retry-after" is used more than once'
contains "a missing title fails" "$errs" "case 1 (retry-after): title is required"
contains "empty steps fail" "$errs" "steps must be a non-empty list of strings"
contains "string PR numbers fail" "$errs" "prs is required: a list of the release PR numbers"
contains "a bad risk fails" "$errs" "risk must be one of high, medium, low"
contains "a bad testability fails" "$errs" "testability must be one of ui, cli, api"

d=$(mutate a-gateway.json '.[0].id = "has space/slash"')
out=$(rt check-cases --dir "$d"); rc=$?
check "an id the db can't key fails" "1" "$rc"
contains "says why" "$(jq -r '.errors[0]' <<<"$out")" "it is the case's doc id in the page db"

d=$(mutate a-gateway.json '.')
echo '{"x": 1}' > "$d/cases/c-bad.json"
printf '[{"id": ' > "$d/cases/d-broken.json"
jq '.smoke[0].id = "retry-after"' "$RUN/release.json" > "$d/release.json"
out=$(rt check-cases --dir "$d"); rc=$?
check "bad files exit 1" "1" "$rc"
errs=$(jq -r '.errors | join(" | ")' <<<"$out")
contains "a file that is not a case list fails" "$errs" 'c-bad.json: must be an array of cases, or {"cases": [...]}'
contains "a file that is not JSON fails" "$errs" "d-broken.json: not valid JSON"
contains "a smoke id that collides with a case fails" "$errs" 'id "retry-after" is used more than once'

mkdir -p "$TMP/empty/cases"
out=$(rt check-cases --dir "$TMP/empty"); rc=$?
check "no case files exits 1" "1" "$rc"
contains "says to write cases" "$out" "no case files"

echo "== the does of a case =="
d=$(mutate a-gateway.json '.[0].checks[1].needs = "prod-write"')
out=$(rt check-cases --dir "$d"); rc=$?
contains "a case that changes something says what" "$rc $(jq -r '.warnings | join(" | ")' <<<"$out")" "0 a-gateway.json case 1 (retry-after): changes something but has no does"
d=$(mutate a-gateway.json '.[0].checks[1].needs = "prod-write" | .[0].does = "Creates one TEST key and deletes it."')
lacks "and then there is no warning" "$(rt check-cases --dir "$d" | jq -r '.warnings | join(" | ")')" "has no does"
d=$(mutate a-gateway.json '.[0].does = ["x"]')
contains "does must be text" "$(rt check-cases --dir "$d" | jq -r '.errors | join(" | ")')" "does must be a string"

echo "== page-data =="
out=$(rt page-data --dir "$RUN"); rc=$?
check "page-data exits 0" "0" "$rc"
check "covers every PR" '{"cases":5,"release_prs":5,"missing":[]} 1' "$(jq -c '{cases, release_prs, missing}' <<<"$out") $(jq '.smoke | length' <<<"$out")"
sections() { jq -c '[.sections[] | "\(.kind):\(.area):\(.cases | length)"]'; }
check "sections follow section_order, then extra areas, then the customer" \
  '["general:Gateway:2","general:Docs:1","customer:Globex: billing:1","customer:Globex: SSO:1"]' "$(sections <<<"$out")"
check "the customer split counts its cases" "2 Globex" "$(jq -r '"\(.customer_cases) \(.customer.name)"' <<<"$out")"

d=$(mutate a-gateway.json '.[1].prs = [52]')
check "names the PR no case covers" '[53]' "$(rt page-data --dir "$d" | jq -c '.missing')"
echo '{"items": [{"pr": 53, "no_test": "A comment"}, {"pr": 52}]}' > "$d/items.json"
check "a no_test reason covers it" '[]' "$(rt page-data --dir "$d" | jq -c '.missing')"
d=$(mutate a-gateway.json '.[0].prs = [51, 99]')
out=$(rt page-data --dir "$d"); rc=$?
check "a case PR outside the release is reported, not fatal" "0 [99]" "$rc $(jq -c '.extra_prs' <<<"$out")"
d=$(mutate a-gateway.json '.[0].checks[0].needs = "nope"')
out=$(rt page-data --dir "$d"); rc=$?
check "invalid cases are an error" "1" "$rc"
d=$(mutate a-gateway.json '.')
jq 'del(.customer.section_order)' "$RUN/release.json" > "$d/release.json"
check "without a customer section_order, customer cases keep their areas" \
  '["general:Gateway:2","general:Docs:1","customer:Billing:1","customer:Globex: SSO:1"]' "$(rt page-data --dir "$d" | sections)"
jq '.customer.blurb_html = "<b>x</b>"' "$RUN/release.json" > "$d/release.json"
contains "warns that blurb_html is not rendered" "$(rt page-data --dir "$d" | jq -r '.warnings | join(" | ")')" "customer.blurb_html is not rendered"
d=$(mutate a-gateway.json '.'); rm "$d"/cases/*.json
check "no case yet: an empty tab, and what lacks one" '0 [51,52,53,54,55]' "$(rt page-data --dir "$d" | jq -r '"\(.cases) \(.missing)"')"
# A folder from before the two skills were one has no record and no write-ups.
out=$(bash "$REL_SH" build --dir "$RUN" --out "$TMP/old-folder.html"); rc=$?
check "an old test folder still builds a page" "0 5 0" "$rc $(jq -r '"\(.cases) \(.items)"' <<<"$out")"

echo "== card =="
export FAKE_CROW_DB="$TMP/crow.json" CROW_BIN="$SCRIPT_DIR/fake_crow.sh"
fresh_card() { # one release with no test yet, the trial on, and its run folder $C
  rm -f "$FAKE_CROW_DB.log"
  jq -n '{approved: {}, changes: {}, list: [], release: {id: "acme/api@v2.4.0", tests: [], holds: [], questions: [], stopped: null, watch: {state: "live", since: "2026-12-26T10:00:00Z"}, card: {approvals: {offers: [], given: [], stopped: null}}}}' > "$FAKE_CROW_DB"
  C=$(mutate a-gateway.json '.[0].checks[1].needs = "prod-write" | .[0].does = "Creates one TEST key and deletes it."')
  rm -rf "$C/dbdump" "$C/auto"; record 51 52 53 54 55
}
record() { jq -cn '{planned: true, id: "acme/api@v2.4.0", changes: [$ARGS.positional[] | tonumber | {id: "#\(.)", pr: .}]}' --args "$@" > "$C/record.json"; }
ran() { # ran <source> <case> <verdict> <covered>: what a run writes to auto/
  mkdir -p "$C/auto"; [[ -f "$C/auto/$1.json" ]] || echo '{"prefix": "Runs (2026-12-27, API/CLI):", "date": "2026-12-27", "results": {}}' > "$C/auto/$1.json"
  jq --arg c "$2" --arg v "$3" --argjson n "$4" '.results[$c] = {verdict: $v, covered: $n, evidence: ["\($v)"], waiting_on: "agent", next: "x"}' "$C/auto/$1.json" > "$C/x" && mv "$C/x" "$C/auto/$1.json"
}
changed() { jq --arg c "$2" --argjson v "$3" '.results[$c].changed = $v' "$C/auto/$1.json" > "$C/x" && mv "$C/x" "$C/auto/$1.json"; } # changed <source> <case> <true|false>
test_of() { jq -r --arg k "$KEY" '.release.tests[] | select(.title == $k) | '"$1" "$FAKE_CROW_DB"; }
card() { rt card --dir "$C" "$@"; }
approve() { jq --arg t "$1" '.approved[$t] = ([.release.tests[] | select(.title == $t) | .does][0])' "$FAKE_CROW_DB" > "$FAKE_CROW_DB.t" && mv "$FAKE_CROW_DB.t" "$FAKE_CROW_DB"; }
notes() { if [[ -f "$FAKE_CROW_DB.log" ]]; then grep -c '^release|note|' "$FAKE_CROW_DB.log" || true; else echo 0; fi; }
result() { mkdir -p "$C/dbdump/results"; jq -n --arg s "$2" '{status: $s, note: "n", status_by: "agent"}' > "$C/dbdump/results/$1.json"; }
KEY='Retry-After on 429s </script><!-- x (retry-after)'
fresh_card
out=$(card --dry-run); rc=$?
check "a dry run tells Crow nothing" "0 0 6" "$rc $(notes) $(jq '.would_change | length' <<<"$out")"
out=$(card); rc=$?
check "a case that changes something is a test of its own, cases that read are one per area" \
  '0 ["Checks a person does","Read-only checks: Docs","Read-only checks: Globex: billing","Read-only checks: Smoke test","'"$KEY"'","SSO for Globex (globex-sso)"]' "$rc $(jq -c '[.release.tests[].title] | sort' "$FAKE_CROW_DB")"
check "with what it does and its effect" 'Creates one TEST key and deletes it. ["writes"]' "$(jq -r --arg k "$KEY" '.release.tests[] | select(.title == $k) | "\(.does) \(.effects)"' "$FAKE_CROW_DB")"
check "nothing is approved, so nothing may run" '[] 6 on' "$(jq -r '"\(.may_run) \(.waits | length) \(.approvals)"' <<<"$out")"
n=$(notes); card >/dev/null
check "a second run sends nothing: the words an approval covers stay as they are" "$n" "$(notes)"
# Crow trims a name and its words, a zero-width space too.
jq '.[0] |= (.title = "\u200b" + .title | .does = "\u200b" + .does + " \u200b\n")' "$C/cases/a-gateway.json" > "$C/x" && cp "$C/cases/a-gateway.json" "$C/x2" && mv "$C/x" "$C/cases/a-gateway.json"
approve "$KEY"; n=$(notes); out=$(card)
check "nor when a title or its words have space at the ends, and the approval counts" "$n [\"retry-after\"]" "$(notes) $(jq -c '.may_run' <<<"$out")"
mv "$C/x2" "$C/cases/a-gateway.json"; jq '.approved = {}' "$FAKE_CROW_DB" > "$C/x" && mv "$C/x" "$FAKE_CROW_DB"
approve "$KEY"
check "an approved test may run" '["retry-after"] ["retry-after"]' "$(card | jq -c '.may_run') $(jq -c '.may_run' "$C/card.json")"
result retry-after pass
out=$(card)
check "its result reaches Crow, and the approval is used up" 'passed [] []' "$(jq -r --arg k "$KEY" '.release.tests[] | select(.title == $k) | .result' "$FAKE_CROW_DB") $(jq -r '"\(.may_run) \(.ran_without_approval)"' <<<"$out")"
result docs-page fail
out=$(card)
check "a result with no approval is said plainly" 'failed ["Read-only checks: Docs"]' "$(jq -r '.release.tests[] | select(.title == "Read-only checks: Docs") | .result' "$FAKE_CROW_DB") $(jq -c '.ran_without_approval' <<<"$out")"
n=$(notes); rm "$C/dbdump/results/retry-after.json"; card >/dev/null
check "a result that went back to open is not sent by itself" "$n" "$(notes)"
card --reopen retry-after >/dev/null
check "--reopen sends it" "true" "$(jq -r --arg k "$KEY" '.release.tests[] | select(.title == $k) | .result == null' "$FAKE_CROW_DB")"
out=$(card --reopen nope); rc=$?
check "--reopen of no case exits 2" "2" "$rc"
fresh_card; card >/dev/null; approve "$KEY"
jq '.[0].does = "Creates two TEST keys."' "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"
check "changed words need a new approval" '[]' "$(card | jq -c '.may_run')"
approve "$KEY"; "$CROW_BIN" release note --release x --kind test --name "Someone else's" --result open --does d --effect none
jq '[.[1] | .prs = [51, 52, 53]]' "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"
card >/dev/null
check "a case taken out goes from the card, another's test stays" "0 1" "$(jq -r --arg k "$KEY" '"\([.release.tests[] | select(.title == $k)] | length) \([.release.tests[] | select(.title == "Someone else'"'"'s")] | length)"' "$FAKE_CROW_DB")"
fresh_card; card >/dev/null; approve "$KEY"
jq '.release.card.approvals.stopped = {at: "t"}' "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"
check "a stopped release runs nothing" 'stopped [] []' "$(card | jq -r '"\(.over) \(.may_run) \(.waits)"')"
over_with() { fresh_card; card >/dev/null; approve "$KEY"; jq "$1" "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"; }
over_with '.release.closed = {at: "t", by: "x", reason: "r"}'
check "nor does a closed one" 'closed []' "$(card | jq -r '"\(.over) \(.may_run)"')"
over_with '.release.actions = [{kind: "tag", outcome: "pushed"}, {kind: "rollback", outcome: "done", attempt: 1}] | .release.run = {id: 1, attempt: 1}'
check "nor one that was rolled back" 'rolled_back []' "$(card | jq -r '"\(.over) \(.may_run)"')"
with() { jq "$1" "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"; card | jq -r '"\(.over) \(.may_run)"'; }
check "nor one whose roll-back failed, so what is live is not known" 'half_rolled_back []' "$(with '.release.actions[1] |= (.outcome = "failed" | .finished_at = "2026-12-28T10:00:00Z")')"
check "until the operator says it is still live" 'null ["retry-after"]' "$(with '.release.choices = [{kind: "test", at: "2026-12-28T10:05:00Z"}]')"
check "nor one being rolled back" 'being_rolled_back []' "$(with '.release.rollback = {commands: ["x"], approval: "rollback-1"}')"
with 'del(.release.rollback, .release.choices) | .release.actions[1].outcome = "done"' >/dev/null
jq '.release.run.attempt = 2' "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"
check "until it is deployed again" 'null ["retry-after"]' "$(card | jq -r '"\(.over) \(.may_run)"')"
# Replaced: Crow moved its open tests, and refuses a note on one of those.
over_with '.release.replaced = {by: "acme/api@v2.5.0", at: "t"} | (.release.tests[] | select(.title | test("Docs") | not)).moved_to = "acme/api@v2.5.0"'
ran tier3 docs-page pass '[0]'; result docs-page pass; ran tier4 retry-after pass '[0, 1]'; n=$(notes); out=$(card); rc=$?
check "a replaced release takes the result of a test it still has, and says where the others went" '0 replaced [] 5 1' "$rc $(jq -r '"\(.over) \(.may_run) \(.moved | length)"' <<<"$out") $(($(notes) - n))"
out=$(card --reopen retry-after); rc=$?
contains "nothing is opened again on it" "$rc $out" "acme/api@v2.4.0 is replaced: nothing more is run for it"
fresh_card; jq '.release.tests = [{title: "Invite a member (invite)", does: "d", effects: ["writes"], from: "acme/api@v2.3.0"}]' "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"
check "a test Crow moved here with no case is named" '[{"name":"Invite a member (invite)","from":"acme/api@v2.3.0"}]' "$(card | jq -c '.from_earlier')"
fresh_card; jq 'del(.release.card.approvals)' "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"
check "with the trial off it says so, and nothing may run" 'off []' "$(card | jq -r '"\(.approvals) \(.may_run)"')"

# One approval is one run. The approval must not outlive a run Crow never heard of.
fresh_card; card >/dev/null; approve "$KEY"; card >/dev/null
out=$(card --reopen retry-after)
check "a run nobody recorded still uses up its approval when the case is reopened" '[] ["'"$KEY"'"] ["retry-after"]' \
  "$(jq -c --arg k "$KEY" '.may_run, [.waits[].name | select(. == $k)], .reopened' <<<"$out" | paste -sd' ' -)"
approve "$KEY"
check "and a new approval frees one more run" '["retry-after"]' "$(card | jq -c '.may_run')"
fresh_card; card >/dev/null; approve "$KEY"; ran tier4 retry-after fail '[0, 1]'
out=$(card)
check "a run counts before it is on the page" '[] failed' "$(jq -c '.may_run' <<<"$out") $(test_of .result)"
fresh_card; card >/dev/null; approve "$KEY"; ran tier3 retry-after open '[0]'; changed tier3 retry-after false
check "a source that covers only what reads is not the run" '["retry-after"] []' "$(card | jq -c '.may_run, .may_finish' | paste -sd' ' -)"
ran tier4 retry-after open '[1]'; jq '.[0].expected += ["later"] | .[0].checks += [{expect: 2, how: "api", needs: "auth-read"}]' "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"
check "the change has run, so only what reads may be finished" '[] ["retry-after"] null' "$(card | jq -c '.may_run, .may_finish' | paste -sd' ' -) $(test_of .result)"
jq '.[0].does = "Creates two TEST keys."' "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"; card >/dev/null
check "words changed after a run are not sent: it ran under the old ones" "Creates one TEST key and deletes it." "$(test_of .does)"
echo 'half {' > "$C/auto/chrome.json"; out=$(card); rc=$?
contains "a source that can't be read stops it: it could hold a run" "$rc $out" "2 "
contains "and is named" "$out" "auto/chrome.json"

# Reopening a case whose failure is recorded, on the page and in its source.
fresh_card; card >/dev/null; approve "$KEY"; ran tier4 retry-after fail '[0, 1]'; ran tier4 docs-page pass '[0]'; result retry-after fail; card >/dev/null
jq '.[0].does = "Creates two TEST keys."' "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"
n=$(notes); out=$(card --reopen retry-after --dry-run)
check "a dry run reopens nothing" "$n [] fail" "$(notes) $(jq -c '.may_run' <<<"$out") $(jq -r '.results["retry-after"].verdict' "$C/auto/tier4.json")"
card --reopen retry-after >/dev/null
check "--reopen puts the words of now on the card" "Creates two TEST keys. null" "$(test_of '"\(.does) \(.result)"')"
check "the old run is set aside, and kept" 'null pass fail' \
  "$(jq -r '"\(.results["retry-after"]) \(.results["docs-page"].verdict)"' "$C/auto/tier4.json") $(jq -r '.reopened["retry-after"].runs[0].result.verdict' "$C/card.json")"
card >/dev/null; approve "$KEY"
check "approved again, it may run, though the page still says fail" '["retry-after"] null' "$(card | jq -c '.may_run') $(test_of .result)"
check "and it stays so until it has run" '["retry-after"] ["retry-after"]' "$(card | jq -c '.may_run, .reopened' | paste -sd' ' -)"
ran tier4b retry-after fail '[0, 1]'
check "a second failure is a run too" '[] failed []' "$(card | jq -c '.may_run' ) $(test_of .result) $(card | jq -c '.reopened')"
card --reopen retry-after >/dev/null; approve "$KEY"; ran tier4c retry-after pass '[0, 1]'
check "and so is a pass, before the page has it" '[] passed' "$(card | jq -c '.may_run') $(test_of .result)"
check "merge no longer counts the runs that were set aside" "pass []" "$(rt merge --dir "$C" | jq -r '"\(.results[] | select(.id == "retry-after") | .status) \(.warnings)"')"
result retry-after pass; card >/dev/null; result retry-after fail; card >/dev/null
check "once the new result is on the page, the page counts again" "failed" "$(test_of .result)"

# The smoke test runs against production, so it is on the card like any other.
smoke() { jq "$1" "$C/release.json" > "$C/x" && mv "$C/x" "$C/release.json"; }
line() { jq -c --arg k "$1" '[.release.tests[] | select(.title == $k) | [.does, .effects, .result]][0]' "$FAKE_CROW_DB"; }
PAID='A model request (smoke-gateway)'; READS='Read-only checks: Smoke test'
fresh_card
smoke '.smoke += [{id: "smoke-gateway", title: "A model request", steps: ["Send one."], expected: ["200", "It shows in usage."], does: "Sends one small model request: a cent at most.",
  checks: [{expect: 0, how: "api", needs: "cost"}, {expect: 1, how: "api", needs: "auth-read"}]}]'
out=$(card)
check "a smoke step that spends is a test of its own, with its words" '["Sends one small model request: a cent at most.",["spends"],null]' "$(line "$PAID")"
check "those that only read share a line" '["Only reads: Prod runs the tag (smoke-version)",[],null]' "$(line "$READS")"
check "both wait, and neither may run" '[] ["smoke-gateway","smoke-version"]' "$(jq -c '.may_run, ([.waits[].cases[] | select(startswith("smoke-"))] | sort)' <<<"$out" | paste -sd' ' -)"
approve "$READS"
check "the read-only approval frees only what reads" '["smoke-version"]' "$(card | jq -c '.may_run')"
approve "$PAID"
check "its own approval frees the paid one" '["smoke-gateway","smoke-version"]' "$(card | jq -c '.may_run | sort')"
ran smoke smoke-gateway fail '[0, 1]'
check "for one run, and its result reaches Crow" '["smoke-version"] "failed"' "$(card | jq -c '.may_run') $(line "$PAID" | jq -c '.[2]')"
check "a run of it can be opened again" '["smoke-gateway"]' "$(card --reopen smoke-gateway | jq -c '.reopened')"
# An older release.json says nothing about what its smoke test needs.
fresh_card; smoke 'del(.smoke[0].checks)'; out=$(card)
check "a smoke step that doesn't say what it needs isn't taken for a read" '["Nobody said what it does",["reaches_people","spends","writes"],null] ["smoke-version","globex-sso"]' \
  "$(line 'Prod runs the tag (smoke-version)') $(jq -c '.undescribed' <<<"$out")"
approve 'Prod runs the tag (smoke-version)'
check "and doesn't run, whatever was approved" '[]' "$(card | jq -c '.may_run')"
contains "check-cases says so" "$(rt check-cases --dir "$C" | jq -r '.warnings | join(" | ")')" "release.json smoke 1 (smoke-version): no checks"
smoke '.smoke[0].checks = [{expect: 3, how: "api", needs: "cost"}, {expect: 0, how: "ops", needs: "ops", query: "q", when: "deploy+1d", trend: "drops"}]'
errs=$(rt check-cases --dir "$C" | jq -r '.errors | join(" | ")')
contains "a bad check of the smoke test fails" "$errs" "release.json smoke 1 (smoke-version): check 1: expect must be"
contains "nor can it wait for a day" "$errs" "belongs in a case"
fresh_card; jq '.[0].does = ("x" * 1901)' "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"
jq '.[0].does = " \u200b\n"' "$C/cases/a-gateway.json" > "$C/x" && cp "$C/cases/a-gateway.json" "$C/x2" && mv "$C/x" "$C/cases/a-gateway.json"
contains "words that are blank are an error: Crow refuses them" "$(rt check-cases --dir "$C" | jq -r '.errors | join(" | ")')" "does is blank"
mv "$C/x2" "$C/cases/a-gateway.json"
contains "words too long to show whole are an error" "$(rt check-cases --dir "$C" | jq -r '.errors | join(" | ")')" "does is longer than 1900 characters"

# Cases that only read share a line. Its approval covers the cases in its words,
# and no case that came later, whatever the others did.
DOCS='Read-only checks: Docs'
add() { # add <id> [<title>]
  jq --arg i "$1" --arg t "${2:-Page $1}" '.cases += [.cases[] | select(.id == "docs-page") | .id = $i | .title = $t]' "$C/cases/b-customer.json" > "$C/x" && mv "$C/x" "$C/cases/b-customer.json"
}
where() { jq -c --arg i "$1" '[(.may_run | index([$i]) != null), ([.waits[] | select(.cases | index([$i]) != null) | .name])]'; }
fresh_card; add r2; card >/dev/null; approve "$DOCS"; ran t1 docs-page fail '[0]'; result docs-page fail; card >/dev/null; add r3
out=$(card)
check "a case added after a failure waits, on a line of its own" '[false,["Read-only checks: Docs, part 2"]]' "$(where r3 <<<"$out")"
check "the ones that were approved may still run" '["docs-page","r2"]' "$(jq -c '.may_run' <<<"$out")"
check "and the failure stays under the words it ran under" '["Only reads: Docs page (docs-page); Page r2 (r2)",[],"failed"]' "$(line "$DOCS")"
n=$(notes); card >/dev/null
check "asking again changes nothing" "$n" "$(notes)"
approve "$DOCS, part 2"
check "once approved, it may run" '[true,[]]' "$(card | where r3)"
add r4
check "one more waits, and takes no approval away" '[false,["Read-only checks: Docs, part 3"]] ["docs-page","r2","r3"]' "$(card | where r4) $(card | jq -c '.may_run')"
# The failure and the new case arrive together.
fresh_card; add r2; card >/dev/null; approve "$DOCS"; ran t1 docs-page fail '[0]'; result docs-page fail; add r3
check "also when Crow hears of both at once" '[false,["Read-only checks: Docs, part 2"]] "failed"' "$(card | where r3) $(line "$DOCS" | jq -c '.[2]')"
fresh_card; card >/dev/null; approve "$DOCS"; ran t1 docs-page pass '[0]'; result docs-page pass; card >/dev/null; add r3
check "and after a pass" '[false,["Read-only checks: Docs, part 2"]] ["docs-page"]' "$(card | where r3) $(card | jq -c '.may_run')"
fresh_card; card >/dev/null; approve "$DOCS"; add r3; card >/dev/null
check "and before anything ran" '[false,["Read-only checks: Docs, part 2"]] ["docs-page"]' "$(card | where r3) $(card | jq -c '.may_run')"
fresh_card; card >/dev/null; add r3; card >/dev/null
check "a line nobody approved just grows" '["Only reads: Docs page (docs-page); Page r3 (r3)",[],null]' "$(line "$DOCS")"
fresh_card; add r2; card >/dev/null; approve "$DOCS"; card >/dev/null
jq '(.cases[] | select(.id == "r2")).title = "Something else"' "$C/cases/b-customer.json" > "$C/x" && mv "$C/x" "$C/cases/b-customer.json"
check "a case with another title isn't the one that was approved" '[false,["Read-only checks: Docs, part 2"]]' "$(card | where r2)"
# Text put right after a run: the test stays the one that was approved.
retitle() { jq --arg t "$1" '.[0].title = $t' "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"; }
NEW='Retry-After on every 429 (retry-after)'
own() { jq -c '[.release.tests[] | select(.title | endswith("(retry-after)")) | [.title, .result, (.unapproved // false)]]' "$FAKE_CROW_DB"; }
fresh_card; card >/dev/null; approve "$KEY"; ran t1 retry-after pass '[0, 1]'; result retry-after pass; card >/dev/null
retitle "Retry-After on every 429"; n=$(notes); out=$(card)
check "another title after a run: the same test, approved" "$n [] $(jq -cn --arg k "$KEY" '[[$k, "passed", false]]')" "$(notes) $(jq -c '.ran_without_approval' <<<"$out") $(own)"
result retry-after fail; ran t2 retry-after fail '[0, 1]'; card >/dev/null
check "a result put right goes to it too" "$(jq -cn --arg k "$KEY" '[[$k, "failed", false]]')" "$(own)"
rm "$C/card.json"; out=$(card)
check "also when card.json is lost" "[] [] $(jq -cn --arg k "$KEY" '[[$k, "failed", false]]')" "$(jq -r '"\(.ran_without_approval) \(.may_run)"' <<<"$out") $(own)"
card --reopen retry-after >/dev/null
check "opened again, it has the title of now" "$(jq -cn --arg k "$NEW" '[[$k, null, false]]')" "$(own)"
approve "$NEW"
check "and waits for its own approval" '["retry-after"]' "$(card | jq -c '.may_run')"
fresh_card; card >/dev/null; approve "$KEY"; ran t1 retry-after pass '[0, 1]'; retitle "Retry-After on every 429"; out=$(card)
check "another title before Crow has heard of the run" "[] $(jq -cn --arg k "$KEY" '[[$k, "passed", false]]')" "$(jq -c '.ran_without_approval' <<<"$out") $(own)"
fresh_card; card >/dev/null; approve "$KEY"; ran t1 retry-after blocked '[]'; changed t1 retry-after true; card >/dev/null; retitle "Retry-After on every 429"
check "one that ran and has no verdict keeps it as well" '[] ["retry-after"]' "$(card | jq -r '"\(.may_run) \(.may_finish)"')"
card --reopen retry-after >/dev/null
check "opened again under a new title, the old approval is used up" "$(jq -cn --arg k "$NEW" '[[$k, null, false]]') 1 []" "$(own) $(grep -c "^release|note|.*|--name|Retry-After on 429s .*|--result|failed|" "$FAKE_CROW_DB.log") $(card | jq -c '.may_run')"
fresh_card; card >/dev/null; approve "$KEY"; retitle "Retry-After on every 429"; out=$(card)
check "another title before it ran needs its own approval" "[] $(jq -cn --arg k "$NEW" '[[$k, null, false]]')" "$(jq -c '.may_run' <<<"$out") $(own)"
fresh_card; card >/dev/null; approve "$KEY"; ran t1 retry-after pass '[0, 1]'; result retry-after pass; card >/dev/null
jq '.[0] |= (del(.does) | .checks[1].needs = "auth-read")' "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"; out=$(card)
check "it turns out to change nothing: its run is still the approved one" "[] [] [] $(jq -cn --arg k "$KEY" '[[$k, "passed", false]]')" "$(jq -r '"\(.ran_without_approval) \(.may_run) \(.undescribed - ["globex-sso"])"' <<<"$out") $(own)"
area() { jq --arg i "$1" --arg a "$2" '(.cases[] | select(.id == $i)).area = $a' "$C/cases/b-customer.json" > "$C/x" && mv "$C/x" "$C/cases/b-customer.json"; }
fresh_card; add r2; card >/dev/null; approve "$DOCS"; ran t1 docs-page pass '[0]'; result docs-page pass; card >/dev/null
area docs-page Guides; area r2 Guides; out=$(card)
check "another area after a run: it stays on its line, and what has not run moves" '[] [] ["r2"] "passed"' "$(jq -r '"\(.ran_without_approval) \(.may_run | map(select(. == "r2"))) \([.waits[] | select(.name == "Read-only checks: Guides") | .cases[]])"' <<<"$out") $(line "$DOCS" | jq -c '.[2]')"
fresh_card; add r2; card >/dev/null; approve "$DOCS"; ran t1 r2 fail '[0]'; result r2 fail; card >/dev/null
jq '(.cases[] | select(.id == "r2")) |= (.checks[0].needs = "prod-write" | .does = "Deletes a page.")' "$C/cases/b-customer.json" > "$C/x" && mv "$C/x" "$C/cases/b-customer.json"
check "a read that turns out to write is not covered by the read-only line" '[] ["Page r2 (r2)"]' "$(card | jq -r '"\(.may_run | map(select(. == "r2"))) \(.ran_without_approval)"')"
# A failure with no approval: what hasn't run still waits.
fresh_card; add r2; card >/dev/null; ran t1 docs-page fail '[0]'; result docs-page fail
check "a result with no approval frees nothing, and hides nothing" '[false,["Read-only checks: Docs, part 2"]] ["Read-only checks: Docs"]' "$(card | where r2) $(card | jq -c '.ran_without_approval')"
# Too many for one line: the words are never cut, so no case hides behind them.
fresh_card; for i in $(seq 10 39); do add "p$i" "A page with a long title, so that thirty of them do not fit on one line: number $i; and more"; done; card >/dev/null
check "a long list goes on as many lines as it takes, each case once" '2 31 true' \
  "$(jq -r '[.release.tests[] | select(.title | startswith("Read-only checks: Docs")) | .does] | "\(length) \([.[] | ltrimstr("Only reads: ") | split("; ")[]] | unique | length) \(all(length <= 1900))"' "$FAKE_CROW_DB")"
approve "$DOCS"; n=$(notes)
check "and one approval covers one of them" "true true" "$(card | jq -r '"\((.may_run | length) > 0 and (.may_run | length) < 31) \((.may_run | length) + ([.waits[] | select(.name | startswith("Read-only checks: Docs")) | .cases[]] | length) == 31)"')"

# Money and messages are real wherever a case runs, so they are never on a line
# that says it only touches this machine.
gateway() { jq "$1" "$C/cases/a-gateway.json" > "$C/x" && mv "$C/x" "$C/cases/a-gateway.json"; }
for route in '"local"; "cost"; "spends"' '"local"; "external"; "reaches_people"' '"human"; "external"; "reaches_people"' '"human"; "cost"; "spends"' '"human"; "prod-write"; "writes"'; do
  how=$(cut -d';' -f1 <<<"$route"); needs=$(cut -d';' -f2 <<<"$route"); effect=$(cut -d';' -f3 <<<"$route" | tr -d ' "')
  fresh_card; gateway '.[0].checks = [{expect: 0, how: "local", needs: "none"}, {expect: 1, how: '"$how"', needs: '"$needs"'}] | .[0].does = "Spends up to $50 and emails a customer."'
  out=$(card)
  check "$how with needs$needs is a test of its own, in its own words" '["Spends up to $50 and emails a customer.",["'"$effect"'"],null] true' "$(line "$KEY") $(jq -c --arg k "$KEY" 'any(.waits[]; .name == $k)' <<<"$out")"
done
approve "$KEY"; ran local retry-after pass '[0, 1]'
check "and for one run" '[]' "$(card | jq -c '.may_run')"
gateway '.[0].checks = [{expect: 0, how: "local", needs: "none"}, {expect: 1, how: "local", needs: "cost"}] | del(.[0].does)'
contains "check-cases asks for its does" "$(rt check-cases --dir "$C" | jq -r '.warnings | join(" | ")')" "(retry-after): changes something but has no does"
fresh_card; gateway '.[0].checks = [{expect: 0, how: "local", needs: "none"}, {expect: 1, how: "local", needs: "prod-write"}]'; card >/dev/null
check "a write to a local database stays on the shared line" 'true null' "$(line 'Checks on a local build' | jq -c '.[0] | contains("(retry-after)")') $(line "$KEY")"
fresh_card; gateway '.[0].checks[1].needs = "auth-read"'; card >/dev/null
check "a does is shown also when the checks only read" '["Creates one TEST key and deletes it.",[],null]' "$(line "$KEY")"
contains "and check-cases says that they don't fit" "$(rt check-cases --dir "$C" | jq -r '.warnings | join(" | ")')" "(retry-after): has a does, but its checks only read"

# A case somebody decided against doesn't run, also when it was approved before.
for verdict in skip superseded; do
  fresh_card; card >/dev/null; approve "$KEY"; card >/dev/null; result retry-after $verdict; out=$(card)
  check "$verdict on the page takes an approved test out of may_run" '[] [] ["retry-after"] "skipped"' "$(jq -c '.may_run, .may_finish, .skipped' <<<"$out" | paste -sd' ' -) $(line "$KEY" | jq -c '.[2]')"
  check "and out of what the browser harness reads" '[] ["retry-after"]' "$(jq -c '.may_run, .skipped' "$C/card.json" | paste -sd' ' -)"
  out=$(card --reopen retry-after); rc=$?
  contains "it isn't opened while the page says $verdict" "$rc $out" "2 "
  contains "and the reason is said" "$out" "the page says $verdict for retry-after"
  rm "$C/dbdump/results/retry-after.json"
  check "clearing the page alone frees nothing" '[] ["retry-after"]' "$(card | jq -c '.may_run, .skipped' | paste -sd' ' -)"
  out=$(card --reopen retry-after)
  check "opened again, it waits for a new approval" '[] [] true' "$(jq -c --arg k "$KEY" '.may_run, .skipped, any(.waits[]; .name == $k)' <<<"$out" | paste -sd' ' -)"
  approve "$KEY"
  check "and then it may run" '["retry-after"] []' "$(card | jq -c '.may_run, .skipped' | paste -sd' ' -)"
  result retry-after $verdict
  check "until it is set to $verdict once more" '[] ["retry-after"]' "$(card | jq -c '.may_run, .skipped' | paste -sd' ' -)"
done
fresh_card; card >/dev/null; approve "$KEY"; ran tier4 retry-after superseded '[]'
check "a source that says superseded counts before the page has it" '[] ["retry-after"]' "$(card | jq -c '.may_run, .skipped' | paste -sd' ' -)"
card --reopen retry-after >/dev/null; approve "$KEY"
check "and is set aside when the case is opened again" '["retry-after"] []' "$(card | jq -c '.may_run, .skipped' | paste -sd' ' -)"
fresh_card; result retry-after skip; out=$(card)
check "skipped before anyone approved it, it waits for nobody" 'false ["retry-after"]' "$(jq -c --arg k "$KEY" 'any(.waits[]; .name == $k), .skipped' <<<"$out" | paste -sd' ' -)"
# On a shared line only the one that was skipped is left out.
fresh_card; add r2; card >/dev/null; approve "$DOCS"; result r2 skip
check "one skipped case leaves the others of its line alone" '["docs-page"] ["r2"]' "$(card | jq -c '.may_run, .skipped' | paste -sd' ' -)"
rm -rf "$C/dbdump"
check "and stays out when the dump of the page is missing" '["docs-page"] ["r2"]' "$(card | jq -c '.may_run, .skipped' | paste -sd' ' -)"
result r2 pass
check "a result set since ends the skip" '["docs-page","r2"] []' "$(card | jq -c '.may_run, .skipped' | paste -sd' ' -)"
# Nor does it touch one whose id is only part of the skipped one, or the reverse.
may_and_off() { card "$@" | jq -c '(.may_run | sort), .skipped' | paste -sd' ' -; }
nested() { fresh_card; add keys-1; add keys-10; add v1:keys-1; card >/dev/null; approve "$DOCS"; } # three ids that hold each other
nested; check "ids that are part of each other all run" '["docs-page","keys-1","keys-10","v1:keys-1"] []' "$(may_and_off)"
result keys-10 skip
check "a skip on keys-10 leaves keys-1 to run" '["docs-page","keys-1","v1:keys-1"] ["keys-10"]' "$(may_and_off)"
result keys-10 pass
check "and nothing of it stays behind on keys-1" '["docs-page","keys-1","keys-10","v1:keys-1"] []' "$(may_and_off)"
nested; result v1:keys-1 superseded
check "the carried one superseded, the same check of this release still runs" '["docs-page","keys-1","keys-10"] ["v1:keys-1"]' "$(may_and_off)"
nested; result keys-1 skip
check "nor does the short id take the long ones along" '["docs-page","keys-10","v1:keys-1"] ["keys-1"]' "$(may_and_off)"

# A write that stopped halfway checked nothing, and is a run all the same.
state_of() { jq -c '[.may_run, .may_finish, .unclear]' <<<"$1"; }
for verdict in blocked open; do
  fresh_card; card >/dev/null; approve "$KEY"; ran tier4 retry-after $verdict '[]'; changed tier4 retry-after true; out=$(card)
  check "$verdict after it changed something: it doesn't run again" '[[],["retry-after"],[]] []' "$(state_of "$out") $(jq -c '.may_run' "$C/card.json")"
  [[ $verdict == open ]] || result retry-after blocked
  check "nor once the page has it" '[[],["retry-after"],[]]' "$(state_of "$(card)")"
  echo '{"prefix": "p", "date": "2026-12-27", "results": {}}' > "$C/auto/tier4.json"; ran tier4 retry-after blocked '[]'; changed tier4 retry-after false
  check "nor when a later result was written over it" '[]' "$(card | jq -c '.may_run')"
  card --reopen retry-after >/dev/null
  check "opened again, it waits for a new approval" '[] true' "$(card | jq -c --arg k "$KEY" '.may_run, any(.waits[]; .name == $k)' | paste -sd' ' -)"
  approve "$KEY"
  check "and then it may run once more" '["retry-after"]' "$(card | jq -c '.may_run')"
  fresh_card; card >/dev/null; approve "$KEY"; ran tier4 retry-after $verdict '[]'; changed tier4 retry-after false
  check "$verdict before it changed anything: it may still run" '[["retry-after"],[],[]]' "$(state_of "$(card)")"
  fresh_card; card >/dev/null; approve "$KEY"; ran tier4 retry-after $verdict '[]'; out=$(card)
  check "$verdict, and nobody said which: it counts as run" '[[],["retry-after"],["retry-after"]]' "$(state_of "$out")"
  contains "and merge asks" "$(mkdir -p "$C/dbdump/results"; rt merge --dir "$C" | jq -r '.warnings | join(" | ")')" "auto/tier4.json retry-after: this case changes something. Say changed"
  changed tier4 retry-after false
  check "until the result says so" '[["retry-after"],[],[]]' "$(state_of "$(card)")"
done
fresh_card; card >/dev/null; approve "$KEY"; result retry-after blocked
check "blocked on the page alone doesn't say either" '[[],["retry-after"],["retry-after"]]' "$(state_of "$(card)")"
ran tier4 retry-after blocked '[]'; changed tier4 retry-after '"no"'
contains "changed is true or false" "$(rt merge --dir "$C")" "changed must be true or false"
fresh_card; card >/dev/null; approve 'Read-only checks: Docs'; ran t docs-page blocked '[]'; result docs-page blocked
check "a case that only reads needs none of this" '[["docs-page"],[],[]] []' "$(state_of "$(card)") $(rt merge --dir "$C" | jq -c '.warnings')"

# Nothing runs before the release is out.
watch() { jq --argjson w "$1" '.release.watch = $w' "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"; card | jq -c '[.not_live, .may_run]'; }
fresh_card; card >/dev/null; approve "$KEY"
check "not before the tag" '["planned",[]]' "$(watch null)"
for s in tagged running failed_before_deploy deploy_failed cant_tell tagged_elsewhere publish_failed live_with_failed_check; do
  check "not while it is $s" '["'$s'",[]]' "$(watch '{"state": "'$s'", "since": "2026-12-26T10:00:00Z"}')"
done
for s in live published nothing_to_deploy; do check "once it is $s" '[null,["retry-after"]]' "$(watch '{"state": "'$s'"}')"; done
jq '.release.choices = [{kind: "test", at: "2026-12-26T11:00:00Z"}]' "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"
check "with a red check, once the operator went on" '[null,["retry-after"]]' "$(watch '{"state": "live_with_failed_check", "since": "2026-12-26T10:00:00Z"}')"
check "and not on a word from before it" '["live_with_failed_check",[]]' "$(watch '{"state": "live_with_failed_check", "since": "2026-12-26T12:00:00Z"}')"
check "Crow can't look, and nobody else did" '["cant_tell",[]]' "$(watch '{"state": "cant_tell", "reason": "no_live_check"}')"
smoke '.deploy_at = "2026-12-26T10:00:00Z"'
check "somebody looked" '[null,["retry-after"]]' "$(watch '{"state": "cant_tell", "reason": "no_live_check"}')"
check "but not when Crow could have" '["cant_tell",[]]' "$(watch '{"state": "cant_tell", "reason": "not_seen_live"}')"

# A shared staging or test org is not this machine.
for needs in staging test-org; do
  fresh_card; gateway '.[0].checks[1].needs = "'$needs'" | .[0].does = "Deletes 3 users on the shared one."'; card >/dev/null
  check "$needs over the API is a test of its own" '["Deletes 3 users on the shared one.",["writes"],null]' "$(line "$KEY")"
  gateway 'del(.[0].does)'
  contains "check-cases asks what it does" "$(rt check-cases --dir "$C" | jq -r '.warnings | join(" | ")')" "(retry-after): changes something but has no does"
  fresh_card; gateway '.[0].checks = [{expect: 0, how: "local", needs: "'$needs'"}, {expect: 1, how: "local", needs: "none"}] | del(.[0].does)'; card >/dev/null
  check "and on the local build it shares that line" 'true null' "$(line 'Checks on a local build' | jq -c '.[0] | contains("(retry-after)")') $(line "$KEY")"
done

# What is in the release is what Crow's record says, not a list from last week.
fresh_card; record 51 52 53 54 55 56
out=$(card); rc=$?
check "a PR with neither a case nor a reason stops it" "1 coverage [56] 0" "$rc $(jq -r '"\(.step) \(.missing)"' <<<"$out") $(notes)"
rm -f "$C/prs/list.txt"
check "with no list of PRs too" "1 [56]" "$(card >"$C/out"; echo "$? $(jq -c '.missing' "$C/out")")"
check "and on the page" "[56]" "$(rt page-data --dir "$C" | jq -c '.missing')"
echo '{"planned": true, "id": "acme/api@v2.4.0"}' > "$C/record.json"
check "a record that doesn't say what is in the release is an error" "2 coverage" "$(card >"$C/out"; echo "$? $(jq -r '.step' "$C/out")")"
fresh_card; echo '{"planned": false}' > "$C/record.json"
out=$(card); rc=$?
contains "a release Crow doesn't know has no card" "$rc $out" "2 "
contains "and says where the approval goes then" "$out" "A release Crow doesn't know"
FAKE_CROW_DOWN=1; export FAKE_CROW_DOWN; fresh_card; out=$(card); rc=$?; unset FAKE_CROW_DOWN
check "crow not answering exits 2" "2 card" "$rc $(jq -r '.step' <<<"$out")"
unset CROW_BIN FAKE_CROW_DB

echo "== tally =="
# Every way a result doc arrives: the agent's (status_by agent, or an older
# page's "(auto)"/"(Chrome)" at), the operator's (status_by a user id or
# viewer, or an older page's plain date), a bad status, a doc for no case,
# and a file that is not JSON.
DUMP="$RUN/dbdump/results"
mkdir -p "$DUMP"
echo '{"id":"smoke-version","status":"pass","note":"Ok.","at":"12/1/2026, 9:30:00 AM"}' > "$DUMP/smoke-version.json"
echo '{"id":"retry-after","status":"pass","note":"Auto-checked 2026-12-02: header set.","at":"2026-12-02","status_by":"agent"}' > "$DUMP/retry-after.json"
echo '{"id":"staff-sessions","status":"fail","note":"Signed out after 1 h.","at":"2026-12-02T10:00:00Z","status_by":"user_abc"}' > "$DUMP/staff-sessions.json"
# shellcheck disable=SC2028  # the \n is a JSON escape, written as is
echo '{"data":{"id":"globex-invoice","status":"","note":"Runs (12/2/2026, API/CLI): CSV ok.\n\nStill manual: open the CSV in Excel.","at":"12/2/2026 (auto)"}}' > "$DUMP/globex-invoice.json"
echo '{"id":"globex-sso","status":"blocked","note":"Needs a test org.","at":"12/2/2026 (Chrome)"}' > "$DUMP/globex-sso.json"
echo '{"id":"docs-page","status":"PASS","note":"","at":"x"}' > "$DUMP/docs-page.json"
echo '{"id":"old-case","status":"pass"}' > "$DUMP/old-case.json"
printf 'not json' > "$DUMP/broken.json"

out=$(rt tally --dir "$RUN"); rc=$?
check "tally exits 0" "0" "$rc"
check "counts by status" '{"pass":2,"fail":1,"blocked":1,"skip":0,"superseded":0,"open":2}' "$(jq -c '.counts' <<<"$out")"
check "the one-line tally" "6 cases: 2 pass, 1 fail, 1 blocked, 2 open" "$(jq -r '.line' <<<"$out")"
check "operator-set statuses: a user id, and an older page's plain date" '["smoke-version","staff-sessions"]' "$(jq -c '[.operator_set[].id]' <<<"$out")"
check "open cases carry their Still manual text" "Still manual: open the CSV in Excel." "$(jq -r '.open[] | select(.id == "globex-invoice") | .still' <<<"$out")"
check "a bad status counts as open and is reported" '[{"id":"docs-page","status":"PASS"}]' "$(jq -c '[.bad[] | {id, status}]' <<<"$out")"
check "reports docs that match no case" '["broken","old-case"]' "$(jq -c '.unknown_docs' <<<"$out")"
check "reports unreadable docs" '["broken"]' "$(jq -c '.unreadable' <<<"$out")"
check "by area, in page order, customer sections included" '["Smoke test:pass","Gateway:pass","Gateway:fail","Docs:open","Globex: billing:open","Globex: SSO:blocked"]' \
  "$(jq -c '[.by_area[] | . as $a | ("pass","fail","blocked","open") as $k | select($a[$k] > 0) | "\($a.area):\($k)"]' <<<"$out")"

# The inline `ArtifactData list` output: one {id, data, version} per line.
jq -c '{id: "retry-after", data: ., version: 3}' "$DUMP/retry-after.json" > "$TMP/list.jsonl"
echo '{"id":"staff-sessions","data":{"status":"skip","status_by":"agent"},"version":1}' >> "$TMP/list.jsonl"
out=$(rt tally --dir "$RUN" --data "$TMP/list.jsonl"); rc=$?
check "reads the inline list output" "0 6 cases: 1 pass, 1 skip, 4 open" "$rc $(jq -r '.line' <<<"$out")"
echo '{"retry-after": {"status": "fail", "status_by": "user_x"}}' > "$TMP/map.json"
out=$(rt tally --dir "$RUN" --data "$TMP/map.json"); rc=$?
check "reads an {id: doc} map" "0 retry-after" "$rc $(jq -r '.operator_set[0].id' <<<"$out")"
out=$(rt tally --dir "$RUN" --data "$TMP/nothing-here"); rc=$?
check "a missing dump exits 2" "2" "$rc"
d=$(mutate a-gateway.json '.[0].checks[0].how = "nope"')
out=$(rt tally --dir "$d"); rc=$?
check "invalid cases stop the tally" "2" "$rc"

echo "== superseded =="
# A later decision can make a case moot: superseded, with the reason in the note.
d=$(mutate a-gateway.json '.')
echo '{"id":"docs-page","status":"superseded","note":"Moot: self-serve trials were turned on (#5961).","at":"2026-12-12 (auto)","status_by":"agent"}' > "$d/dbdump/results/docs-page.json"
out=$(rt tally --dir "$d"); rc=$?
check "superseded counts in the tally" "0 6 cases: 2 pass, 1 fail, 1 blocked, 1 superseded, 1 open" "$rc $(jq -r '.line' <<<"$out")"
check "superseded lists its reason" "docs-page Moot: self-serve trials were turned on (#5961)." "$(jq -r '.superseded[0] | "\(.id) \(.why)"' <<<"$out")"
check "a superseded doc with a reason is not bad" '[]' "$(jq -c '[.bad[] | select(.id == "docs-page")]' <<<"$out")"
check "by area counts superseded" '1' "$(jq -c '.by_area[] | select(.area == "Docs") | .superseded' <<<"$out")"
echo '{"id":"docs-page","status":"superseded","note":" ","status_by":"agent"}' > "$d/dbdump/results/docs-page.json"
out=$(rt tally --dir "$d")
contains "superseded without a reason is reported" "$(jq -r '.bad[] | select(.id == "docs-page") | .problem' <<<"$out")" "superseded needs a reason"
contains "the page offers a Superseded button" "$(grep 'const STATUSES' "$SCRIPT_DIR/page.html")" '"superseded"'
d=$(mutate a-gateway.json '.[0].carried = {"from": "v2.3.0", "status": "done"}')
out=$(rt check-cases --dir "$d"); rc=$?
check "carried.status outside the vocabulary fails check-cases" "1" "$rc"
contains "names the carried vocabulary" "$(jq -r '.errors | join(" | ")' <<<"$out")" "carried.status must be one of pass, fail, blocked, skip, superseded, open"
d=$(mutate a-gateway.json '.[0].carried = {"from": "v2.3.0", "status": "superseded", "note": "x"}')
out=$(rt check-cases --dir "$d"); rc=$?
check "a well-formed carried passes check-cases" "0" "$rc"
d=$(mutate a-gateway.json '.[0].carried = "v2.3.0"')
out=$(rt check-cases --dir "$d"); rc=$?
check "carried must be an object" "1" "$rc"

echo "== merge (agent result sources) =="
# Two sources (tier12, tier3) over a fresh dump: the operator failed
# staff-sessions on the page, and an earlier agent note sits on globex-sso.
M=$(mutate a-gateway.json '.')
rm -rf "$M/dbdump"; mkdir -p "$M/dbdump/results" "$M/auto"
echo '{"id":"staff-sessions","status":"fail","note":"Signed out after 1 h.","at":"2026-12-02T10:00:00Z","status_by":"user_abc"}' > "$M/dbdump/results/staff-sessions.json"
echo '{"id":"globex-sso","status":"","note":"Auto-checked 2026-12-01: IdP page loads.","at":"2026-12-01 (auto)","status_by":"agent"}' > "$M/dbdump/results/globex-sso.json"
cat > "$M/auto/tier12.json" <<'JSON'
{"prefix": "Auto-checked 2026-12-15:", "date": "2026-12-15", "results": {
  "retry-after": {"verdict": "pass", "covered": [0], "evidence": ["Retry-After: 30 on a 429."]},
  "smoke-version": {"verdict": "pass", "covered": [0], "evidence": ["/version says v2.4.0."]}}}
JSON
cat > "$M/auto/tier3.json" <<'JSON'
{"prefix": "Runs (2026-12-16, API/CLI):", "date": "2026-12-16", "results": {
  "retry-after": {"verdict": "open", "covered": [1], "evidence": ["Body unchanged."], "waiting_on": "agent", "next": "check the header"},
  "staff-sessions": {"verdict": "pass", "covered": [0], "evidence": ["Session lasts 12 h."]},
  "globex-sso": {"verdict": "blocked", "covered": [], "evidence": ["Needs a SAML IdP."], "waiting_on": "access", "next": "the operator signs in to the IdP staging tenant"},
  "globex-invoice": {"verdict": "open", "covered": [], "evidence": [], "still_manual": "open the CSV in Excel.", "waiting_on": "operator", "next": "open the export in Excel and say if the columns line up"}}}
JSON
# apply <run> <merge output>: write each batch entry into the dump, as the db would.
apply() {
  local w id f
  while IFS= read -r w; do
    id=$(jq -r '.doc_id' <<<"$w"); f="$1/dbdump/results/$id.json"
    [[ -f "$f" ]] || echo '{}' > "$f"
    jq --argjson w "$w" '. + $w.data' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  done < <(jq -c '.batches[][]' <<<"$2")
}
out=$(rt merge --dir "$M"); rc=$?
check "merge exits 0" "0" "$rc"
check "prints merged counts per source" '{"tier12":2,"tier3":4}' "$(jq -cS '.merged' <<<"$out")"
check "folds both sources into one result per case" "5 5" "$(jq -r '.cases' <<<"$out") $(jq -r '[.batches[][]] | length' <<<"$out")"
w() { jq -c --arg id "$1" '[.batches[][] | select(.doc_id == $id)][0]' <<<"$out"; }
check "pass once the sources cover every expected result between them" '"set" "pass" "agent"' "$(w retry-after | jq -c '.op, .data.status, .data.status_by' | tr '\n' ' ' | sed 's/ $//')"
check "each source's paragraph, with its own prefix, in date order" \
  "Auto-checked 2026-12-15: Retry-After: 30 on a 429.

Runs (2026-12-16, API/CLI): Body unchanged." "$(w retry-after | jq -r '.data.note')"
check "an operator status is kept: only the note grows, at untouched" '{"note":"Signed out after 1 h.\n\nRuns (2026-12-16, API/CLI): Session lasts 12 h."}' "$(w staff-sessions | jq -c '.data')"
check "and listed as kept and as a disagreement" '[{"id":"staff-sessions","status":"fail","agents":"pass"}] [{"id":"staff-sessions","operator":"fail","agents":"pass"}]' "$(jq -c '.kept' <<<"$out") $(jq -c '.disagree' <<<"$out")"
check "blocked carries waiting_on and next, and keeps the earlier note" \
  '{"status":"blocked","waiting_on":"access","next":"the operator signs in to the IdP staging tenant","note":"Auto-checked 2026-12-01: IdP page loads.\n\nRuns (2026-12-16, API/CLI): Needs a SAML IdP."}' \
  "$(w globex-sso | jq -c '.data | {status, waiting_on, next, note}')"
check "open carries waiting_on, next and the Still manual line" \
  '{"status":"","waiting_on":"operator","note":"Runs (2026-12-16, API/CLI): Still manual: open the CSV in Excel."}' \
  "$(w globex-invoice | jq -c '.data | {status, waiting_on, note}')"
check "an out_dir dump has no versions: updates need pins" '["globex-sso","staff-sessions"]' "$(jq -c '.pins_needed' <<<"$out")"
check "writes the full result to RUN/merge.json" "ok" "$(jq -r '.status' "$M/merge.json")"
# The inline list output carries versions: updates are pinned with if_version.
for f in "$M"/dbdump/results/*.json; do jq -c --arg id "$(basename "$f" .json)" '{id: $id, data: ., version: 7}' "$f"; done > "$TMP/merge-list.jsonl"
out2=$(rt merge --dir "$M" --data "$TMP/merge-list.jsonl")
check "a dump with versions pins every update" '[7,7] []' "$(jq -c '[.batches[][] | select(.op == "update") | .if_version]' <<<"$out2") $(jq -c '.pins_needed' <<<"$out2")"
apply "$M" "$out"
out=$(rt merge --dir "$M"); rc=$?
check "a rerun after the writes changes nothing (notes are appended once)" "0 0" "$rc $(jq -r '.changed' <<<"$out")"

echo "== tally by waiting_on =="
out=$(rt tally --dir "$M"); rc=$?
check "tally exits 0" "0" "$rc"
check "groups open and blocked cases by who they wait on" \
  '{"access":["globex-sso"],"agent":["docs-page"],"operator":["globex-invoice"],"time":[],"unknown":[]}' \
  "$(jq -cS '.waiting | map_values(map(.id))' <<<"$out")"
check "each with its next step (a case with no result yet: not run yet)" \
  'the operator signs in to the IdP staging tenant|not run yet' "$(jq -r '[.waiting.access[0].next, .waiting.agent[0].next] | join("|")' <<<"$out")"
check "the waiting line" "Waiting on: operator 1, agent 1, access 1" "$(jq -r '.waiting_line' <<<"$out")"
check "open entries say who they wait on" '{"id":"globex-invoice","waiting_on":"operator"}' "$(jq -c '.open[] | select(.id == "globex-invoice") | {id, waiting_on}' <<<"$out")"
lacks "tally prints no per-case rows" "$out" '"rows"'
jq '.waiting_on = "someone"' "$M/dbdump/results/globex-sso.json" > "$TMP/x.json" && mv "$TMP/x.json" "$M/dbdump/results/globex-sso.json"
jq 'del(.waiting_on, .next)' "$M/dbdump/results/globex-invoice.json" > "$TMP/x.json" && mv "$TMP/x.json" "$M/dbdump/results/globex-invoice.json"
out=$(rt tally --dir "$M")
check "a doc that doesn't say, or says something else, is grouped as unknown" '["globex-invoice","globex-sso"]' "$(jq -c '[.waiting.unknown[].id] | sort' <<<"$out")"
check "a bad waiting_on is reported" '[{"id":"globex-sso","problem":"waiting_on \"someone\" must be one of operator, agent, access or time"}]' "$(jq -c '[.bad[] | {id, problem}]' <<<"$out")"
check "unknown falls back to the Still manual text" "Still manual: open the CSV in Excel." "$(jq -r '.waiting.unknown[] | select(.id == "globex-invoice") | .next' <<<"$out")"

echo "== merge errors and rules =="
# mm → a copy of $M with an empty dump, to vary its sources in.
mm() {
  local d
  d=$(mktemp -d "$TMP/mm.XXXXXX")
  cp -R "$M/." "$d/"
  rm -rf "$d/dbdump/results"; mkdir -p "$d/dbdump/results"
  printf '%s' "$d"
}
d=$(mm); echo '{"retry-after": {"verdict": "pass"}}' > "$d/auto/tier4.json"
out=$(rt merge --dir "$d"); rc=$?
check "a source with an unknown shape exits 1" "1" "$rc"
contains "and names the file" "$(jq -r '.errors | join(" | ")' <<<"$out")" 'auto/tier4.json: must be {"prefix", "date", "results"'
check "prints no writes when any source is wrong" "null" "$(jq -c '.batches' <<<"$out")"
check "the counts still show which source contributed 0" '{"tier12":2,"tier3":4,"tier4":0}' "$(jq -cS '.merged' <<<"$out")"
d=$(mm); printf '{"prefix": ' > "$d/auto/local2.json"
out=$(rt merge --dir "$d"); rc=$?
check "an unreadable source is an error, never dropped" "1 auto/local2.json: not valid JSON" "$rc $(jq -r '.errors[0]' <<<"$out")"
d=$(mm); jq '.results["v0.5.26:ghost"] = {"verdict": "pass", "covered": [0], "evidence": ["x"]}' "$M/auto/tier3.json" > "$d/auto/tier3.json"
out=$(rt merge --dir "$d"); rc=$?
check "a case id that isn't on the page is an error" "1" "$rc"
contains "and names it" "$(jq -r '.errors | join(" | ")' <<<"$out")" 'auto/tier3.json: "v0.5.26:ghost" is not a case id on this page'
d=$(mm); jq '.results["docs-page"] = {"verdict": "open", "covered": [2], "evidence": []} | .results["retry-after"].verdict = "done" | .date = "Dec 16"' "$M/auto/tier3.json" > "$d/auto/tier3.json"
out=$(rt merge --dir "$d"); rc=$?
errs=$(jq -r '.errors | join(" | ")' <<<"$out")
check "bad entries exit 1" "1" "$rc"
contains "open needs waiting_on and next" "$errs" "auto/tier3.json docs-page: open needs waiting_on (operator, agent, access, time) and next"
contains "covered must index the expected results" "$errs" "docs-page: covered must list 0-based indexes of the case's expected results (0 to 0)"
contains "a verdict outside the vocabulary" "$errs" "retry-after: verdict must be one of pass, fail, blocked, skip, superseded, open"
contains "the date is checked" "$errs" "auto/tier3.json: date is required, as YYYY-MM-DD"
d=$(mm); rm -f "$d"/auto/*.json
out=$(rt merge --dir "$d"); rc=$?
check "no sources at all exits 1" "1" "$rc"
contains "and says where they go" "$(jq -r '.errors[0]' <<<"$out")" "no agent result sources"
d=$(mm); echo '{"prefix": "UI (2026-12-17, Chrome):", "date": "2026-12-17", "results": {}}' > "$d/auto/chrome.json"
out=$(rt merge --dir "$d"); rc=$?
check "a source contributing 0 is a warning" "0 auto/chrome.json contributed 0 results" "$rc $(jq -r '.warnings[0]' <<<"$out")"
# A fail with an expected result left uncovered stays open, waiting on the agent.
d=$(mm); jq '.results["retry-after"] = {"verdict": "fail", "covered": [0], "evidence": ["No Retry-After on a 429."]}' "$M/auto/tier3.json" > "$d/auto/tier3.json"
rm -f "$d/auto/tier12.json"
out=$(rt merge --dir "$d"); rc=$?
check "fail needs every expected result covered: held open" '0 {"id":"retry-after","verdict":"fail","uncovered":"expected[1]"}' "$rc $(jq -c '.downgraded[0]' <<<"$out")"
check "and waits on the agent to cover the rest" '{"status":"","waiting_on":"agent","next":"cover expected[1]"}' \
  "$(jq -c '.batches[][] | select(.doc_id == "retry-after") | .data | {status, waiting_on, next}' <<<"$out")"
# A merged open never clears a status already recorded by an agent.
d=$(mm); echo '{"id":"docs-page","status":"pass","note":"UI (2026-12-14, Chrome): renders.","status_by":"agent:chrome"}' > "$d/dbdump/results/docs-page.json"
jq '.results["docs-page"] = {"verdict": "open", "covered": [], "evidence": ["Phone width not checked."], "waiting_on": "agent", "next": "phone width"}' "$M/auto/tier3.json" > "$d/auto/tier3.json"
out=$(rt merge --dir "$d")
check "a merged open never clears a recorded status" '{"note":"UI (2026-12-14, Chrome): renders.\n\nRuns (2026-12-16, API/CLI): Phone width not checked.","at":"2026-12-16 (auto)"}' \
  "$(jq -c '.batches[][] | select(.doc_id == "docs-page") | .data' <<<"$out")"
# A superseded verdict wins over a partial pass and clears waiting_on.
d=$(mm); echo '{"id":"globex-sso","status":"blocked","note":"x","status_by":"agent","waiting_on":"access","next":"sign in"}' > "$d/dbdump/results/globex-sso.json"
jq '.results["globex-sso"] = {"verdict": "superseded", "evidence": ["Moot: SAML was dropped (#77)."]}' "$M/auto/tier3.json" > "$d/auto/tier3.json"
out=$(rt merge --dir "$d")
check "a final status clears waiting_on and next" '{"status":"superseded","waiting_on":"","next":""}' \
  "$(jq -c '.batches[][] | select(.doc_id == "globex-sso") | .data | {status, waiting_on, next}' <<<"$out")"
out=$(rt merge --dir "$TMP/empty"); rc=$?
check "merge without a db dump exits 2" "2" "$rc"

echo "== mirror =="
out=$(rt mirror --dir "$M"); rc=$?
check "mirror exits 0 and writes RUN/mirror.html" "0 $M/mirror.html" "$rc $(jq -r '.out' <<<"$out")"
page=$(cat "$M/mirror.html")
contains "the mirror has the tally line" "$page" "6 cases: 2 pass, 1 fail, 1 blocked, 2 open"
contains "and the waiting-on groups" "$page" "<h3>The agent (1)</h3><ul><li><b>docs-page</b> Docs page <span class=\"next\">→ not run yet</span>"
contains "unknown ones stand out" "$page" "<h3>Not said: these notes need a waiting_on (2)</h3>"
contains "escapes case text" "$page" "Retry-After on 429s &lt;/script&gt;&lt;!-- x"
lacks "carries no script" "$page" "<script"
jq '.title = "Acme {{ org.name }}" | .plan_url = "https://claude.ai/x"' "$M/release.json" > "$TMP/x.json" && mv "$TMP/x.json" "$M/release.json"
rt mirror --dir "$M" >/dev/null
page=$(cat "$M/mirror.html")
lacks "escapes braces, so no template tag survives" "$page" "{{"
contains "links the checklist page" "$page" 'href="https://claude.ai/x"'
jq 'del(.plan_url)' "$M/release.json" > "$TMP/x.json" && mv "$TMP/x.json" "$M/release.json"; echo 'https://claude.ai/y' > "$M/artifact-url"
rt mirror --dir "$M" >/dev/null
contains "or the page in artifact-url" "$(cat "$M/mirror.html")" 'href="https://claude.ai/y"'
out=$(rt mirror --dir "$M" --out "$TMP/mirror2.html"); rc=$?
check "--out writes elsewhere" "0 yes" "$rc $([[ -s "$TMP/mirror2.html" ]] && echo yes)"

echo "== gaps =="
# The previous pass ($P, v2.4.0): retry-after passed, staff-sessions failed,
# globex-invoice and docs-page open, globex-sso blocked on a test org and ops.
P=$(mutate b-customer.json '.cases[1].checks = [{"expect": 0, "how": "env", "needs": "test-org"}, {"expect": 1, "how": "human", "needs": "ops"}]')
G="$TMP/gaps-run"
at() { mkdir -p "$1"; jq -n --arg v "$2" '{repo: "acme/api", version: $v}' > "$1/record.json"; } # at <run> <version>
at "$G" v2.5.0
out=$(rt gaps --dir "$G" --from "$P" --have local); rc=$?
check "gaps exits 0" "0" "$rc"
check "carries open, blocked and failed cases, not passes" '4' "$(jq -c '.carried' <<<"$out")"
check "open, prefixed with the previous tag" '["v2.4.0:globex-invoice","v2.4.0:docs-page"]' "$(jq -c '.open' <<<"$out")"
check "blocked" '["v2.4.0:globex-sso"]' "$(jq -c '.blocked' <<<"$out")"
check "the old fail, not checked yet" '[{"id":"v2.4.0:staff-sessions","result":"not checked"}]' "$(jq -c '[.fails[] | {id, result}]' <<<"$out")"
check "test-org rerouted to the local stack" '1' "$(jq -c '.rerouted_local' <<<"$out")"
check "still blocked on what --have lacks" '[{"id":"v2.4.0:staff-sessions","needs":["member"]},{"id":"v2.4.0:globex-sso","needs":["ops"]}]' "$(jq -c '.still_blocked' <<<"$out")"
check "the rerouted check is how local" 'local' "$(jq -r '.[] | select(.id == "v2.4.0:globex-sso") | .checks[0].how' "$G/cases/carry-over.json")"
check "a fail is titled as a re-check" 'Re-check v2.4.0 fail: Staff sessions' "$(jq -r '.[] | select(.id == "v2.4.0:staff-sessions") | .title' "$G/cases/carry-over.json")"
contains "the previous note rides along" "$(jq -r '.[] | select(.id == "v2.4.0:globex-invoice") | .notes' "$G/cases/carry-over.json")" "Carried from v2.4.0 (open): Still manual: open the CSV in Excel."
out=$(rt check-cases --dir "$G"); rc=$?
check "the carry-over passes check-cases" "0" "$rc"
mkdir -p "$G/dbdump/results"
echo '{"id":"v2.4.0:staff-sessions","status":"pass","note":"Runs (2026-12-12, API/CLI): fixed.","status_by":"agent"}' > "$G/dbdump/results/v2.4.0:staff-sessions.json"
echo '{"id":"v2.4.0:globex-sso","status":"pass","note":"Local v2.5.0 (DEV_AUTH; not prod): ok.","status_by":"agent"}' > "$G/dbdump/results/v2.4.0:globex-sso.json"
cp "$G/cases/carry-over.json" "$TMP/carry-before.json"
out=$(rt gaps --dir "$G" --from "$P" --report); rc=$?
check "--report reads this run's results: the fail is fixed and verified" "0 fixed and verified false" "$rc $(jq -r '.fails[0].result' <<<"$out") $(jq -r '.written' <<<"$out")"
check "--report leaves the carried cases alone" "" "$(diff "$TMP/carry-before.json" "$G/cases/carry-over.json")"
out=$(rt gaps --dir "$G" --from "$P" --have local); rc=$?
check "a rerun with nothing edited is fine" "0 " "$rc $(diff "$TMP/carry-before.json" "$G/cases/carry-over.json")"
jq '.[0].does = "Creates one key." | . + [{id: "by-hand", title: "Mine", checks: []}, {id: "v2.3.0:old", title: "Older", carried: {from: "v2.3.0"}}]' "$TMP/carry-before.json" > "$G/cases/carry-over.json"
cp "$G/cases/carry-over.json" "$TMP/carry-edited.json"
out=$(rt gaps --dir "$G" --from "$P" --have local); rc=$?
check "a rerun never writes over an edited case" "2 true " "$rc $(jq -r '[.. | strings | select(contains("--refresh"))] | length > 0' <<<"$out") $(diff "$TMP/carry-edited.json" "$G/cases/carry-over.json")"
out=$(rt gaps --dir "$G" --from "$P" --have local --refresh); rc=$?
check "--refresh writes them again, and keeps the cases that are not of that release" '0 null ["by-hand","v2.3.0:old"] 6' "$rc $(jq -r '[.[] | select(.id == "v2.4.0:staff-sessions")][0].does' "$G/cases/carry-over.json") $(jq -c '[.[] | .id | select(. == "by-hand" or . == "v2.3.0:old")]' "$G/cases/carry-over.json") $(jq 'length' "$G/cases/carry-over.json")"
echo '[{' > "$G/cases/carry-over.json"
out=$(rt gaps --dir "$G" --from "$P" --have local --refresh); rc=$?
check "a broken file is not written over either" "2 [{" "$rc $(cat "$G/cases/carry-over.json")"
cp "$TMP/carry-before.json" "$G/cases/carry-over.json"
out=$(rt gaps --dir "$G" --from "$P" --have local,ops,member --refresh); rc=$?
check "a rerun writes again" "0 true" "$rc $(jq -r '.written' <<<"$out")"
check "nothing still blocked with local, ops and member" '[]' "$(jq -c '.still_blocked' <<<"$out")"
out=$(rt tally --dir "$G"); rc=$?
check "the gaps run tallies" "0 4 cases: 2 pass, 2 open" "$rc $(jq -r '.line' <<<"$out")"
# A carry-over of a carry-over carries the bare ids, not v2.5.0:v2.4.0:…
G2="$TMP/gaps-run-2"; at "$G2" v2.6.0; echo '{"tag": "v2.5.0"}' > "$G/release.json"
out=$(rt gaps --dir "$G2" --from "$G"); rc=$?
check "a second carry-over re-prefixes the bare id" '0 ["v2.5.0:globex-invoice","v2.5.0:docs-page"]' "$rc $(jq -c '.open' <<<"$out")"
# A finding whose fix keeps failing: v3.0.0 has it twice, carried and from fixes.
fixcase() { jq -n --arg id "$1" --arg from "${2:-}" '{id: $id, area: "Fixes", title: "Finding 12", prs: [], what_changed: "x", where: "x", steps: ["x"], expected: ["x"],
  checks: [{expect: 0, how: "api", needs: "auth-read"}]} + (if $from == "" then {} else {carried: {from: $from, status: "fail", note: ""}} end)'; } # fixcase <id> [<carried from>]
release_with() { # release_with <dir> <version> <case>…: every case failed
  local d="$1" v="$2"; shift 2
  at "$d" "$v"; mkdir -p "$d/cases" "$d/dbdump/results"
  jq -n --arg v "$v" '{repo: "acme/api", tag: $v}' > "$d/release.json"
  printf '%s\n' "$@" | jq -s . > "$d/cases/all.json"
  jq -c '[.[] | {id, status: "fail", note: "still", status_by: "agent"}]' "$d/cases/all.json" > "$d/dump.json"
}
F3="$TMP/twice-3"; F4="$TMP/twice-4"; F5="$TMP/twice-5"
release_with "$F3" v3.0.0 "$(fixcase v2.0.0:fix:acme:api:12 v2.0.0)" "$(fixcase fix:acme:api:12)" "$(fixcase v2.0.0:keys v2.0.0)"
at "$F4" v4.0.0
out=$(rt gaps --dir "$F4" --from "$F3" --data "$F3/dump.json"); rc=$?
check "a carried case next to one with the same bare id keeps an id of its own" '0 ["v3.0.0:v2.0.0:fix:acme:api:12","v3.0.0:fix:acme:api:12","v3.0.0:keys"]' "$rc $(jq -c '[.fails[].id]' <<<"$out")"
out=$(rt check-cases --dir "$F4"); rc=$?
check "and the cases pass check-cases" "0 3" "$rc $(jq -r '.cases' <<<"$out")"
mkdir -p "$F4/dbdump/results"
echo '{"status": "pass", "note": "fixed", "status_by": "agent"}' > "$F4/dbdump/results/v3.0.0:fix:acme:api:12.json"
out=$(rt gaps --dir "$F4" --from "$F3" --data "$F3/dump.json" --report); rc=$?
check "--report gives each its own result" '0 ["not checked","fixed and verified","not checked"]' "$rc $(jq -c '[.fails[].result]' <<<"$out")"
jq -c 'map(if .id == "fix:acme:api:12" then .status = "pass" else . end)' "$F3/dump.json" > "$F3/dump-2.json"
out=$(rt gaps --dir "$F4" --from "$F3" --data "$F3/dump-2.json" --report); rc=$?
check "an id stays the same when the other case has passed" '0 ["v3.0.0:v2.0.0:fix:acme:api:12","v3.0.0:keys"]' "$rc $(jq -c '[.fails[].id]' <<<"$out")"
# The next release: both again, and a third from fixes.
release_with "$F4" v4.0.0 "$(fixcase v3.0.0:v2.0.0:fix:acme:api:12 v3.0.0)" "$(fixcase v3.0.0:fix:acme:api:12 v3.0.0)" "$(fixcase fix:acme:api:12)" "$(fixcase v2.0.0:fix:acme:api:12)"
rm -f "$F4/cases/carry-over.json"; at "$F5" v5.0.0
out=$(rt gaps --dir "$F5" --from "$F4" --data "$F4/dump.json"); rc=$?
check "four of them, two with an older version in the way, are still four ids" "0 4 4 0" "$rc $(jq -r '[.fails[].id] | "\(length) \(unique | length)"' <<<"$out") $(rt check-cases --dir "$F5" >/dev/null; echo $?)"
# The id rule holds for a long id and for a tag with a slash too.
LONG=$(printf 'x%.0s' {1..199})
release_with "$F4" api/v4.0.0 "$(fixcase "${LONG}a")" "$(fixcase "${LONG}b")"
rm -f "$F5/cases/carry-over.json"
out=$(rt gaps --dir "$F5" --from "$F4" --data "$F4/dump.json"); rc=$?
check "a long id and a tag with a slash give ids that check-cases takes" "0 2 0" "$rc $(jq -r '[.fails[].id] | unique | length' <<<"$out") $(rt check-cases --dir "$F5" >/dev/null; echo $?)"
out=$(rt gaps --dir "$TMP/g3" --from "$P"); rc=$?
check "gaps without this release's record exits 2" "2" "$rc"
at "$TMP/g3" v2.5.0; at "$P" v2.4.0
out=$(rt gaps --dir "$TMP/g3" --from "$P" --have staging); rc=$?
check "--have outside local, ops, member exits 2" "2" "$rc"
out=$(rt gaps --dir "$TMP/g3"); rc=$?
check "gaps without --from exits 2" "2" "$rc"
out=$(rt gaps --dir "$P" --from "$P"); rc=$?
check "gaps into its own --from exits 2" "2" "$rc"
out=$(rt gaps --dir "$TMP/g3" --from "$P" --data "$TMP/no-dump"); rc=$?
check "gaps without the previous dump exits 2" "2" "$rc"

echo "== sources =="
if command -v git >/dev/null 2>&1; then
  G="$TMP/git"
  mkdir -p "$G"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  # The operator's own git config (commit or tag signing, hooks) stays out.
  : > "$TMP/gitconfig"
  export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
  # Fixed commit dates, so the regression window below is deterministic: the
  # v2.3.0 commit is 2026-11-19, a day before its release was published.
  export GIT_COMMITTER_DATE="2026-11-19T10:00:00Z" GIT_AUTHOR_DATE="2026-11-19T10:00:00Z"
  git init -q --bare "$G/origin.git"
  git -C "$G/origin.git" symbolic-ref HEAD refs/heads/main
  git init -q -b main "$G/work" 2>/dev/null || { git init -q "$G/work"; git -C "$G/work" checkout -q -b main; }
  commit() { echo "$1" >> "$G/work/f.txt"; git -C "$G/work" add f.txt; git -C "$G/work" commit -q -m "$1"; }
  commit "Initial"
  commit "Old change (#10)"
  git -C "$G/work" tag -a v2.3.0 -m v2.3.0
  commit "Retry-After on 429s (#51)"
  commit "Staff sessions (#52)"
  commit "Globex invoices (#54)"
  commit "$(printf 'Billing fix (#55)\n\nAsked for by Globex.')"
  commit "Fix a typo"
  git -C "$G/work" tag -a v2.4.0 -m v2.4.0
  git -C "$G/work" remote add origin "$G/origin.git"
  git -C "$G/work" push -q origin main --tags
  git clone -q "$G/origin.git" "$G/clone"

  GHD="$TMP/gh"
  mkdir -p "$GHD"
  cat > "$TMP/fake-gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_GH_DIR/calls"
[[ -f "$FAKE_GH_DIR/fail" ]] && { echo "HTTP 401: Bad credentials" >&2; exit 1; }
case "$1 $2" in
  "release list") cat "$FAKE_GH_DIR/releases.json" ;;
  "pr view")      [[ -f "$FAKE_GH_DIR/pr-$3.json" ]] && cat "$FAKE_GH_DIR/pr-$3.json" || { echo "not found" >&2; exit 1; } ;;
  "issue view")
    # -R names the repo: issue-<owner>-<repo>-<N>.json first, then issue-<N>.json.
    r=""; prev=""; for a in "$@"; do [[ "$prev" == "-R" ]] && r="$a"; prev="$a"; done
    r=$(tr '[:upper:]' '[:lower:]' <<<"$r")   # GitHub ignores case in a repo's name
    f="$FAKE_GH_DIR/issue-${r//\//-}-$3.json"; [[ -f "$f" ]] || f="$FAKE_GH_DIR/issue-$3.json"
    [[ -f "$f" ]] && cat "$f" || { echo "not found" >&2; exit 1; } ;;
  "issue list")   [[ -f "$FAKE_GH_DIR/fail-list" ]] && { echo "HTTP 502" >&2; exit 1; }; cat "$FAKE_GH_DIR/epics.json" ;;
  api\ *)
    [[ -f "$FAKE_GH_DIR/fail-subs" ]] && { echo "HTTP 502: sub-issues" >&2; exit 1; }
    n=$(sed -n 's#^repos/[^/]*/[^/]*/issues/\([0-9]*\)/sub_issues.*#\1#p' <<<"$2")
    [[ -n "$n" && -f "$FAKE_GH_DIR/subs-$n.json" ]] && cat "$FAKE_GH_DIR/subs-$n.json" || echo '[]' ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
SH
  chmod +x "$TMP/fake-gh"
  cat > "$GHD/releases.json" <<'JSON'
[{"tagName": "v2.5.0-draft", "publishedAt": null, "isDraft": true, "isPrerelease": false},
 {"tagName": "v2.4.0", "publishedAt": "2026-12-01T10:00:00Z", "isDraft": false, "isPrerelease": false},
 {"tagName": "v2.3.0", "publishedAt": "2026-11-20T10:00:00Z", "isDraft": false, "isPrerelease": false}]
JSON
  for n in 51 52 54 55; do
    jq -n --argjson n "$n" '{number: $n, title: "PR \($n)", body: "Body of \($n)", url: "https://github.com/acme/api/pull/\($n)",
            labels: (if $n == 54 then [{name: "Globex"}] else [] end), files: [{path: "src/\($n).go"}],
            author: {login: "sam"}, mergedAt: "2026-11-30T10:00:00Z",
            closingIssuesReferences: (if $n == 52 then [{number: 40, repository: {name: "api", owner: {login: "acme"}}}]
                                      elif $n == 51 then [{number: 8, repository: {name: "tracker", owner: {login: "acme"}}}] else [] end)}' > "$GHD/pr-$n.json"
  done
  echo '{"number": 40, "title": "Sessions never expire", "body": "Seen by Globex.", "url": "https://github.com/acme/api/issues/40", "labels": [{"name": "globex"}]}' > "$GHD/issue-40.json"
  echo '{"number": 8, "title": "Tracker issue", "body": "", "url": "https://github.com/acme/tracker/issues/8", "labels": []}' > "$GHD/issue-8.json"

  # Earlier findings epics (CROW-1778). v2.3.0's epic (#90) has sub-issues:
  # #91 closed by #52 (in this release) with a Verify after release list; #92
  # closed by #55 (not in the notes); #93 open; #94 closed as not planned;
  # acme/tracker#20 closed in the window by a tracker PR, with no list; and
  # acme/tracker#22 closed after v2.4.0 was published; and acme/tracker#24
  # closed in the window, its list in the one-line form older findings used.
  # v2.2.0's epic (#80) has no sub-issues, only a task list. v2.4.0's own epic
  # is skipped.
  jq -n '[
    {number: 95, title: "v2.4.0 test pass findings", url: "https://github.com/acme/api/issues/95", createdAt: "2026-11-30T10:00:00Z", body: ""},
    {number: 90, title: "v2.3.0 test pass findings", url: "https://github.com/acme/api/issues/90", createdAt: "2026-11-21T10:00:00Z", body: ""},
    {number: 80, title: "v2.2.0 test pass findings", url: "https://github.com/acme/api/issues/80", createdAt: "2026-11-01T10:00:00Z",
     body: "## Sub-tickets\n\n- [ ] T1 — #81 Old thing\n- [x] T2 — acme/tracker#12 Cross old\n\nSee #5 too."},
    {number: 70, title: "Rename the test pass findings page", url: "https://github.com/acme/api/issues/70", createdAt: "2026-10-01T10:00:00Z", body: ""}
  ]' > "$GHD/epics.json"
  VERIFY_BODY=$(cat <<'MD'
## Acceptance and verification

**Done when**

- [ ] **Not a check**: the code changed

**Verify after release**

- **Helper tests pass**
  - needs: `agent`
  - how: `bash x.sh`, in a checkout
    of the release tag
  - expect: all pass
- **Logs are clean**
  - needs: `agent+aws`
  - baseline: count errors before the deploy
  - how: query the logs
  - expect: zero errors
  - when: 24 h after the deploy
- **Staff page shows it**
  - needs: `agent+staff`
  - how: open the staff page
  - expect: the row is there
- **Prod restore**
  - needs: `human`
  - how: set it back
  - expect: still expired
- **Deep dive**
  - needs: `agent`
  - how: read every row
  - expect: nothing odd
  - optional: `true`
- **Robot check**
  - needs: `robot`
  - how: beep
  - expect: boop

## Out of scope

- needs: zzz-out-of-scope
MD
)
  sub() { # sub <repo> <n> <state> <reason> <closed_at> <body>
    jq -n --arg r "$1" --argjson n "$2" --arg st "$3" --arg why "$4" --arg at "$5" --arg body "$6" \
      '{number: $n, title: "Finding \($n)", state: $st, state_reason: (if $why == "" then null else $why end),
        closed_at: (if $at == "" then null else $at end), html_url: "https://github.com/\($r)/issues/\($n)",
        repository_url: "https://api.github.com/repos/\($r)", body: $body}'
  }
  closer() { # closer <issue repo> <n> <pr repo> <pr n>
    jq -n --arg pr "$3" --argjson p "$4" '{closedByPullRequestsReferences: [{number: $p, url: "https://github.com/\($pr)/pull/\($p)",
      repository: {name: ($pr | split("/")[1]), owner: {login: ($pr | split("/")[0])}}}]}' > "$GHD/issue-${1//\//-}-$2.json"
  }
  {
    sub acme/api 91 closed completed 2026-11-25T10:00:00Z "$VERIFY_BODY"
    sub acme/api 92 closed completed 2026-11-26T10:00:00Z "**Verify after release**"
    sub acme/api 93 open "" "" ""
    sub acme/api 94 closed not_planned 2026-11-27T10:00:00Z ""
    sub acme/tracker 20 closed completed 2026-11-28T10:00:00Z "No list here."
    sub acme/tracker 22 closed completed 2026-12-05T10:00:00Z ""
    sub acme/tracker 24 closed completed 2026-11-29T10:00:00Z "$(printf '**Verify after release**\n- needs: ops · Read the logs. Expect: no errors.\n')"
  } | jq -s '.' > "$GHD/subs-90.json"
  closer acme/api 91 acme/api 52
  closer acme/api 92 acme/api 55
  closer acme/tracker 20 acme/tracker 21
  closer acme/tracker 22 acme/tracker 23
  closer acme/tracker 24 acme/tracker 25
  echo '{"number": 81, "title": "Old thing", "state": "CLOSED", "stateReason": "COMPLETED", "closedAt": "2026-10-01T10:00:00Z", "body": "", "url": "https://github.com/acme/api/issues/81"}' > "$GHD/issue-acme-api-81.json"
  echo '{"number": 12, "title": "Cross old", "state": "OPEN", "stateReason": "", "closedAt": null, "body": "", "url": "https://github.com/acme/tracker/issues/12"}' > "$GHD/issue-acme-tracker-12.json"

  sources() { GH_BIN="$TMP/fake-gh" FAKE_GH_DIR="$GHD" bash "$RT_SH" sources --path "$G/clone" "$@"; }
  # record <run>: what Crow says is in the release. PRs 51, 52 and 54, and one
  # commit with no PR; 55 is not in it, whatever git log says.
  record() {
    mkdir -p "$1"
    jq -n --arg h "$(git -C "$G/clone" rev-parse 'v2.4.0^{commit}')" --arg b "$(git -C "$G/clone" rev-parse 'v2.3.0^{commit}')" \
      '{repo: "acme/api", version: "v2.4.0", commit: $h, since: "v2.3.0", since_commit: $b,
        changes: ([51, 52, 54] | map({id: "#\(.)", pr: ., title: "PR \(.)"}) + [{id: "abcdef012345", pr: null, title: "Fix a typo"}])}' > "$1/record.json"
  }
  SRUN="$TMP/srun"
  record "$SRUN"
  echo '{"title": "Keep me", "smoke": [{"id": "s1"}], "customer": {"name": "Globex", "section_order": ["G"]}}' > "$SRUN/release.json"
  out=$(sources --dir "$SRUN" --customer-label globex); rc=$?
  check "sources exits 0" "0" "$rc"
  check "the PRs are the ones in Crow's record" "51 52 54 3" "$(tr '\n' ' ' < "$SRUN/prs/list.txt")$(jq '.prs' <<<"$out")"
  check "and the commits with no PR are named" '["abcdef012345"]' "$(jq -c '[.direct_commits[].id]' <<<"$out")"
  check "splits out the customer PRs by label, issue label and commit" '[52,54]' "$(jq -c '.customer_prs' <<<"$out")"
  check "says why each is a customer PR" '[{"pr":52,"why":["issue-label"]},{"pr":54,"why":["label","commit"]}]' "$(jq -c '.customer_why' <<<"$out")"
  check "saves each PR as JSON and Markdown" "yes yes" "$([[ -s "$SRUN/prs/51.json" ]] && echo yes) $([[ -s "$SRUN/prs/54.md" ]] && echo yes)"
  check "the PR Markdown has closes on line 3" "closes: #40" "$(sed -n 3p "$SRUN/prs/52.md")"
  check "saves closing issues, cross-repo ones by repo" "yes yes" "$([[ -s "$SRUN/issues/40.md" ]] && echo yes) $([[ -s "$SRUN/issues/acme-tracker-8.md" ]] && echo yes)"
  check "adds the customer's PRs to release.json and keeps what was there" \
    '{"title":"Keep me","smoke":1,"customer":{"name":"Globex","section_order":["G"],"label":"globex","prs":[52,54]}}' \
    "$(jq -c '{title, smoke: (.smoke | length), customer}' "$SRUN/release.json")"

  echo "== regressions (sources) =="
  RG="$SRUN/regressions.json"
  check "sources lists the fixed findings" '["acme/api#91","acme/tracker#20","acme/tracker#24"]' "$(jq -c '.regressions' <<<"$out")"
  check "and the ones still open, task-list epics included" '["acme/api#93","acme/tracker#12"]' "$(jq -c '.known_open' <<<"$out")"
  check "reads every earlier epic, not its own or a non-epic" '["v2.3.0","v2.2.0"]' "$(jq -c '[.epics[].tag]' "$RG")"
  check "a same-repo fix counts when its PR is in the release" 'acme/api#91 closed by a PR in this release fix:acme:api:91' \
    "$(jq -r '.regressions[0] | "\(.ref) \(.why) \(.id)"' "$RG")"
  check "a cross-repo fix counts when closed between the releases" 'acme/tracker#20 cross-repo, closed between v2.3.0 and v2.4.0 ["acme/tracker#21"]' \
    "$(jq -r '.regressions[1] | "\(.ref) \(.why) \([.closed_by[] | "\(.repo)#\(.number)"] | tojson)"' "$RG")"
  check "closed by a PR outside the release, or after it was published: listed apart" '["acme/api#92","acme/tracker#22"]' \
    "$(jq -c '[.closed_not_in_release[].ref]' "$RG")"
  lacks "a not-planned close is no fix" "$(cat "$RG")" "acme/api#94"
  check "the one-line form older findings used: needs · how. Expect: expect" \
    '{"expect":"no errors.","how":"Read the logs.","needs":"ops","step":"Read the logs.","step_derived":true}' \
    "$(jq -cS '.regressions[] | select(.ref == "acme/tracker#24") | .verify[0]' "$RG")"
  lacks "an old close (before the previous tag) is no fix" "$(jq -c '.closed_not_in_release' "$RG")" "acme/api#81"
  # shellcheck disable=SC2016  # the backticks are the issue's Markdown
  check "parses the Verify after release list, continuation lines and all" \
    '[{"expect":"all pass","how":"`bash x.sh`, in a checkout of the release tag","needs":"agent","step":"Helper tests pass"},{"baseline":"count errors before the deploy","expect":"zero errors","how":"query the logs","needs":"agent+aws","step":"Logs are clean","when":"24 h after the deploy"}]' \
    "$(jq -cS '.regressions[0].verify[0:2]' "$RG")"
  check "reads every check, optional flag included" '["agent","agent+aws","agent+staff","human","agent","robot"] true' \
    "$(jq -c '[.regressions[0].verify[].needs]' "$RG") $(jq -c '.regressions[0].verify[4].optional' "$RG")"
  lacks "stops at the next heading" "$(jq -c '.regressions[0].verify' "$RG")" "zzz-out-of-scope"
  contains "warns about a fix with no Verify after release list" "$(jq -r '.warnings | join(" | ")' <<<"$out")" "acme/tracker#20 has no Verify after release list"
  check "asks which PRs closed a finding only when it closed after the previous tag" "0" \
    "$(grep -c '^issue view 81 -R acme/api --json closedBy' "$GHD/calls")"

  touch "$GHD/fail-list"
  out=$(record "$TMP/srun-nolist"; sources --dir "$TMP/srun-nolist"); rc=$?
  check "a failed epic search is a warning, not a failed run" '0 []' "$rc $(jq -c '.regressions' <<<"$out")"
  contains "and says so" "$(jq -r '.warnings | join(" | ")' <<<"$out")" "could not search acme/api for earlier test pass findings epics"
  rm "$GHD/fail-list"
  # A failed sub-issues call is a warning, never an epic with nothing in it.
  touch "$GHD/fail-subs"
  out=$(record "$TMP/srun-nosubs"; sources --dir "$TMP/srun-nosubs"); rc=$?
  check "a failed sub-issues call still exits 0, reading only the task lists" '0 [] ["acme/tracker#12"]' \
    "$rc $(jq -c '.regressions' <<<"$out") $(jq -c '.known_open' <<<"$out")"
  contains "and warns, naming the epic" "$(jq -r '.warnings | join(" | ")' <<<"$out")" "could not list the sub-issues of acme/api#90 (the v2.3.0 findings epic)"
  rm "$GHD/fail-subs"
  out=$(record "$TMP/srun-subs-ok"; sources --dir "$TMP/srun-subs-ok")
  lacks "an epic with no sub-issues (an empty list) is no warning" "$(jq -r '.warnings | join(" | ")' <<<"$out")" "could not list the sub-issues"

  echo "== fixes =="
  out=$(rt fixes --dir "$SRUN"); rc=$?
  FX="$SRUN/cases/fixes.json"
  check "fixes exits 0 and writes one case per fix" '0 ["fix:acme:api:91","fix:acme:tracker:20","fix:acme:tracker:24"]' "$rc $(jq -c '.ids' <<<"$out")"
  check "maps needs onto how/needs (agent, agent+aws, agent+staff, human, unknown)" \
    '["api/auth-read","env/ops","browser-auth/auth-read","human/none","human/none"]' \
    "$(jq -c '[.[0].checks[] | "\(.how)/\(.needs)"]' "$FX")"
  check "leaves optional checks out of expected and names them" '5 Optional checks left out (run only if the operator asks): Deep dive.' \
    "$(jq -r '.[0] | "\(.expected | length) \(.notes)"' "$FX")"
  check "steps carry the command, the baseline and the when" 'Logs are clean: query the logs Baseline (was due before the deploy): count errors before the deploy When: 24 h after the deploy.' \
    "$(jq -r '.[0].steps[1]' "$FX")"
  check "expected pairs each step with its expect" 'Staff page shows it: the row is there' "$(jq -r '.[0].expected[2]' "$FX")"
  check "an unknown needs goes to the operator and says so" '["fix:acme:api:91"]' "$(jq -c '.unknown_needs' <<<"$out")"
  check "the fix section, no release PRs, a same-repo issue link" '"Fixes from earlier passes" [] [91]' \
    "$(jq -c '.[0].area' "$FX") $(jq -c '.[0].prs' "$FX") $(jq -c '.[0].issues' "$FX")"
  check "a cross-repo fix has no issue link into this repo" 'null https://github.com/acme/tracker/issues/20' "$(jq -r '.[1].issues, .[1].where' "$FX" | tr '\n' ' ' | sed 's/ $//')"
  check "records where the fix came from" '{"closed_by":["acme/api#52"],"epic":"acme/api#90","epic_tag":"v2.3.0","issue":"acme/api#91","url":"https://github.com/acme/api/issues/91"}' \
    "$(jq -cS '.[0].fix' "$FX")"
  check "a one-line check: no step-name prefix, routed by its own needs" 'Read the logs. | no errors. | env/ops' \
    "$(jq -r '.[2] | "\(.steps[0]) | \(.expected[0]) | \(.checks[0].how)/\(.checks[0].needs)"' "$FX")"
  check "a fix with no list gets one human check, flagged to write by hand" '["fix:acme:tracker:20"] human' \
    "$(jq -c '.to_write_by_hand' <<<"$out") $(jq -r '.[1].checks[0].how' "$FX")"
  out=$(rt fixes --dir "$SRUN"); rc=$?
  check "fixes won't overwrite edits without --refresh" "2" "$rc"
  out=$(rt fixes --dir "$SRUN" --refresh); rc=$?
  check "--refresh writes it again" "0 true" "$rc $(jq -r '.written' <<<"$out")"
  # --refresh after a run that found nothing removes the old fix: cases.
  cp -R "$SRUN" "$TMP/srun-stale"
  jq '.regressions = []' "$SRUN/regressions.json" > "$TMP/srun-stale/regressions.json"
  out=$(rt fixes --dir "$TMP/srun-stale"); rc=$?
  check "without --refresh an empty set still won't touch fixes.json" "2 yes" "$rc $([[ -f "$TMP/srun-stale/cases/fixes.json" ]] && echo yes || echo no)"
  out=$(rt fixes --dir "$TMP/srun-stale" --refresh); rc=$?
  check "--refresh with no fixes removes the stale fixes.json" "0 false true no" \
    "$rc $(jq -r '.written' <<<"$out") $(jq -r '.removed' <<<"$out") $([[ -f "$TMP/srun-stale/cases/fixes.json" ]] && echo yes || echo no)"
  out=$(rt fixes --dir "$TMP/no-such-run"); rc=$?
  check "fixes without regressions.json exits 2" "2" "$rc"
  # The fix cases in a release run: their own section, first; valid; and no
  # help covering the release's PRs.
  d=$(mutate a-gateway.json '.[1].prs = [52]')
  jq '.[0].prs = [53]' "$FX" > "$d/cases/fixes.json"
  out=$(rt check-cases --dir "$d"); rc=$?
  check "fix cases pass check-cases" "0 8" "$rc $(jq -r '.cases' <<<"$out")"
  out=$(rt page-data --dir "$d"); rc=$?
  check "a fix case never covers a release PR" "0 [53]" "$rc $(jq -c '.missing' <<<"$out")"
  jq '.[0].prs = []' "$FX" > "$d/cases/fixes.json"
  jq '.[1].prs = [52, 53]' "$RUN/cases/a-gateway.json" > "$d/cases/a-gateway.json"
  out=$(rt page-data --dir "$d"); rc=$?
  check "fix cases build in their own section, first" '0 3 ["general:Fixes from earlier passes:3","general:Gateway:2"]' \
    "$rc $(jq -r '.fix_cases' <<<"$out") $(jq -c '[.sections[0:2][] | "\(.kind):\(.area):\(.cases | length)"]' <<<"$out")"
  jq '.[0].area = "Gateway" | .[0].prs = [54]' "$FX" > "$d/cases/fixes.json"
  out=$(rt page-data --dir "$d"); rc=$?
  check "the fix section wins over the area and the customer split" '"general:Fixes from earlier passes:3"' "$(jq -c '.sections[0] | "\(.kind):\(.area):\(.cases | length)"' <<<"$out")"
  jq '.[0].fix = "acme/api#91"' "$FX" > "$d/cases/fixes.json"
  out=$(rt check-cases --dir "$d"); rc=$?
  check "a malformed fix fails check-cases" "1" "$rc"
  contains "says what fix must be" "$(jq -r '.errors | join(" | ")' <<<"$out")" "fix must be {issue, url, epic, closed_by}"

  calls_before=$(grep -c '^pr view' "$GHD/calls")
  out=$(sources --dir "$SRUN"); rc=$?
  check "a rerun fetches no PR again" "0 $calls_before 0" "$rc $(grep -c '^pr view' "$GHD/calls") $(jq -r '.fetched' <<<"$out")"
  check "without --customer-label the customer is left alone" '[52,54]' "$(jq -c '.customer.prs' "$SRUN/release.json")"
  out=$(sources --dir "$SRUN" --refresh); rc=$?
  check "--refresh fetches again" "0 3" "$rc $(jq -r '.fetched' <<<"$out")"
  # Before the tag there is no published release: the end of the range is open.
  jq 'map(select(.tagName != "v2.4.0"))' "$GHD/releases.json" > "$GHD/r.json" && mv "$GHD/r.json" "$GHD/releases.json"
  out=$(record "$TMP/srun2"; sources --dir "$TMP/srun2"); rc=$?
  check "it runs before the tag exists, and a fix closed since counts" '0 ["acme/api#91","acme/tracker#20","acme/tracker#22","acme/tracker#24"]' "$rc $(jq -c '.regressions | sort' <<<"$out")"

  # A repo with capitals: Crow's record has acme/api, GitHub answers Acme/API.
  # Its own issues and fixes are still its own, and an issue that a task list
  # names in another case is the same issue.
  GHC="$TMP/gh-caps"; cp -R "$GHD" "$GHC"
  for f in "$GHC"/*.json; do
    jq '(.. | strings) |= (gsub("acme/"; "Acme/") | gsub("Acme/api"; "Acme/API")) | (.. | objects | select(has("login")) | .login) |= sub("^acme$"; "Acme")
        | (.. | objects | select(.name == "api") | .name) = "API"' "$f" > "$TMP/x" && mv "$TMP/x" "$f"
  done
  jq 'map(if .number == 80 then .body += "\n- [ ] T3 — acme/Api#93 Named again" else . end)' "$GHC/epics.json" > "$TMP/x" && mv "$TMP/x" "$GHC/epics.json"
  echo '{"number": 93, "title": "Finding 93", "state": "OPEN", "stateReason": "", "closedAt": null, "body": "", "url": "https://github.com/Acme/API/issues/93"}' > "$GHC/issue-acme-api-93.json"
  CRUN="$TMP/srun-caps"; record "$CRUN"
  out=$(GH_BIN="$TMP/fake-gh" FAKE_GH_DIR="$GHC" bash "$RT_SH" sources --path "$G/clone" --dir "$CRUN" --customer-label globex); rc=$?
  check "a repo with capitals in its name: the customer's PRs by issue label too" "0 [52,54]" "$rc $(jq -c '.customer_prs' <<<"$out")"
  check "  …its own issue is saved as its own" "yes" "$([[ -s "$CRUN/issues/40.md" ]] && echo yes || ls "$CRUN/issues")"
  check "  …a fix closed by a PR of the release counts as such" "Acme/API#91 closed by a PR in this release" "$(jq -r '.regressions[] | select(.number == 91) | "\(.ref) \(.why)"' "$CRUN/regressions.json")"
  check "  …one closed by a PR outside it is no cross-repo fix" '["Acme/API#91","Acme/tracker#20","Acme/tracker#22","Acme/tracker#24"] ["Acme/API#92"]' \
    "$(jq -c '([.regressions[].ref] | sort), [.closed_not_in_release[].ref]' "$CRUN/regressions.json" | paste -sd' ' -)"
  check "  …an issue named in two cases is one" "1" "$(jq '[.known_open[] | select(.number == 93)] | length' "$CRUN/regressions.json")"
  rt fixes --dir "$CRUN" >/dev/null
  check "  …and its fix case links the issue" "[91]" "$(jq -c '.[] | select(.id | endswith(":91")) | .issues' "$CRUN/cases/fixes.json")"

  mv "$GHD/pr-54.json" "$GHD/gone"
  out=$(record "$TMP/srun4"; sources --dir "$TMP/srun4"); rc=$?
  check "a PR that can't be fetched is reported, not fatal" "0 [54]" "$rc $(jq -c '.fetch_failed' <<<"$out")"
  mv "$GHD/gone" "$GHD/pr-54.json"
  touch "$GHD/fail"
  out=$(record "$TMP/srun5"; sources --dir "$TMP/srun5"); rc=$?
  contains "gh failing is said, not hidden" "$rc $(jq -r '.warnings | join(" | ")' <<<"$out")" "0 could not list the releases of acme/api"
  rm "$GHD/fail"
  out=$(sources --dir "$TMP/srun6"); rc=$?
  check "no record exits 2" "2" "$rc"
  record "$TMP/srun6"; jq '.commit = "1111111111111111111111111111111111111111"' "$TMP/srun6/record.json" > "$TMP/x" && mv "$TMP/x" "$TMP/srun6/record.json"
  out=$(sources --dir "$TMP/srun6"); rc=$?
  contains "a clone without the release's commit exits 2" "$rc $out" "is it a clone of acme/api?"
  out=$(GH_BIN="$TMP/fake-gh" bash "$RT_SH" sources --dir "$SRUN" --path "$TMP"); rc=$?
  check "a path that is not a checkout exits 2" "2" "$rc"
else
  echo "  skip: git not on PATH (sources)"
fi

echo "== Corveil profile helpers =="
# testobjs.py and workers.py against a fake `api` module: nothing reaches prod.
if command -v python3 >/dev/null 2>&1; then
  PY="$TMP/py"
  mkdir -p "$PY/state"
  cat > "$PY/api.py" <<'PYAPI'
import json
CALLS = []
HANDLER = None
def req(method, path, body=None, headers=None, key=None, auth='bearer', raw=False, timeout=60):
    CALLS.append((method, path))
    return HANDLER(method, path, body)
def redact(s): return s if isinstance(s, str) else json.dumps(s)
def add_secret(s): pass
def items(body, *names):
    if isinstance(body, list): return body
    for n in names + ('items', 'data'):
        if isinstance(body, dict) and isinstance(body.get(n), list): return body[n]
    return []
PYAPI
  cat > "$PY/check.py" <<'PYCHECK'
import json, os, sys
sys.path.insert(0, sys.argv[1]); sys.path.insert(1, sys.argv[2])
import api, testobjs as T, workers as W
out = {}

# cleanup: a 500 and a timeout keep their ids; a 204 and a 404 drop theirs.
st = {'g-ok': 204, 'g-500': 500, 'g-404': 404, 'k1': 0}
def h(method, path, body):
    if method == 'DELETE': return st[path.rsplit('/', 1)[1]], {}, ''
    if method == 'GET': return 200, {}, []
    return 200, {}, {}
api.HANDLER = h
T.init(os.path.join(sys.argv[3], 'g.json'))
T.state.update({'key_id': 'k1', 'rules': ['g-ok', 'g-500', 'g-404'], 'other': []}); T.save()
pending = T.cleanup()
out['pending'] = pending
out['file'] = json.load(open(os.path.join(sys.argv[3], 'g.json')))
st.update({'g-500': 204, 'k1': 204})
out['retry'] = T.cleanup()

# run_and_claim: claims only the run its own trigger made.
runs = {'n': 0}
def hw(method, path, body):
    if path.startswith('/api/actions/a1/runs'):
        ids = ['r-old'] if runs['n'] == 0 else runs['after']
        return 200, {}, {'runs': [{'id': i} for i in ids]}
    if path == '/api/actions/a1/run':
        runs['n'] += 1; return 202, {}, {'status': 'accepted'}
    if path.startswith('/api/worker-runs?'):
        return 200, {}, {'runs': [{'id': 'r-live', 'worker_def_id': 'def'}]}
    if path.endswith('/claim'):
        rid = path.split('/')[3]
        return 200, {}, {'id': rid, 'worker_def_id': 'def', 'run_token': 'tok-' + rid}
    return 404, {}, {}
api.HANDLER = hw
W.init(os.path.join(sys.argv[3], 'w'))
runs['after'] = ['r-new', 'r-old']
api.CALLS.clear()
c = W.run_and_claim('a1', 'def', timeout=2)
out['claimed'] = c and c['id']
out['claims'] = [p for m, p in api.CALLS if p.endswith('/claim')]
runs.update({'n': 0, 'after': ['r-x', 'r-y', 'r-old']})
api.CALLS.clear()
out['ambiguous'] = W.run_and_claim('a1', 'def', timeout=2)
out['ambiguous_claims'] = [p for m, p in api.CALLS if p.endswith('/claim')]

# TEST custom role + standing test member: restore members before archiving roles.
# The list shape is Corveil's MembershipsList: {"members": [...], "count", "total"}.
org = {'role': 'viewer', 'patch_st': 200, 'admin_role': 'admin'}
def hr(method, path, body):
    if method == 'POST' and path == '/api/roles': return 201, {}, {'id': 'r1', 'key': 'custom:r1'}
    if method == 'GET' and path == '/api/organizations/o1/memberships':
        rows = [{'user_id': 'u1', 'role': org['role']}, {'user_id': 'u-admin', 'role': org['admin_role']}]
        return 200, {}, {'members': rows, 'count': len(rows), 'total': len(rows)}
    if method == 'PATCH' and path == '/api/organizations/o1/memberships/u1':
        if org['patch_st'] < 300: org['role'] = body['role']
        return org['patch_st'], {}, {}
    if method == 'POST' and path == '/api/roles/r1/archive':
        return (409, {}, {'error': 'role_in_use'}) if org['role'] == 'custom:r1' else (200, {}, {})
    if method == 'GET': return 200, {}, []
    return 404, {}, {}
api.HANDLER = hr
def release(user, org_id='o1'):
    f = os.path.join(sys.argv[3], 'release-' + user + '.json')
    json.dump({'identities': {'member': {'org_id': org_id, 'user_id': user}}}, open(f, 'w'))
    return f
def refused(fn):
    api.CALLS.clear()
    try:
        fn(); return 'done'
    except SystemExit:
        return 'refused' + ('' if not [p for m, p in api.CALLS if m == 'PATCH'] else ' after a PATCH')
rs = os.path.join(sys.argv[3], 'r.json')
T.init(rs)
out['unknown_role'] = refused(lambda: T.assign_member(release('u1'), 'custom:someone-elses'))
rkey = T.create_role('TEST no-webhooks (delete me)', ['actions.manage'])
out['role_key'] = rkey
out['assign_prev'] = T.assign_member(release('u1'), rkey)
out['role_after_assign'] = org['role']
out['role_state'] = {k: json.load(open(rs))[k] for k in ('roles', 'role_keys', 'members')}
org['patch_st'] = 500
api.CALLS.clear()
out['role_pending'] = T.cleanup()
out['role_order'] = [m + ' ' + p for m, p in api.CALLS if m in ('PATCH', 'POST')]
org['patch_st'] = 200
out['role_retry'] = T.cleanup()
out['role_final'] = org['role']
out['bad_name'] = refused(lambda: T.create_role('Not a test role', []))
rkey2 = T.create_role('TEST again (delete me)', [])
out['non_member'] = refused(lambda: T.assign_member(release('nobody'), rkey2))
out['admin'] = refused(lambda: T.assign_member(release('u-admin'), rkey2))
org['admin_role'] = 'owner'
out['owner'] = refused(lambda: T.assign_member(release('u-admin'), rkey2))
out['no_identity'] = refused(lambda: T.assign_member(release('', ''), rkey2))
out['archived_role'] = (T.cleanup(), refused(lambda: T.assign_member(release('u1'), rkey2)))
legacy = os.path.join(sys.argv[3], 'legacy.json')
json.dump({'key_id': None, 'rules': [], 'other': []}, open(legacy, 'w'))
T.init(legacy)
out['legacy_pending'] = T.cleanup()
# A curl failure (status 0) is not a successful move: refuse, keep the member tracked.
T.init(os.path.join(sys.argv[3], 'r0.json'))
org.update({'role': 'viewer', 'patch_st': 0})
rkey3 = T.create_role('TEST timeout (delete me)', [])
api.CALLS.clear()
try:
    T.assign_member(release('u1'), rkey3); out['timeout'] = 'done'
except SystemExit:
    out['timeout'] = 'refused'
out['timeout_tracked'] = T.state['members']
# A member already on a custom role (a leftover TEST role) is never saved as its home role.
T.init(os.path.join(sys.argv[3], 'r-left.json'))
org.update({'role': 'custom:old-leftover', 'patch_st': 200})
rkey4 = T.create_role('TEST fresh (delete me)', [])
api.CALLS.clear()
try:
    T.assign_member(release('u1'), rkey4); out['leftover'] = 'done'
except SystemExit:
    out['leftover'] = 'refused'
out['leftover_patches'] = [p for m, p in api.CALLS if m == 'PATCH']
out['leftover_tracked'] = T.state['members']
print('RESULT ' + json.dumps(out, sort_keys=True))
PYCHECK
  res=$(cd "$PY" && python3 -B check.py "$PY" "$SCRIPT_DIR/profiles/corveil-corveil" "$PY/state" 2>&1)
  res=$(printf '%s\n' "$res" | sed -n 's/^RESULT //p')
  check "cleanup keeps the ids whose DELETE failed" '{"key_id":"k1","rules":["g-500"]}' "$(jq -cS '.pending' <<<"$res")"
  check "and leaves them in the state file for a retry" '{"key_id":"k1","members":[],"other":[],"role_keys":{},"roles":[],"rules":["g-500"]}' "$(jq -cS '.file' <<<"$res")"
  check "a retry clears what is left" '{}' "$(jq -c '.retry' <<<"$res")"
  check "run_and_claim claims the run its trigger made" '"r-new" ["/api/worker-runs/r-new/claim"]' "$(jq -c '.claimed' <<<"$res") $(jq -c '.claims' <<<"$res")"
  check "never another run of the same worker definition" "false" "$(jq -r '.claims | any(contains("r-live"))' <<<"$res")"
  check "two new runs: claims nothing" 'null []' "$(jq -c '.ambiguous' <<<"$res") $(jq -c '.ambiguous_claims' <<<"$res")"
  check "create_role returns the custom role key" '"custom:r1"' "$(jq -c '.role_key' <<<"$res")"
  check "assign_member refuses a role this run didn't create" 'refused' "$(jq -r '.unknown_role' <<<"$res")"
  check "assign_member saves the member's role, then moves it" '"viewer" "custom:r1"' "$(jq -c '.assign_prev' <<<"$res") $(jq -c '.role_after_assign' <<<"$res")"
  check "the role and the member are in the state file at once" '{"members":[["o1","u1","viewer"]],"role_keys":{"r1":"custom:r1"},"roles":["r1"]}' "$(jq -cS '.role_state' <<<"$res")"
  check "a failed restore keeps the member and the role (archive refused while held)" '{"members":[["o1","u1","viewer"]],"roles":["r1"]}' "$(jq -cS '.role_pending' <<<"$res")"
  check "members are restored before roles are archived" '["PATCH /api/organizations/o1/memberships/u1","POST /api/roles/r1/archive"]' "$(jq -c '.role_order' <<<"$res")"
  check "a retry restores the member and archives the role" '{} "viewer"' "$(jq -c '.role_retry' <<<"$res") $(jq -c '.role_final' <<<"$res")"
  check "create_role refuses a name that isn't TEST … (delete me)" 'refused' "$(jq -r '.bad_name' <<<"$res")"
  check "assign_member refuses a non-member before any PATCH" 'refused' "$(jq -r '.non_member' <<<"$res")"
  check "assign_member never moves an admin or an owner" 'refused refused' "$(jq -r '.admin' <<<"$res") $(jq -r '.owner' <<<"$res")"
  check "assign_member needs identities.member in release.json" 'refused' "$(jq -r '.no_identity' <<<"$res")"
  check "an archived role can't be assigned again" '[{},"refused"]' "$(jq -c '.archived_role' <<<"$res")"
  check "a state file from before roles were tracked still cleans up" '{}' "$(jq -c '.legacy_pending' <<<"$res")"
  check "a timed-out PATCH (status 0) is refused, with the member still tracked" 'refused [["o1","u1","viewer"]]' "$(jq -r '.timeout' <<<"$res") $(jq -c '.timeout_tracked' <<<"$res")"
  check "a member already on a custom role is refused, not saved as its home role" 'refused [] []' "$(jq -r '.leftover' <<<"$res") $(jq -c '.leftover_patches' <<<"$res") $(jq -c '.leftover_tracked' <<<"$res")"
else
  echo "  skip: python3 not on PATH (Corveil profile helpers)"
fi

echo "== local stack (Corveil profile) =="
LS="$SCRIPT_DIR/profiles/corveil-corveil/local_stack.sh"
LSD="$TMP/ls-run"
FB="$TMP/fakebin"
mkdir -p "$FB"
# A fake docker that answers only `context inspect` and `version`, and a fake curl that
# prints the config it got on stdin and logs its argv.
cat > "$FB/docker" <<'SH'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_LOG"
[[ "$1 $2" == "context inspect" ]] && { echo "${FAKE_DOCKER_EP:-unix:///var/run/docker.sock}"; exit 0; }
[[ "$1" == "version" ]] && { echo arm64; exit 0; }
exit 1
SH
cat > "$FB/curl" <<'SH'
#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_LOG"
cat
SH
chmod +x "$FB/docker" "$FB/curl"
export FAKE_LOG="$TMP/fake.log"
: > "$FAKE_LOG"
out=$(bash "$LS" identity --dir "$LSD" bogus); rc=$?
check "an unknown identity exits 2" "2" "$rc"
out=$(bash "$LS" status --dir "$LSD"); rc=$?
check "no stack yet exits 1" "1" "$rc"
mkdir -p "$LSD/local"
echo '{"url":"https://corveil.io","container":"crow-rt-pg-x"}' > "$LSD/local/stack.json"
out=$(bash "$LS" status --dir "$LSD"); rc=$?
check "a stack.json pointing anywhere but localhost is refused" "1" "$rc"
contains "says why" "$(jq -r '.message' <<<"$out")" "not http://localhost:PORT"
echo '{"url":"http://localhost:18001","container":"corveil-test-pg"}' > "$LSD/local/stack.json"
out=$(bash "$LS" status --dir "$LSD"); rc=$?
check "a container that isn't crow-rt-pg-* is refused" "1" "$rc"
# Another run folder's stack (same slug, different path) is never this one's.
echo '{"url":"http://localhost:18001","container":"crow-rt-pg-x-0123456789"}' > "$LSD/local/stack.json"
out=$(bash "$LS" status --dir "$LSD"); rc=$?
check "a stack.json naming another run folder's containers is refused" "1" "$rc"
contains "says why" "$(jq -r '.message' <<<"$out")" "another run folder"
RUNID=$(printf '%s' "$(cd "$LSD/local" && pwd)" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-10)
echo "{\"url\":\"http://localhost:18001\",\"container\":\"crow-rt-pg-x-$RUNID\"}" > "$LSD/local/stack.json"
mkdir -p "$LSD/local/jars"
printf '# Netscape HTTP Cookie File\n#HttpOnly_localhost\tFALSE\t/\tFALSE\t0\tcorveil_session\tTESTSESSIONVALUE\n' > "$LSD/local/jars/owner.txt"
out=$(PATH="$FB:$PATH" bash "$LS" curl --dir "$LSD" owner /api/keys -- -X GET); rc=$?
check "curl sends the session from an #HttpOnly_ jar line on stdin" '0 header = "Cookie: corveil_session=TESTSESSIONVALUE"' "$rc $out"
lacks "the session never reaches curl's argv" "$(cat "$FAKE_LOG")" "TESTSESSIONVALUE"
contains "the request goes to the local stack" "$(cat "$FAKE_LOG")" "-X GET http://localhost:18001/api/keys"
out=$(PATH="$FB:$PATH" bash "$LS" curl --dir "$LSD" member /api/keys); rc=$?
check "curl as an identity with no session exits 1" "1" "$rc"
out=$(bash "$LS" flag --dir "$LSD" owner "bad flag" on); rc=$?
check "a malformed flag name exits 2" "2" "$rc"
# up refuses a remote Docker before it builds anything.
if command -v git >/dev/null 2>&1; then
  LR="$TMP/ls-repo"
  git init -q "$LR" && echo x > "$LR/f" && git -C "$LR" add f && git -C "$LR" commit -q -m init && git -C "$LR" tag v9.9.9
  rm -f "$LSD/local/stack.json"
  out=$(PATH="$FB:$PATH" DOCKER_HOST=tcp://10.0.0.5:2375 bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR"); rc=$?
  check "up refuses a remote DOCKER_HOST" "1" "$rc"
  out=$(PATH="$FB:$PATH" FAKE_DOCKER_EP=ssh://ops@example.com bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR"); rc=$?
  check "up refuses a remote Docker context" "1 the current Docker context is not local (ssh://ops@example.com); switch to a local context" "$rc $(jq -r '.message' <<<"$out")"
  printf 'CORVEIL_WORKOS_API_KEY=sk_live_TESTTESTTEST\nCORVEIL_WORKOS_CLIENT_ID=client_TEST\n' > "$LSD/local/workos.env"
  chmod 600 "$LSD/local/workos.env"
  out=$(PATH="$FB:$PATH" bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR" --port 18997); rc=$?
  check "up refuses a live WorkOS key" "1" "$rc"
  lacks "and never prints it" "$out" "sk_live_TESTTESTTEST"
  check "the generated secrets file is private" "600" "$(stat -c '%a' "$LSD/local/secrets.env" 2>/dev/null || stat -f '%Lp' "$LSD/local/secrets.env")"
  lacks "the secrets never reach the output" "$out" "$(cut -d= -f2 "$LSD/local/secrets.env" | head -1)"
  # A live key however it is written: quoted, single-quoted, escaped, upper case.
  for v in '"sk_live_TESTTESTTEST"' "'sk_live_TESTTESTTEST'" 's\k_live_TESTTESTTEST' 'SK_LIVE_TESTTESTTEST'; do
    printf 'CORVEIL_WORKOS_API_KEY=%s\nCORVEIL_WORKOS_CLIENT_ID=client_TEST\n' "$v" > "$LSD/local/workos.env"
    chmod 600 "$LSD/local/workos.env"
    out=$(PATH="$FB:$PATH" bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR" --port 18997); rc=$?
    check "up refuses a live key written as $v" "1 workos" "$rc $(jq -r '.step' <<<"$out")"
    lacks "and never prints it ($v)" "$out" "TESTTESTTEST"
  done
  # Anything but a plain staging key is refused, quoted or not.
  for v in 'sk_test_TEST$(id)' '"sk_test_TEST" extra' 'pk_test_TEST'; do
    printf 'CORVEIL_WORKOS_API_KEY=%s\nCORVEIL_WORKOS_CLIENT_ID=client_TEST\n' "$v" > "$LSD/local/workos.env"
    out=$(PATH="$FB:$PATH" bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR" --port 18997); rc=$?
    check "up refuses a WorkOS key that isn't a plain sk_test_ key ($v)" "1 workos" "$rc $(jq -r '.step' <<<"$out")"
  done
  printf 'CORVEIL_WORKOS_API_KEY=sk_test_A\nCORVEIL_WORKOS_API_KEY=sk_test_B\nCORVEIL_WORKOS_CLIENT_ID=client_TEST\n' > "$LSD/local/workos.env"
  out=$(PATH="$FB:$PATH" bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR" --port 18997); rc=$?
  check "up refuses a repeated WorkOS key line" "1 workos" "$rc $(jq -r '.step' <<<"$out")"
  out=$(bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR" --pg-port 5432); rc=$?
  check "the database publishes no port: --pg-port is not a flag" "2" "$rc"
  out=$(bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR" --port nope); rc=$?
  check "a malformed --port exits 2" "2" "$rc"
  printf 'CORVEIL_WORKOS_API_KEY=sk_test_TESTTESTTEST\nCORVEIL_WORKOS_CLIENT_ID=client_TEST\n' > "$LSD/local/workos.env"
  chmod 644 "$LSD/local/workos.env"
  out=$(PATH="$FB:$PATH" bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR" --port 18997); rc=$?
  check "up refuses a WorkOS file others can read" "1" "$rc"
  printf 'CORVEIL_WORKOS_API_KEY=sk_test_TESTTESTTEST\nDATABASE_URL=postgres://prod\n' > "$LSD/local/workos.env"
  chmod 600 "$LSD/local/workos.env"
  out=$(PATH="$FB:$PATH" bash "$LS" up --dir "$LSD" --tag v9.9.9 --clone "$LR" --port 18997); rc=$?
  check "the WorkOS file may hold only the two WorkOS lines" "1" "$rc"
  out=$(PATH="$FB:$PATH" bash "$LS" up --dir "$LSD" --tag nope --clone "$LR"); rc=$?
  check "up with a tag the clone lacks exits 1" "1" "$rc"
fi
out=$(bash "$LS" down --dir "$TMP/ls-none"); rc=$?
check "down with no stack is a no-op" '0 no local stack' "$rc $(jq -r '.note' <<<"$out")"

echo "== sign-in, signed-in checks and the loopback probe (CROW-1776) =="
if command -v node >/dev/null 2>&1; then
  # A fake Playwright: the browser "signs in" at once, the identity URL answers
  # $FAKE_ME with $FAKE_ME_STATUS, and the context's state carries an app
  # session cookie plus an identity provider's cookie and storage.
  FPW="$TMP/fakepw"; mkdir -p "$FPW"
  cat > "$FPW/index.js" <<'JS'
const fs = require('fs');
function ctxFor(opts = {}) {
  return {
    request: { get: async () => {
      let signedIn = true;
      if (opts.storageState) signedIn = JSON.parse(fs.readFileSync(opts.storageState, 'utf8')).cookies.some(c => c.name === 'app_session');
      const status = signedIn ? Number(process.env.FAKE_ME_STATUS || 200) : 401;
      return { status: () => status, json: async () => JSON.parse(process.env.FAKE_ME || '{}') };
    } },
    newPage: async () => ({ goto: async () => {}, on: () => {} }),
    storageState: async () => ({
      cookies: [{ name: 'app_session', value: 'sess-TESTTESTTEST', domain: 'app.example.com', path: '/' },
                { name: 'idp', value: 'idp-cookie-SECRET', domain: '.idp.example.net', path: '/' }],
      origins: [{ origin: 'https://app.example.com', localStorage: [] },
                { origin: 'https://idp.example.net', localStorage: [{ name: 't', value: 'idp-storage-SECRET' }] }] }),
    addInitScript: async () => {}, route: async () => {}, close: async () => {},
  };
}
module.exports = { chromium: { launch: async o => {
  if (process.env.FAKE_LAUNCH_LOG) fs.appendFileSync(process.env.FAKE_LAUNCH_LOG, JSON.stringify(o || {}) + '\n');
  return { on: () => {}, newContext: async o => ctxFor(o), close: async () => {} };
} } };
JS
  SI="$TMP/si"; mkdir -p "$SI/cases"
  cat > "$SI/release.json" <<'JSON'
{"product": "Acme", "tag": "v2.4.0",
 "sign_in": {"url": "https://app.example.com/ui/", "identity_url": "https://app.example.com/auth/me",
             "fields": {"email": "user.email", "role": "user.role", "org_id": "user.org_id", "user_id": "user.id"}},
 "identities": {"admin": {"email": "admin@example.com", "org": "Acme, Inc."}, "member": {"email": "", "org": ""}}}
JSON
  ADMIN_ME='{"user":{"email":"Admin@example.com","role":"owner","org_id":"org-1","id":"u-1"}}'
  MEMBER_ME='{"user":{"email":"member@example.com","role":"member","org_id":"org-1","id":"u-2"}}'
  si() { PLAYWRIGHT_PATH="$FPW" rt sign-in --dir "$SI" "$@"; }

  out=$(FAKE_ME="$ADMIN_ME" FAKE_LAUNCH_LOG="$TMP/launch.log" si --identity admin --wait 5); rc=$?
  check "sign-in records the admin" "0 ok owner org-1" "$rc $(jq -r '[.status, .me.role, .me.org_id] | join(" ")' <<<"$out")"
  check "the browser is headed: the operator signs in" '{"headless":false}' "$(head -1 "$TMP/launch.log")"
  check "the state file is mode 600" "600" "$(stat -c '%a' "$SI/state/auth/admin.json" 2>/dev/null || stat -f '%Lp' "$SI/state/auth/admin.json")"
  check "its folder is mode 700" "700" "$(stat -c '%a' "$SI/state/auth" 2>/dev/null || stat -f '%Lp' "$SI/state/auth")"
  lacks "the session never reaches the output" "$out" "sess-TESTTESTTEST"
  lacks "nor release.json" "$(cat "$SI/release.json")" "sess-TESTTESTTEST"
  contains "the state holds the app's session" "$(cat "$SI/state/auth/admin.json")" "app_session"
  lacks "but not the identity provider's cookie" "$(cat "$SI/state/auth/admin.json")" "idp-cookie-SECRET"
  lacks "or its storage" "$(cat "$SI/state/auth/admin.json")" "idp-storage-SECRET"
  check "identities.admin keeps its window fields and gains the identity URL's" \
    '{"email":"Admin@example.com","org":"Acme, Inc.","org_id":"org-1","role":"owner","state":"state/auth/admin.json","user_id":"u-1","via":"playwright"}' \
    "$(jq -cS '.identities.admin | del(.checked_at)' "$SI/release.json")"

  out=$(FAKE_ME="$ADMIN_ME" si --identity member --email member@example.com --wait 5); rc=$?
  check "a member window signed in as the admin is refused" "1 deleted" "$rc $(jq -r '.state' <<<"$out")"
  contains "and says who it really is" "$(jq -r '.errors[0]' <<<"$out")" "signed in as Admin@example.com, not member@example.com"
  check "the wrong identity's state is deleted" "no" "$([[ -e "$SI/state/auth/member.json" ]] && echo yes || echo no)"
  check "and nothing is recorded" '{"email":"","org":""}' "$(jq -c '.identities.member' "$SI/release.json")"
  lacks "a refusal never prints the session" "$out" "sess-TESTTESTTEST"

  out=$(FAKE_ME="$MEMBER_ME" si --identity member --wait 5); rc=$?
  check "the member needs an expected email" "2" "$rc"
  out=$(FAKE_ME="$ADMIN_ME" si --identity member --email ADMIN@example.com --wait 5); rc=$?
  check "the member can't be the admin's account" "2" "$rc"
  out=$(FAKE_ME="$MEMBER_ME" si --identity member --email member@example.com --wait 5); rc=$?
  check "the member signs in" "0 member u-2" "$rc $(jq -r '[.me.role, .me.user_id] | join(" ")' <<<"$out")"
  jq '.identities.member.org_id = "org-9"' "$SI/release.json" > "$TMP/si.json" && mv "$TMP/si.json" "$SI/release.json"
  out=$(FAKE_ME="$MEMBER_ME" si --identity member --wait 5); rc=$?
  check "a different org than recorded is refused" "1" "$rc"
  contains "naming both orgs" "$(jq -r '.errors[0]' <<<"$out")" "in org org-1, not the recorded org-9"
  jq '.identities.member.org_id = "org-1"' "$SI/release.json" > "$TMP/si.json" && mv "$TMP/si.json" "$SI/release.json"
  out=$(FAKE_ME="$MEMBER_ME" si --identity member --wait 5); rc=$?
  check "the recorded email is the expectation on a re-sign-in" "0" "$rc"
  out=$(FAKE_ME="$MEMBER_ME" FAKE_ME_STATUS=401 si --identity member --wait 1); rc=$?
  check "nobody signed in in time exits 2" "2 nobody signed in within 1 s" "$rc $(jq -r '.message' <<<"$out")"
  out=$(si --identity staff); rc=$?
  check "only admin and member" "2" "$rc"
  out=$(rt sign-in --dir "$SI" --identity admin); rc=$?
  check "sign-in needs PLAYWRIGHT_PATH" "2" "$rc"
  d=$(mktemp -d "$TMP/si-noid.XXXXXX"); jq 'del(.sign_in.identity_url)' "$SI/release.json" > "$d/release.json"
  out=$(PLAYWRIGHT_PATH="$FPW" rt sign-in --dir "$d" --identity admin); rc=$?
  check "sign-in needs the profile's identity URL" "2" "$rc"

  # Signed-in checks: newCtx({identity}) re-reads the identity URL first.
  cat > "$TMP/ctx.cjs" <<JS
const H = require('$SCRIPT_DIR/scripts/pw_harness.cjs');
(async () => {
  const h = await H.start('$TMP/pwout', { run: '$SI' });
  const r = {};
  for (const id of ['admin', 'member']) { const s = await h.newCtx({ identity: id }); r[id] = { ok: s.ok, me: s.me && s.me.email, waiting: s.waiting, reason: s.reason }; }
  try { await h.newCtx({ allowWrites: { case: 'w1' } }); r.write = 'allowed'; } catch (e) { r.write = e.message; }
  console.log(JSON.stringify(r));
})();
JS
  out=$(PLAYWRIGHT_PATH="$FPW" FAKE_ME="$ADMIN_ME" node "$TMP/ctx.cjs" | tail -1)
  check "a live admin state opens a context" "true Admin@example.com" "$(jq -r '[.admin.ok, .admin.me] | join(" ")' <<<"$out")"
  check "a state signed in as someone else waits on the operator, not a fail" "false operator open" \
    "$(jq -r '[.member.ok, .member.waiting.waiting_on, .member.waiting.verdict] | join(" ")' <<<"$out")"
  contains "with the sign-in as the next step" "$(jq -r '.member.waiting.next' <<<"$out")" "sign-in --dir $SI --identity member"
  contains "a prod-write opt-out needs the case" "$(jq -r '.write' <<<"$out")" "no case w1"
  out=$(PLAYWRIGHT_PATH="$FPW" FAKE_ME="$ADMIN_ME" FAKE_ME_STATUS=401 node "$TMP/ctx.cjs" | tail -1)
  check "an expired state waits on the operator" "false operator" "$(jq -r '[.admin.ok, .admin.waiting.waiting_on] | join(" ")' <<<"$out")"
  contains "and says it expired" "$(jq -r '.admin.reason' <<<"$out")" "has expired (the identity URL answered 401)"
  out=$(PLAYWRIGHT_PATH="$FPW" FAKE_ME='{"user":{"email":"admin@example.com","role":"owner","org_id":"org-2","id":"u-1"}}' node "$TMP/ctx.cjs" | tail -1)
  check "a live admin session switched to another org waits on the operator" "false operator" "$(jq -r '[.admin.ok, .admin.waiting.waiting_on] | join(" ")' <<<"$out")"
  contains "naming both orgs" "$(jq -r '.admin.reason' <<<"$out")" "is in org org-2, not the recorded org-1"
  printf '[{"id":"w1","checks":[{"expect":0,"how":"browser-auth","needs":"prod-write"}]}]' > "$SI/cases/ui.json"
  out=$(PLAYWRIGHT_PATH="$FPW" FAKE_ME="$ADMIN_ME" node "$TMP/ctx.cjs" | tail -1)
  contains "and an approved prod-write line" "$(jq -r '.write' <<<"$out")" "has no approved prod-write line"
  printf 'prod writes: no (2026-12-18 10:00)\n' > "$SI/approvals.md"
  out=$(PLAYWRIGHT_PATH="$FPW" FAKE_ME="$ADMIN_ME" node "$TMP/ctx.cjs" | tail -1)
  contains "a declined prod-write line doesn't count" "$(jq -r '.write' <<<"$out")" "has no approved prod-write line"
  printf 'prod writes: yes, TEST keys and roles, deleted after (2026-12-18 10:00)\n' > "$SI/approvals.md"
  out=$(PLAYWRIGHT_PATH="$FPW" FAKE_ME="$ADMIN_ME" node "$TMP/ctx.cjs" | tail -1)
  check "an approved prod-write case may send its writes" "allowed" "$(jq -r '.write' <<<"$out")"
  # Once Crow has a record of the release, only its card counts.
  ctx_write() { PLAYWRIGHT_PATH="$FPW" FAKE_ME="$ADMIN_ME" node "$TMP/ctx.cjs" | tail -1 | jq -r '.write'; }
  echo '{"planned": true}' > "$SI/record.json"
  contains "with a record, the chat list no longer counts" "$(ctx_write)" "run tests.sh card first"
  echo '{"may_run": []}' > "$SI/card.json"
  contains "nor a case the card doesn't approve" "$(ctx_write)" "w1 is not approved on the release's card"
  echo '{"may_run": ["w1"]}' > "$SI/card.json"
  check "one the card approves may" "allowed" "$(ctx_write)"
  rm "$SI/record.json" "$SI/card.json"

  out=$(rt sign-out --dir "$SI"); rc=$?
  check "sign-out deletes every saved sign-in" '0 ["admin","member"] no' "$rc $(jq -c '.removed' <<<"$out") $([[ -e "$SI/state/auth" ]] && echo yes || echo no)"
  check "and release.json no longer points at them" "0" "$(jq '[.identities[] | objects | select(has("state"))] | length' "$SI/release.json")"
  out=$(rt sign-out --dir "$SI"); rc=$?
  check "a second sign-out is a no-op" "0 []" "$rc $(jq -c '.removed' <<<"$out")"

  out=$(rt loopback-probe --dir "$SI" --port 80); rc=$?
  check "loopback-probe refuses a privileged port" "2" "$rc"
  out=$(rt loopback-probe --dir "$SI" --port 18931 --wait 1); rc=$?
  if [[ "$(jq -r '.message // ""' <<<"$out")" == *"cannot listen"* ]]; then
    echo "  skip: no local port binding here (the sandbox); loopback hits not tested"
  else
    check "an unreached probe exits 1 and says so" "1 false" "$rc $(jq -r '.reached' <<<"$out")"
    contains "and routes loopback sign-ins elsewhere" "$(jq -r '.route' <<<"$out")" "not on this machine"
    rt loopback-probe --dir "$SI" --port 18932 --wait 20 > "$TMP/probe.out" & ppid=$!
    for _ in $(seq 1 50); do [[ "$(jq -r '.url // ""' "$SI/loopback/probe.json" 2>/dev/null)" == *18932* ]] && break; sleep 0.1; done
    purl=$(jq -r '.url' "$SI/loopback/probe.json")
    for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:18932/nope" && break; sleep 0.1; done
    check "another path is not a hit" "404" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:18932/rt-probe/0000")"
    curl -s -A 'probe-test-agent' -o /dev/null "$purl"
    wait "$ppid"; rc=$?
    check "the nonce URL is a hit" "0 true probe-test-agent" "$rc $(jq -r '[.reached, .hits[0].user_agent] | join(" ")' "$TMP/probe.out")"
    check "and is saved under its label" "true" "$(jq -r '.reached' "$SI/loopback/chrome.json")"
    # One URL per window: the probe stays up until every window has opened its own.
    rt loopback-probe --dir "$SI" --port 18933 --windows admin,member --wait 20 > "$TMP/probe2.out" & ppid=$!
    for _ in $(seq 1 50); do [[ "$(jq -r '.url // ""' "$SI/loopback/probe.json" 2>/dev/null)" == *18933* ]] && break; sleep 0.1; done
    check "probe.json gives each window its URL" "admin member" "$(jq -r '.urls | keys | join(" ")' "$SI/loopback/probe.json")"
    purl=$(jq -r '.url' "$SI/loopback/probe.json")
    for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:18933/nope" && break; sleep 0.1; done
    check "a label not asked for is not a hit" "404" "$(curl -s -o /dev/null -w '%{http_code}' "$purl/staff")"
    check "the first window reaches it" "200" "$(curl -s -o /dev/null -w '%{http_code}' "$purl/admin")"
    check "and the port is still open for the second" "200" "$(curl -s -o /dev/null -w '%{http_code}' "$purl/member")"
    wait "$ppid"; rc=$?
    check "both windows reached" '0 true {"admin":true,"member":true}' "$rc $(jq -r '.reached' "$TMP/probe2.out") $(jq -c '.windows' "$TMP/probe2.out")"
    rt loopback-probe --dir "$SI" --port 18934 --windows admin,member --wait 2 > "$TMP/probe3.out" & ppid=$!
    for _ in $(seq 1 50); do [[ "$(jq -r '.url // ""' "$SI/loopback/probe.json" 2>/dev/null)" == *18934* ]] && break; sleep 0.1; done
    purl=$(jq -r '.url' "$SI/loopback/probe.json")
    for _ in $(seq 1 50); do curl -s -o /dev/null "$purl/admin" && break; sleep 0.1; done
    wait "$ppid"; rc=$?
    check "a window that never opened its URL is named" '1 {"admin":true,"member":false}' "$rc $(jq -c '.windows' "$TMP/probe3.out")"
    contains "and routed elsewhere" "$(jq -r '.route' "$TMP/probe3.out")" "not reached by member"
  fi
else
  echo "  skip: node is not on PATH"
fi

echo "== ops checks: fields, baselines, the when schedule, re-checks (CROW-1777) =="
O="$TMP/ops"
mkdir -p "$O/cases" "$O/prs" "$O/fake"
echo '61' > "$O/prs/list.txt"
cat > "$O/release.json" <<'JSON'
{"repo": "acme/api", "tag": "v2.5.0", "prev_tag": "v2.4.0", "deploy_at": "2026-12-16T14:00:00Z",
 "section_order": ["Ops"], "ops": {"signin": "aws sso login --profile acme-ro"}}
JSON
ops_cases() { # ops_cases <drops query> → cases/ops.json
  jq -n --arg q "$1" '[
   {id: "commit-warn", area: "Ops", title: "Commit warnings stop", prs: [61], what_changed: "x", steps: ["s"],
    expected: ["Commit warnings drop to 0", "The daily purge logs prompts_cleared", "The weekly page renders"],
    checks: [{expect: 0, how: "ops", needs: "ops", query: $q, log_groups: ["/ecs/api"], trend: "drops", when: "deploy+1d"},
             {expect: 1, how: "ops", needs: "ops", query: "filter @message like /prompts_cleared/", log_groups: ["/ecs/workers"], trend: "present", when: "deploy+3d"},
             {expect: 2, how: "api", needs: "auth-read", when: "deploy+7d"}]},
   {id: "weekly-page", area: "Ops", title: "Weekly page", prs: [61], what_changed: "x", steps: ["s"], expected: ["It renders"],
    checks: [{expect: 0, how: "api", needs: "auth-read", when: "deploy+7d"}]},
   {id: "now-case", area: "Ops", title: "Runs now", prs: [61], what_changed: "x", steps: ["s"], expected: ["ok"],
    checks: [{expect: 0, how: "public", needs: "none"}]}]' > "$O/cases/ops.json"
}
ops_cases 'filter @message like /commit warning/'
# The fake runner: 700 matches in any window ending at the deploy, then
# FAKE_AFTER (commit warnings) or 3 (anything else) after it; a query with
# NEVER in it matches nothing; an "expired" file is an expired sign-in.
cat > "$O/fake/runner" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_OPS/calls"
[[ -f "$FAKE_OPS/expired" ]] && { echo '{"status":"access","message":"SSO token expired"}'; exit 3; }
while [[ $# -gt 0 ]]; do case "$1" in --end) e=$2; shift 2 ;; --query-file) q=$(cat "$2"); shift 2 ;; *) shift ;; esac; done
if [[ "$q" == *NEVER* ]]; then n=0
elif [[ "$e" == "2026-12-16T14:00:00Z" ]]; then n=700
elif [[ "$q" == *commit* ]]; then n=${FAKE_AFTER:-0}
else n=3; fi
echo "{\"status\":\"ok\",\"count\":$n}"
SH
cat > "$O/fake/crow" <<'SH'
#!/usr/bin/env bash
echo "crow $*" >> "$FAKE_OPS/crow-calls" # nothing here has a record, so nothing asks Crow
exit 1
SH
chmod +x "$O/fake/runner" "$O/fake/crow"
export FAKE_OPS="$O/fake"
ort() { CROW_BIN="$O/fake/crow" rt "$@" --dir "$O"; }
orun() { ort "$@" --runner "$O/fake/runner"; }

out=$(ort check-cases); rc=$?
check "ops checks with query, trend and when validate" "0" "$rc"
contains "an ops check with no baseline yet is a warning" "$out" 'commit-warn): expected[0]: no pre-deploy baseline for this query yet'
check "routing counts ops as a how" "2" "$(jq -r '.routing.how.ops' <<<"$out")"

cp "$O/cases/ops.json" "$TMP/ops-good.json"
jq '.[0].checks[0] |= del(.query)' "$TMP/ops-good.json" > "$O/cases/ops.json"
out=$(ort check-cases); rc=$?
check "an ops check with no query fails check-cases" "1" "$rc"
contains "  …and says it needs a query" "$out" 'an ops check needs a query'
jq '.[0].checks[0].when = "tomorrow" | .[0].checks[1] |= del(.trend) | .[0].checks[0].needs = "auth-read" | .[0].checks[0].baseline = "1w"' "$TMP/ops-good.json" > "$O/cases/ops.json"
out=$(ort check-cases); rc=$?
check "a bad when, a missing trend, the wrong needs and a bad baseline fail" "1" "$rc"
contains "  …when" "$out" 'when must be deploy or deploy+Nd'
contains "  …trend" "$out" 'an ops check needs trend'
contains "  …needs" "$out" 'how ops goes with needs ops'
contains "  …baseline" "$out" 'baseline must be Nd'
jq '.[0].checks += [{expect: 0, how: "ops", needs: "ops", query: "x", trend: "drops", when: "deploy"}]' "$TMP/ops-good.json" > "$O/cases/ops.json"
out=$(ort check-cases); rc=$?
check "two ops checks on one expected result fail" "1 true" "$rc $(jq '[.errors[] | contains("more than one ops check")] | any' <<<"$out")"
jq '.[1].checks[0] = {expect: 0, how: "env", needs: "ops"}' "$TMP/ops-good.json" > "$O/cases/ops.json"
out=$(ort check-cases); rc=$?
contains "needs ops routed env is a warning to route it how ops" "$(jq -r '.warnings[]' <<<"$out")" 'needs ops but is routed "env"'
cp "$TMP/ops-good.json" "$O/cases/ops.json"
jq 'del(.deploy_at)' "$O/release.json" > "$TMP/rel-nodeploy.json"; cp "$O/release.json" "$TMP/rel-ops.json"; cp "$TMP/rel-nodeploy.json" "$O/release.json"
out=$(ort check-cases)
contains "with no deploy_at, check-cases says ops and when need it" "$out" 'release.json has no deploy_at'
out=$(orun ops-baseline); rc=$?
check "ops-baseline refuses without deploy_at" "2" "$rc"
cp "$TMP/rel-ops.json" "$O/release.json"

# Baselines: the zero-baseline routing error.
ops_cases 'filter NEVER matches'
out=$(orun ops-baseline --now 2026-12-16T15:00:00Z); rc=$?
check "ops-baseline exits 1 on a drops query that matched nothing before the deploy" "1" "$rc"
check "  …and names it" '["commit-warn#0"]' "$(jq -c '.zero_drops' <<<"$out")"
check "  …counting over the 7 days before the deploy" "--start 2026-12-09T14:00:00Z --end 2026-12-16T14:00:00Z" \
  "$(head -1 "$FAKE_OPS/calls" | cut -d' ' -f1-4)"
contains "  …with the check's log groups" "$(head -1 "$FAKE_OPS/calls")" '--log-group /ecs/api'
check "  …and records every count" "0 700" "$(jq -r '[.checks["commit-warn#0"].count, .checks["commit-warn#1"].count] | join(" ")' "$O/ops/baseline.json")"
out=$(ort check-cases); rc=$?
check "check-cases rejects a drops check whose baseline is 0" "1" "$rc"
contains "  …as a routing error" "$out" 'the query matched nothing in the 7 days before the deploy'
ops_cases 'filter @message like /commit warning/'
out=$(ort check-cases); rc=$?
check "a changed query makes the zero baseline stale, not an error" "0" "$rc"
contains "  …but it needs a baseline again" "$out" 'commit-warn): expected[0]: no pre-deploy baseline'
: > "$FAKE_OPS/calls"
out=$(orun ops-baseline --now 2026-12-16T15:00:00Z); rc=$?
check "ops-baseline runs only the stale query and keeps the current one" "0 1 1" "$rc $(jq -r '"\(.ran) \(.kept)"' <<<"$out")"
check "  …100 a day over 700 in 7 days" "100" "$(jq -r '.checks["commit-warn#0"].per_day' "$O/ops/baseline.json")"
out=$(ort check-cases); rc=$?
check "with current baselines, check-cases is clean" "0 0" "$rc $(jq '.warnings | length' <<<"$out")"
touch "$FAKE_OPS/expired"
out=$(orun ops-baseline --refresh --now 2026-12-16T15:00:00Z); rc=$?
check "an expired sign-in during ops-baseline exits 1 with the sign-in step" "1 aws sso login --profile acme-ro" "$rc $(jq -r '.access.next' <<<"$out")"
rm -f "$FAKE_OPS/expired"
out=$(orun ops-baseline --refresh --now 2026-12-16T15:00:00Z)
check "ops-baseline --refresh takes every baseline again" "2" "$(jq -r '.ran' <<<"$out")"

# The when schedule.
out=$(ort due --now 2026-12-16T15:00:00Z)
check "an hour after the deploy nothing timed is due" "0 4" "$(jq -r '"\(.due | length) \(.later | length)"' <<<"$out")"
check "  …the next date is deploy+1d" "2026-12-17T14:00:00Z" "$(jq -r '.next_at' <<<"$out")"
out=$(ort due --now 2026-12-19T15:00:00Z)
check "on day 3 the +1d and +3d checks are due, the +7d ones are not" '["commit-warn#0","commit-warn#1"] ["commit-warn#2","weekly-page#0"]' \
  "$(jq -c '[.due[].key]' <<<"$out") $(jq -c '[.later[].key]' <<<"$out")"
out=$(ort due --now 2026-12-17)
check "a --now that is not a UTC time exits 2" "2" "$(ort due --now 2026-12-17 >/dev/null; echo $?)"

# Tally and merge: a case that only waits for a date waits on time.
mkdir -p "$O/dbdump/results"
out=$(ort tally --now 2026-12-16T15:00:00Z)
check "a case not run yet whose checks all wait for a date waits on time, with the date" "deploy+7d (2026-12-23): expected[0]" \
  "$(jq -r '.waiting.time[] | select(.id == "weekly-page") | .next' <<<"$out")"
check "  …and one that can run now waits on the agent" "agent" "$(jq -r '[.open[] | select(.id == "now-case")][0].waiting_on' <<<"$out")"
out=$(ort tally --now 2026-12-24T15:00:00Z)
check "once its date has come it waits on the agent" "agent" "$(jq -r '[.open[] | select(.id == "weekly-page")][0].waiting_on' <<<"$out")"

# Re-checks: not due yet, then an expired sign-in, then the runs.
out=$(orun ops-run --now 2026-12-16T15:00:00Z)
check "ops-run before deploy+1d runs nothing and writes no source" "0 null" "$(jq -r '"\(.ran) \(.source)"' <<<"$out")"
touch "$FAKE_OPS/expired"
out=$(orun ops-run --now 2026-12-17T15:00:00Z)
check "an expired sign-in is waiting_on access with the sign-in step, not a fail" "0 []" "$(jq -c '.ran, .fail' <<<"$out" | tr '\n' ' ' | sed 's/ $//')"
src="$O/auto/ops-2026-12-17.json"
check "  …in the day's source" "open access aws sso login --profile acme-ro" \
  "$(jq -r '.results["commit-warn"] | "\(.verdict) \(.waiting_on) \(.next)"' "$src")"
rm -f "$FAKE_OPS/expired"
out=$(FAKE_AFTER=5 orun ops-run --now 2026-12-17T15:00:00Z)
check "5 matches after the deploy on a drops check is a fail" '["commit-warn#0"]' "$(jq -c '[.fail[].key]' <<<"$out")"
out=$(orun ops-run --now 2026-12-17T16:00:00Z)
check "a check already run is not run again" "0" "$(jq -r '.ran' <<<"$out")"
out=$(FAKE_AFTER=0 orun ops-run --rerun --now 2026-12-17T16:00:00Z)
check "--rerun runs it again: 0 after the deploy passes" '["commit-warn#0"]' "$(jq -c '.pass' <<<"$out")"
check "the source carries the Runs (… ops) prefix" "Runs (2026-12-17, ops):" "$(jq -r '.prefix' "$src")"
check "  …the pass, what it covered, and the next date it waits for" "pass [0] time deploy+3d (2026-12-19): expected[1]" \
  "$(jq -r '.results["commit-warn"] | "\(.verdict) \(.covered | tojson) \(.waiting_on) \(.next)"' "$src")"
contains "  …with both counts in the evidence" "$(jq -r '.results["commit-warn"].evidence[0]' "$src")" '0 matches from 2026-12-16T14:00:00Z to 2026-12-17T16:00:00Z (0 a day) against 700 in the 7 days before the deploy (100 a day)'
out=$(ort merge --now 2026-12-17T16:00:00Z)
check "merge keeps the case open on time until the rest is covered" "time deploy+3d (2026-12-19): expected[1]" \
  "$(jq -r '.results[] | select(.id == "commit-warn") | "\(.waiting_on) \(.next)"' <<<"$out")"

# What a daily job of the older skill has left to do.
orun ops-run --now 2026-12-19T15:00:00Z >/dev/null
out=$(ort ops-left --now 2026-12-19T15:00:00Z)
check "ops-left names the +7d checks, with the next date" '["commit-warn#2","weekly-page#0"] 2026-12-23T14:00:00Z' "$(jq -r '"\([.left[].key]) \(.next_at)"' <<<"$out")"
check "  …and saves that for Crow" '["commit-warn#2","weekly-page#0"]' "$(jq -c '[.left[].key]' "$O/ops/left.json")"
out=$(ort ops-left --now 2026-12-23T15:00:00Z)
check "a check that is due and has not run is left, whatever runs it" '["commit-warn#2","weekly-page#0"]' "$(jq -c '[.left[].key]' <<<"$out")"
echo '{"prefix": "Runs (2026-12-23, timed):", "date": "2026-12-23", "results": {"commit-warn": {"verdict": "pass", "covered": [2], "evidence": ["it renders"]}, "weekly-page": {"verdict": "pass", "covered": [0], "evidence": ["it renders"]}}}' > "$O/auto/timed-2026-12-23.json"
out=$(ort ops-left --now 2026-12-23T15:00:00Z)
check "once they have run, nothing is" '[] [] every check has run: Crow removes the daily job' "$(jq -r '"\(.left) \(.left_out) \(.note)"' <<<"$out")"
check "  …which is what Crow looks for" '[]' "$(jq -c '.left' "$O/ops/left.json")"
rm "$O/auto/timed-2026-12-23.json"; mkdir -p "$TMP/keep"; cp -R "$O/dbdump" "$TMP/keep/"
for c in commit-warn weekly-page; do echo '{"status": "skip", "note": "n", "status_by": "u1"}' > "$O/dbdump/results/$c.json"; done
out=$(ort ops-left --now 2026-12-24T15:00:00Z)
check "with no record, a case skipped on the page isn't left either, and is named" '[] ["commit-warn#2","weekly-page#0"] it is skipped' "$(jq -r '"\(.left) \([.left_out[].key]) \([.left_out[].why] | unique | join(","))"' <<<"$out")"
: > "$FAKE_OPS/calls"; out=$(orun ops-run --rerun --now 2026-12-24T15:00:00Z)
check "  …nor is it queried" "0 0" "$(grep -c . "$FAKE_OPS/calls") $(jq '.ran' <<<"$out")"
rm -rf "$O/dbdump"; cp -R "$TMP/keep/dbdump" "$O/dbdump"
out=$(ort merge --now 2026-12-23T15:00:00Z)
check "a wait for a date that has come goes back to the agent in merge" "agent" \
  "$(jq -r '.results[] | select(.id == "commit-warn") | .waiting_on' <<<"$out")"
for old in ops-job ops-finish; do
  ort $old >/dev/null; check "$old is gone: no daily job is registered or deleted here" "2" "$?"
done
check "  …and Crow was never called" "0" "$(cat "$FAKE_OPS/crow-calls" 2>/dev/null | grep -c .)"

# Review of #1782: a sub-day window is never scaled up to a daily rate, and rate
# trends wait for a full day.
O2="$TMP/ops2"
mkdir -p "$O2/cases" "$O2/prs" "$O2/dbdump/results"
echo '61' > "$O2/prs/list.txt"
cp "$O/release.json" "$O2/release.json"
jq -n '[{id: "bands", area: "Ops", title: "bands AS drops", prs: [61], what_changed: "x", steps: ["s"],
         expected: ["4 or fewer a day after the deploy", "Requests keep flowing"],
         checks: [{expect: 0, how: "ops", needs: "ops", query: "filter @message like /commit bands AS/", trend: "drops", limit: 4, when: "deploy"},
                  {expect: 1, how: "ops", needs: "ops", query: "filter @message like /request/", trend: "steady", when: "deploy"}]}]' > "$O2/cases/ops.json"
o2() { CROW_BIN="$O/fake/crow" rt "$@" --dir "$O2"; }
o2 ops-baseline --runner "$O/fake/runner" --now 2026-12-16T15:00:00Z >/dev/null
out=$(FAKE_AFTER=1 o2 ops-run --runner "$O/fake/runner" --now 2026-12-16T15:00:00Z)
check "1 match in the first hour on a limit-4 drops check passes: under a day counts as a day" '["bands#0"] []' \
  "$(jq -c '.pass' <<<"$out") $(jq -c '[.fail[].key]' <<<"$out")"
contains "  …recorded as 1 a day, not 24" "$(jq -r '.results.bands.evidence[0]' "$O2/auto/ops-2026-12-16.json")" '1 matches from 2026-12-16T14:00:00Z to 2026-12-16T15:00:00Z (1 a day)'
out=$(FAKE_AFTER=5 o2 ops-run --rerun --runner "$O/fake/runner" --now 2026-12-16T15:00:00Z)
check "5 matches in the first hour already break a limit of 4 a day" '["bands#0"]' "$(jq -c '[.fail[].key]' <<<"$out")"
check "a steady check with when deploy is not due before deploy+1d" "bands#1 2026-12-17T14:00:00Z" \
  "$(jq -r '.later[0] | "\(.key) \(.due_at)"' <<<"$out")"
out=$(o2 due --now 2026-12-17T15:00:00Z)
check "  …and is due after it" '["bands#1"]' "$(jq -c '[.due[] | select(.state == "due") | .key]' <<<"$out")"

# Review of #1782, round 2: a case with a check that can run now (no when)
# is not parked on time by the day's ops source.
O3="$TMP/ops3"
mkdir -p "$O3/cases" "$O3/prs" "$O3/dbdump/results"
echo '61' > "$O3/prs/list.txt"
cp "$O/release.json" "$O3/release.json"
jq -n '[{id: "mixed", area: "Ops", title: "UI and two ops reads", prs: [61], what_changed: "x", steps: ["s"],
         expected: ["The banner shows", "Commit warnings drop", "The purge logs"],
         checks: [{expect: 0, how: "browser-auth", needs: "auth-read"},
                  {expect: 1, how: "ops", needs: "ops", query: "filter @message like /commit mixed/", trend: "drops", when: "deploy+1d"},
                  {expect: 2, how: "ops", needs: "ops", query: "filter @message like /purge/", trend: "present", when: "deploy+7d"}]}]' > "$O3/cases/ops.json"
o3() { CROW_BIN="$O/fake/crow" rt "$@" --dir "$O3"; }
o3 ops-baseline --runner "$O/fake/runner" --now 2026-12-16T15:00:00Z >/dev/null
FAKE_AFTER=0 o3 ops-run --runner "$O/fake/runner" --now 2026-12-17T15:00:00Z >/dev/null
check "a pass with a check that can run now carries no time wait in the day's source" "pass null" \
  "$(jq -r '.results.mixed | "\(.verdict) \(.waiting_on)"' "$O3/auto/ops-2026-12-17.json")"
out=$(o3 merge --now 2026-12-17T15:00:00Z)
check "  …so merge says the agent covers expected[0], not time until +7d" "agent cover expected[0], expected[2]" \
  "$(jq -r '.results[0] | "\(.waiting_on) \(.next)"' <<<"$out")"
jq '.[0].checks[0].when = "deploy+3d"' "$O3/cases/ops.json" > "$TMP/o3.json" && cp "$TMP/o3.json" "$O3/cases/ops.json"
FAKE_AFTER=0 o3 ops-run --rerun --runner "$O/fake/runner" --now 2026-12-17T15:00:00Z >/dev/null
check "when every check left waits for a date, it waits on time until the soonest" "time deploy+3d (2026-12-19): expected[0]" \
  "$(jq -r '.results.mixed | "\(.waiting_on) \(.next)"' "$O3/auto/ops-2026-12-17.json")"

# Review of #1782, round 3: a timed check that isn't an ops query is due
# once, then done once a source dated on or after its day covers it.
O4="$TMP/ops4"
mkdir -p "$O4/cases" "$O4/prs" "$O4/auto"
echo '61' > "$O4/prs/list.txt"
cp "$O/release.json" "$O4/release.json"
jq -n '[{id: "mixed", area: "Ops", title: "API page and an ops read", prs: [61], what_changed: "x", steps: ["s"],
         expected: ["The weekly page renders", "The purge logs"],
         checks: [{expect: 0, how: "api", needs: "auth-read", when: "deploy+1d"},
                  {expect: 1, how: "ops", needs: "ops", query: "filter @message like /purge/", trend: "present", when: "deploy+7d"}]}]' > "$O4/cases/ops.json"
o4() { CROW_BIN="$O/fake/crow" rt "$@" --dir "$O4"; }
out=$(o4 due --now 2026-12-17T15:00:00Z)
check "a non-ops timed check is due on its day" '["mixed#0"]' "$(jq -c '[.due[].key]' <<<"$out")"
echo '{"prefix": "Runs (2026-12-16, API/CLI):", "date": "2026-12-16", "results": {"mixed": {"verdict": "open", "covered": [0], "evidence": ["too early"], "waiting_on": "time", "next": "+7d"}}}' > "$O4/auto/tier3.json"
out=$(o4 due --now 2026-12-17T15:00:00Z)
check "  …a source dated before its day doesn't count" '["mixed#0"]' "$(jq -c '[.due[].key]' <<<"$out")"
echo '{"prefix": "Runs (2026-12-17, timed):", "date": "2026-12-17", "results": {"mixed": {"verdict": "pass", "covered": [0], "evidence": ["the page renders"], "waiting_on": "time", "next": "+7d"}}}' > "$O4/auto/timed-2026-12-17.json"
out=$(o4 due --now 2026-12-18T15:00:00Z)
check "  …once a source on its day covers it, it is done, not due again" '[] ["mixed#0"]' "$(jq -c '[.due[].key]' <<<"$out") $(jq -c '[.done[].key]' <<<"$out")"
out=$(o4 ops-run --runner "$O/fake/runner" --now 2026-12-19T15:00:00Z)
check "  …so ops-run lists no other due check on a later day" "[]" "$(jq -c '.due_other' <<<"$out")"
out=$(o4 ops-left --now 2026-12-23T15:00:00Z)
check "  …and a due ops check is left until it runs" '["mixed#1"]' "$(jq -c '[.left[].key]' <<<"$out")"

# An ops check of a release with a record runs only while the card lets its
# case run (crow#2020, review round 5): nobody watches days later. And only in the
# session that Crow started for it (crow#2021), which is $ME here.
echo "== ops checks and the card =="
export FAKE_CROW_DB="$TMP/crow.json"
G5="$TMP/ops5"; mkdir -p "$G5/fake"; cp "$O/fake/runner" "$G5/fake/runner"
ME=AAAAAAAA-0000-0000-0000-000000000001
READS='Read-only checks: Docs'; WRITE='Write, then read the log (writes)'
db5() { jq "$@" "$FAKE_CROW_DB" > "$TMP/x" && mv "$TMP/x" "$FAKE_CROW_DB"; }
g5() { CROW_SESSION_ID="${ME5:-$ME}" CROW_BIN="$SCRIPT_DIR/fake_crow.sh" rt "$@" --dir "$G5"; }
# mine [session]: Crow started it for what is open. due5: Crow's own clock.
due5() { db5 --arg d "$1" '.release.later |= map(.due_at = $d)'; }
mine() { db5 --arg s "${1:-$ME}" '.release.later |= map(if .result == null then .session = $s | .state = "running" else . end)'; }
q5() { : > "$FAKE_OPS/calls"; g5 "$@" --runner "$G5/fake/runner" --now "${AT5:-2026-12-17T15:00:00Z}"; }
queried() { grep -c . "$FAKE_OPS/calls" || true; }
fresh5() { # a live release: two cases that read a log, one that writes first
  rm -rf "$G5/ops" "$G5/auto" "$G5/dbdump" "$G5/card.json" "$FAKE_CROW_DB.log"; mkdir -p "$G5/cases"
  jq -n '{approved: {}, changes: {}, list: [], release: {id: "acme/api@v2.5.0", tests: [], holds: [], questions: [], stopped: null, watch: {state: "live", since: "2026-12-16T14:00:00Z"}, card: {approvals: {offers: [], given: [], stopped: null}}}}' > "$FAKE_CROW_DB"
  echo '{"planned": true, "id": "acme/api@v2.5.0", "changes": [{"id": "#61", "pr": 61}]}' > "$G5/record.json"
  cp "$O/release.json" "$G5/release.json"
  jq -n 'def ops($e; $w): {expect: $e, how: "ops", needs: "ops", query: "filter @message like /purge/", log_groups: ["/ecs/api"], trend: "present", when: $w};
    def c($id; $area; $t): {id: $id, area: $area, title: $t, prs: [61], what_changed: "x", steps: ["s"]};
    [ c("purge"; "Docs"; "The purge logs") + {expected: ["It logs", "The page shows it"], checks: [ops(0; "deploy+1d"), {expect: 1, how: "api", needs: "auth-read", when: "deploy+1d"}]},
      c("weekly"; "Docs"; "The weekly run logs") + {expected: ["It logs"], checks: [ops(0; "deploy+7d") + {trend: "steady"}]},
      c("writes"; "Keys"; "Write, then read the log") + {does: "Creates one TEST key and deletes it.", expected: ["It is made", "It logs"], checks: [{expect: 0, how: "api", needs: "prod-write"}, ops(1; "deploy+1d")]} ]' > "$G5/cases/ops.json"
  g5 card --now 2026-12-16T15:00:00Z >/dev/null; mine
}
approve5() { db5 --arg t "$1" '.approved[$t] = ([.release.tests[] | select(.title == $t) | .does][0])'; }
page5() { mkdir -p "$G5/dbdump/results"; jq -n --arg s "$2" '{status: $s, note: "n", status_by: "u1"}' > "$G5/dbdump/results/$1.json"; }

fresh5; n=$(grep -c '|note|' "$FAKE_CROW_DB.log"); out=$(q5 ops-run); rc=$?
check "nothing approved: ops-run queries nothing" "0 0 0 null" "$rc $(queried) $(jq -r '"\(.ran) \(.source)"' <<<"$out")"
check "  …and names each check that is due, whatever runs it" '["purge#0","writes#1","purge#1"] []' "$(jq -c '[.not_allowed[].key], .due_other' <<<"$out" | paste -sd' ' -)"
contains "  …with the line it waits on" "$(jq -r '.not_allowed[0].why' <<<"$out")" "waits for approval on the card: $READS"
check "  …and tells Crow nothing" "$n" "$(grep -c '|note|' "$FAKE_CROW_DB.log")"
out=$(q5 ops-baseline); rc=$?
check "ops-baseline queries nothing either, and says so" '0 0 ["weekly#0"]' "$rc $(queried) $(jq -c '[.not_allowed[].key] - ["purge#0", "writes#1"]' <<<"$out")"
approve5 "$READS"
out=$(q5 ops-baseline)
check "approved, ops-baseline takes the ones of the approved line" '2 2 ["writes#1"]' "$(queried) $(jq -r '.ran' <<<"$out") $(jq -c '[.not_allowed[].key]' <<<"$out")"
out=$(q5 ops-run)
check "approved, ops-run runs what is due and leaves the rest" '1 ["purge#0"] ["purge#1"] ["writes#1"]' "$(queried) $(jq -c '.pass, [.due_other[].key], [.not_allowed[].key]' <<<"$out" | paste -sd' ' -)"
db5 '.approved = {}'
out=$(q5 ops-run --rerun)
check "an approval that ended stops --rerun too" "0" "$(queried)"

fresh5; approve5 "$READS"; page5 purge skip
out=$(q5 ops-run)
check "a skipped case is not queried, approved or not" '0 it is skipped' "$(queried) $(jq -r '.not_allowed[] | select(.key == "purge#0") | .why' <<<"$out")"

fresh5; approve5 "$READS"; approve5 "$WRITE"
db5 '.release.actions = [{kind: "tag", outcome: "pushed"}, {kind: "rollback", outcome: "done", attempt: 1}] | .release.run = {id: 1, attempt: 1}'
out=$(q5 ops-run)
check "nor is anything of a release that was rolled back" '0 the release is rolled back' "$(queried) $(jq -r '[.not_allowed[].why] | unique | join(",")' <<<"$out")"
check "  …its baselines neither" "0" "$(q5 ops-baseline >/dev/null; queried)"

fresh5; approve5 "$READS"; db5 '.release.watch = {state: "running"}'
out=$(q5 ops-run)
contains "nor before the release is known to be live" "$(queried) $(jq -r '.not_allowed[0].why' <<<"$out")" "0 the release is not known to be live (running)"
fresh5; db5 'del(.release.card.approvals)'
out=$(q5 ops-run)
contains "nor with approvals off" "$(queried) $(jq -r '.not_allowed[0].why' <<<"$out")" "0 approvals are off here"

fresh5; approve5 "$WRITE"
mkdir -p "$G5/auto"; echo '{"prefix": "Runs (2026-12-16, API/CLI):", "date": "2026-12-16", "results": {"writes": {"verdict": "open", "covered": [0], "changed": true, "evidence": ["made"], "waiting_on": "time", "next": "+1d"}}}' > "$G5/auto/tier3.json"
out=$(q5 ops-run)
check "the log read that is left of a case whose write ran may be finished" '1 ["writes#1"]' "$(queried) $(jq -c '.pass' <<<"$out")"
page5 writes fail; g5 card >/dev/null; rm -rf "$G5/ops" "$G5/auto"/ops-*; out=$(q5 ops-run)
contains "  …but not once its result is on the record: the approval is used up" "$(queried) $(jq -r '.not_allowed[] | select(.key == "writes#1") | .why' <<<"$out")" "0 its approval is used up"

fresh5; approve5 "$READS"; : > "$FAKE_OPS/calls"
out=$(FAKE_CROW_DOWN=1 q5 ops-run); rc=$?
contains "when Crow can't be asked, nothing is queried" "$rc $(queried) $out" '2 0 {"status":"error","step":"card"'
echo 'half {' > "$G5/record.json"; out=$(q5 ops-run); rc=$?
check "nor with a record that can't be read" "2 0" "$rc $(queried)"
echo '{"planned": false, "id": "acme/api@v2.5.0", "changes": [{"id": "#61", "pr": 61}]}' > "$G5/record.json"; out=$(FAKE_CROW_DOWN=1 q5 ops-run); rc=$?
check "a release Crow has no record of has no card to ask" '0 2 []' "$rc $(queried) $(jq -c '.not_allowed' <<<"$out")"

# What is left for a daily job of the older skill.
fresh5; at5() { g5 "$@" --now "${AT5:-2026-12-17T15:00:00Z}"; }
out=$(AT5=2026-12-24T15:00:00Z at5 ops-left)
check "a check that waits for approval is left, saying why" '["purge#0","purge#1","weekly#0","writes#1"] true' "$(jq -r '"\([.left[].key] | sort) \(all(.left[]; .why | contains("waits for approval")))"' <<<"$out")"
page5 weekly skip; page5 purge skip; page5 writes skip
out=$(at5 ops-left)
check "once every check left is skipped, nothing is" '[] ["purge#0","purge#1","weekly#0","writes#1"]' "$(jq -r '"\(.left) \([.left_out[].key] | sort)"' <<<"$out")"
contains "  …and it doesn't say that they ran" "$(jq -r '.note' <<<"$out")" "ended without a run"
# Two log checks of two findings, whose issue numbers start the same.
two_findings() { # two_findings <the one that is skipped>
  fresh5; jq '[.[] | select(.id == "weekly") | (.id = "fix:acme:api:20"), (.id = "fix:acme:api:202")]' "$G5/cases/ops.json" > "$TMP/x" && mv "$TMP/x" "$G5/cases/ops.json"
  jq '.changes = []' "$G5/record.json" > "$TMP/x" && mv "$TMP/x" "$G5/record.json"; at5 card >/dev/null; approve5 "$READS"
  page5 "$1" skip; at5 ops-left; }
for skipped in fix:acme:api:202 fix:acme:api:20; do
  [[ "$skipped" == *202 ]] && other=fix:acme:api:20 || other=fix:acme:api:202
  check "a skip on $skipped leaves the one for $other" "[\"$other#0\"] [\"$skipped#0\"]" "$(two_findings "$skipped" | jq -r '"\([.left[].key]) \([.left_out[]?.key])"')"
done

# One api check, a day past its date and never run (crow#2020, review round 6).
fresh5; jq '[.[0] | .expected = ["The page shows it"] | .checks = [{expect: 0, how: "api", needs: "auth-read", when: "deploy+3d"}]]' "$G5/cases/ops.json" > "$TMP/x" && mv "$TMP/x" "$G5/cases/ops.json"
g5 card >/dev/null
left5() { AT5=2026-12-20T15:00:00Z at5 ops-left; }
check "a due check that isn't a log query is left while it waits for approval" 'purge#0 api []' "$(left5 | jq -r '"\(.left[0].key) \(.left[0].how) \(.left_out)"')"
approve5 "$READS"
check "  …and once approved, until it has run" '["purge#0"]' "$(left5 | jq -c '[.left[].key]')"
page5 purge blocked
check "  …blocked is no run" '["purge#0"]' "$(left5 | jq -c '[.left[].key]')"
page5 purge pass; out=$(left5)
check "the operator's own result ends it, and it is named, not called run" '[] purge#0 the operator set its case to pass on the page' "$(jq -r '"\(.left) \(.left_out[0].key) \(.left_out[0].why)"' <<<"$out")"
lacks "  …in the note either" "$(jq -r '.note' <<<"$out")" "every check has run"
jq '.status_by = "agent" | .status = "fail"' "$G5/dbdump/results/purge.json" > "$TMP/x" && mv "$TMP/x" "$G5/dbdump/results/purge.json"
check "a failure Claude recorded for another part doesn't end it" '["purge#0"]' "$(left5 | jq -c '[.left[].key]')"
jq '.[0].checks[0] |= (.how = "human" | .needs = "none")' "$G5/cases/ops.json" > "$TMP/x" && mv "$TMP/x" "$G5/cases/ops.json"; rm -rf "$G5/dbdump"; g5 card >/dev/null; approve5 'Checks a person does'
check "one a person does is left until the page has a result" 'a person does it, and the page has no result yet' "$(left5 | jq -r '.left[0].why')"
page5 purge pass
check "  …and then it is done" '[] []' "$(left5 | jq -r '"\(.left) \(.left_out)"')"
fresh5; db5 '.release.closed = {at: "t", by: "x", reason: "r"}'
check "nor is anything left of a release that is over" "[]" "$(at5 ops-left | jq -c '.left')"

# The checks that wait for a date go to Crow, which keeps the clock (crow#2021).
echo "== later checks =="
later5() { jq -r --arg n "$1" '.release.later[] | select(.name == $n) | "\(.result // "open") \(.note // "")"' "$FAKE_CROW_DB"; }
laters() { grep -c '|--kind|later|' "$FAKE_CROW_DB.log" || true; }
card5() { g5 card --now "${AT5:-2026-12-16T15:00:00Z}" "$@"; }
timed5() { mkdir -p "$G5/auto"; jq -n --arg c "$1" --argjson e "$2" --arg v "$3" --arg d "${4:-2026-12-17}" '{prefix: "Runs (\($d), timed):", date: $d, results: {($c): {verdict: $v, covered: [$e], evidence: ["GET /page: seen"]}}}' > "$G5/auto/timed.json"; }
fresh5
check "each check that waits is on the record: its day, its test, who does it" \
  "[[\"purge#0\",1,\"$READS\",false],[\"purge#1\",1,\"$READS\",false],[\"weekly#0\",7,\"$READS\",false],[\"writes#1\",1,\"$WRITE\",false]]" \
  "$(jq -c '[.release.later[] | [.name, .days, .test, .by_person]]' "$FAKE_CROW_DB")"
check "  …in words the operator can read" "The purge logs: It logs" "$(jq -r '.release.later[0].what' "$FAKE_CROW_DB")"
n=$(laters); out=$(card5)
check "a second look tells Crow nothing new" "$n" "$(laters)"
check "  …and shows where each stands" '["running"]' "$(jq -c '[.later[].state] | unique' <<<"$out")"
jq '.[1].checks[0].when = "deploy+3d" | .[1].title = "The run logs" | .[1].checks += [{expect: 0, how: "public", needs: "none", when: "deploy"}]' "$G5/cases/ops.json" > "$TMP/x" && mv "$TMP/x" "$G5/cases/ops.json"
out=$(card5)
check "a new date or text is told to Crow, and one due with the deploy isn't a later check" '1 3 The run logs: It logs' "$(($(laters) - n)) $(jq -r '.release.later | map(select(.name == "weekly#0")) | .[0] | "\(.days) \(.what)"' "$FAKE_CROW_DB")"
jq 'del(.[1]) | .[0].checks[1].how = "human" | .[0].checks[1].needs = "none"' "$G5/cases/ops.json" > "$TMP/x" && mv "$TMP/x" "$G5/cases/ops.json"
card5 >/dev/null
check "a case that is gone takes its later check with it" '["purge#0","purge#1","writes#1"]' "$(jq -c '[.release.later[].name]' "$FAKE_CROW_DB")"
check "  …and one that a person now does says so" "true" "$(jq -r '.release.later[1].by_person' "$FAKE_CROW_DB")"

fresh5; approve5 "$READS"; approve5 "$WRITE"; q5 ops-baseline >/dev/null
n=$(laters); out=$(ME5=BBBBBBBB-0000-0000-0000-000000000002 q5 ops-run)
check "a session that doesn't have them runs none, and says who does" "0 session $ME has it" "$(queried) $(jq -r '[.not_allowed[] | select(.key != "writes#1") | .why] | unique | join(",")' <<<"$out")"
db5 '.release.later |= map(del(.session) | .state = "due")'
check "nor does one that comes before Crow started it" "0 Crow is about to start a session for it" "$(out=$(q5 ops-run); echo "$(queried) $(jq -r '.not_allowed[0].why' <<<"$out")")"
db5 '.release.later |= map(.problem = "no workspace")'
check "when Crow can't start one, this session may" '["purge#0","writes#1"]' "$(q5 ops-run | jq -c '.pass')"
card5 --now 2026-12-17T15:10:00Z >/dev/null
contains "a log check's result goes to Crow with its counts" "$(later5 purge#0)" "passed expected[0] (deploy+1d, present): 3 matches"
n=$(laters); card5 --now 2026-12-17T15:20:00Z >/dev/null; check "  …once" "$n" "$(laters)"

fresh5; approve5 "$READS"; approve5 "$WRITE"; due5 2026-12-17T18:00:00Z
check "Crow's clock counts, not a deploy_at that was set by hand" "0" "$(q5 ops-run >/dev/null; queried)"
due5 2026-12-17T09:00:00Z; q5 ops-baseline >/dev/null
check "  …also when it is the earlier one" '["purge#0","weekly#0","writes#1"]' "$(AT5=2026-12-17T10:00:00Z q5 ops-run | jq -c '[.pass[], .fail[].key] | sort')"

fresh5; approve5 "$READS"; timed5 purge 1 pass 2026-12-16; AT5=2026-12-17T15:00:00Z card5 >/dev/null
check "a source from before its day is no result" "open " "$(later5 purge#1)"
timed5 purge 1 fail; AT5=2026-12-17T15:00:00Z card5 >/dev/null
check "one of its day is, a failure with the evidence" "failed GET /page: seen" "$(later5 purge#1)"
timed5 purge 1 pass; AT5=2026-12-17T15:00:00Z card5 >/dev/null
check "  …and a second look that passes takes it back" "passed GET /page: seen" "$(later5 purge#1)"
page5 weekly skip; page5 purge skip; AT5=2026-12-17T15:00:00Z card5 >/dev/null
check "a skipped case ends what still waits" "skipped Its case is skipped" "$(later5 weekly#0)"
check "  …and leaves what was found" "passed GET /page: seen" "$(later5 purge#1)"

fresh5; approve5 "$WRITE"; mkdir -p "$G5/auto"
echo '{"prefix": "Runs (2026-12-16, API/CLI):", "date": "2026-12-16", "results": {"writes": {"verdict": "fail", "covered": [0], "changed": true, "evidence": ["409"]}}}' > "$G5/auto/tier3.json"
page5 writes fail; card5 >/dev/null
check "a write that failed used its approval up, so what waited for it isn't needed" "not_needed Its case failed, so its run is over" "$(later5 writes#1)"
rm -rf "$G5/dbdump"; approve5 "$WRITE"; card5 --reopen writes >/dev/null
check "opened again, it waits again" "open " "$(later5 writes#1)"
approve5 "$WRITE"; echo '{"prefix": "Runs (2026-12-17, API/CLI):", "date": "2026-12-17", "results": {"writes": {"verdict": "open", "covered": [0], "changed": true, "evidence": ["made"]}}}' > "$G5/auto/tier4.json"
mine; q5 ops-run >/dev/null; card5 --now 2026-12-17T15:10:00Z >/dev/null
contains "  …and runs again" "$(later5 writes#1)" "passed expected[1]"
card5 --reopen writes --now 2026-12-17T15:20:00Z >/dev/null
check "opening it once more sets the log read aside with the run" "open  false null" "$(later5 writes#1) $(jq '.checks | has("writes#1")' "$G5/ops/runs.json") $(jq -c '.results.writes' "$G5/auto/ops-2026-12-17.json")"

# What the operator said on the card.
fresh5; approve5 "$READS"
say5() { db5 --arg n "$1" --arg r "$2" --arg at "${3:-2026-12-18}T09:00:00Z" '.release.later |= map(if .name == $n then del(.session) + {result: $r, by: "Sam", at: $at, note: "Looked myself."} else . end)'; }
say5 purge#0 passed; say5 purge#1 skipped; say5 weekly#0 skipped
n=$(laters); AT5=2026-12-18T10:00:00Z card5 >/dev/null; LC="$G5/auto/later-card.json"
check "what the operator said on the card is a result of the case" "pass [0,1]" "$(jq -r '.results.purge | "\(.verdict) \(.covered)"' "$LC")"
contains "  …in their words" "$(jq -r '.results.purge.evidence[0]' "$LC")" "by Sam on the release's card (2026-12-18): passed. Looked myself."
check "  …a case with nothing else in it is skipped" "skip" "$(jq -r '.results.weekly.verdict' "$LC")"
check "  …and Crow isn't told what it said" "$n" "$(laters)"
mkdir -p "$G5/dbdump/results"
check "merge puts it on the page" "pass skip" "$(at5 merge | jq -r '[.results[] | select(.id == "purge" or .id == "weekly") | .status] | join(" ")')"
AT5=2026-12-24T15:00:00Z; out=$(q5 ops-run); unset AT5
check "  …and it isn't run again" "0 null" "$(grep -c purge#0 <<<"$out") $(jq -c '.checks["purge#0"]' "$G5/ops/runs.json")"
db5 '.release.later |= map(if .name == "purge#0" then del(.result, .by) else . end)'; AT5=2026-12-18T10:00:00Z card5 >/dev/null
check "taken back there, it is gone here" "[1]" "$(jq -c '.results.purge.covered' "$LC")"

# A skip next to checks that have no answer on the card (crow#2094). $1: when
# the last of the three, which a person does, can run.
skip5() { # skip5 [when]
  fresh5; rm -rf "$G5/dbdump"; mkdir -p "$G5/dbdump/results" "$G5/auto"
  jq -n --arg w "${1:-}" '[{id: "multi", area: "Docs", title: "Three results", prs: [61], what_changed: "x", steps: ["s"], expected: ["It answers", "It holds a day", "It looks right"],
    checks: [{expect: 0, how: "api", needs: "auth-read"}, {expect: 1, how: "api", needs: "auth-read", when: "deploy+1d"},
             ({expect: 2, how: "human", needs: "none"} + if $w == "" then {} else {when: $w} end)]},
    {id: "other", area: "Docs", title: "Another case", prs: [61], what_changed: "x", steps: ["s"], expected: ["It holds"], checks: [{expect: 0, how: "api", needs: "auth-read", when: "deploy+1d"}]}]' > "$G5/cases/ops.json"
  cards5; say5 multi#1 skipped; cards5; }
cards5() { card5 --now 2026-12-18T10:00:00Z >/dev/null; }
# src5 <file> <date> <the result, as JSON>; multi5: what merge makes of the case.
src5() { jq -n --arg d "$2" --argjson r "$3" '{prefix: "Runs (\($d)):", date: $d, results: {multi: ({evidence: ["seen"]} + $r)}}' > "$G5/auto/$1.json"; }
multi5() { g5 merge --now "${1:-2026-12-18T10:00:00Z}" | jq -r 'if .status == "ok" then .results[] | select(.id == "multi") | "\(if .status == "" then "open" else .status end) \(.waiting_on) \(.next)" else .errors[] end'; }
# twice5: the same, and once more after another card.
twice5() { local a; a=$(multi5 "$@"); cards5; [[ "$(multi5 "$@")" == "$a" ]] && echo "$a" || echo "changed by card: $a"; }

skip5
check "a skip next to checks with no answer is open, and says who has the rest" "open [1] agent cover expected[0], expected[2]" \
  "$(jq -r '.results.multi | "\(.verdict) \(.covered) \(.waiting_on) \(.next)"' "$LC")"
g5 merge --now 2026-12-18T10:00:00Z >/dev/null; check "  …so merge takes it" "0" "$?"
check "  …and a second card changes nothing" "open agent cover expected[0], expected[2]" "$(twice5)"
jq 'del(.results.multi.waiting_on, .results.multi.next)' "$LC" > "$TMP/x" && mv "$TMP/x" "$LC"
contains "a file that an older version wrote still stops merge" "$(multi5)" "auto/later-card.json multi: open needs waiting_on"
cards5; check "  …until the next card" "open agent cover expected[0], expected[2]" "$(multi5)"
src5 tier3 2026-12-16 '{"verdict": "pass", "covered": [0]}'
check "once the agent's part is covered, it waits on the operator" "open operator check expected[2] yourself" "$(twice5)"
for day in 2026-12-16 2026-12-18; do
  src5 tier3 "$day" '{"verdict": "open", "covered": [0], "waiting_on": "time", "next": "deploy+1d: expected[1]"}'
  check "  …not on the date of the check that was skipped (a source of $day)" "open operator check expected[2] yourself" "$(twice5)"
done
src5 tier4 2026-12-18 '{"verdict": "open", "covered": [], "waiting_on": "access", "next": "sign in to the docs"}'
check "a newer source's own wait counts" "open access sign in to the docs" "$(twice5)"
mv "$G5/auto/tier4.json" "$G5/auto/api.json"
src5 tier3 2026-12-16 '{"verdict": "pass", "covered": [0]}'
check "  …one of the same day too, whatever its name" "open access sign in to the docs" "$(twice5)"
rm "$G5/auto/api.json"; src5 tier4 2026-12-20 '{"verdict": "open", "covered": [], "waiting_on": "access", "next": "sign in to the docs"}'
note5() { g5 merge --now 2026-12-25T10:00:00Z | jq -r '.batches[][] | select(.doc_id == "multi") | .data.note'; }
was=$(note5); say5 other#0 passed 2026-12-25; cards5
check "  …and still does after an answer in another case" "open access sign in to the docs 2026-12-25" "$(twice5) $(jq -r '.date' "$LC")"
check "  …which leaves this case's note as it was, so it isn't written twice" "$was" "$(note5)"
contains "  …with the day of its own answer" "$was" "On the card (2026-12-18): expected[1], by Sam"
say5 multi#1 skipped 2026-12-25; cards5
check "a new answer in the case itself is newer than that wait" "open operator check expected[2] yourself" "$(twice5)"
say5 multi#1 skipped; cards5
src5 tier4 2026-12-17 '{"verdict": "blocked", "covered": [], "waiting_on": "access", "next": "sign in to the docs"}'
check "a blocked case keeps the wait that blocks it" "blocked access sign in to the docs" "$(twice5)"
src5 tier4 2026-12-17 '{"verdict": "blocked", "covered": [0, 2], "waiting_on": "access", "next": "sign in to see expected[1]"}'
check "  …but one that was blocked only for the skipped check passes" "pass null null" "$(twice5)"
rm "$G5/auto/tier4.json"; src5 timed 2026-12-18 '{"verdict": "pass", "covered": [2]}'
check "once other sources cover the rest, the case passes" "pass null null" "$(twice5)"
rm "$G5/auto/timed.json"
src5 tier3 2026-12-16 '{"verdict": "open", "covered": [0, 2], "waiting_on": "time", "next": "deploy+1d: expected[1]"}'
check "  …also when the source was open only for the skipped one" "pass null null" "$(twice5)"
src5 tier3 2026-12-16 '{"verdict": "fail", "covered": [0, 2]}'
check "  …and a failure is still one" "fail null null" "$(twice5)"

skip5 deploy+7d; src5 tier3 2026-12-16 '{"verdict": "pass", "covered": [0]}'
check "when what is left waits for a date, so does the case" "open time deploy+7d (2026-12-23): expected[2]" "$(twice5)"
check "  …and on that day it is the operator's" "open operator check expected[2] yourself" "$(multi5 2026-12-23T15:00:00Z)"
src5 tier4 2026-12-19 '{"verdict": "open", "covered": [], "waiting_on": "time", "next": "deploy+7d: expected[2]"}'
check "  …also when a source still waits for it" "open operator check expected[2] yourself: its date has come" "$(multi5 2026-12-23T15:00:00Z)"

skip5; jq '.[0].checks[2].needs = "next-release"' "$G5/cases/ops.json" > "$TMP/x" && mv "$TMP/x" "$G5/cases/ops.json"
src5 tier3 2026-12-18 '{"verdict": "open", "covered": [0], "waiting_on": "time", "next": "the next release"}'
check "what is left for the next release still waits on time" "open time the next release: expected[2]" "$(multi5)"

# One passed and one skipped on the card: the source is a pass, and the old date goes too.
skip5 deploy+1d; say5 multi#2 passed; cards5
src5 tier3 2026-12-16 '{"verdict": "open", "covered": [], "waiting_on": "time", "next": "deploy+1d: expected[1]"}'
check "with another check passed there, it doesn't wait for the skipped one's date either" "pass open agent cover expected[0]" "$(jq -r '.results.multi.verdict' "$LC") $(twice5)"

# The day's source of ops-run doesn't wait for a check that was skipped either.
fresh5; approve5 "$READS"; mkdir -p "$G5/dbdump/results"
jq '[.[0] | .expected = ["It logs", "It holds", "It logs on"] | .checks = [.checks[0], (.checks[1] | .when = "deploy+3d"), (.checks[0] | .expect = 2 | .when = "deploy+7d")]]' "$G5/cases/ops.json" > "$TMP/x" && mv "$TMP/x" "$G5/cases/ops.json"
AT5=2026-12-16T15:00:00Z card5 >/dev/null; say5 purge#1 skipped; AT5=2026-12-17T14:30:00Z card5 >/dev/null; mine; q5 ops-run >/dev/null
check "ops-run waits for the next check that is left, not for the skipped one" "pass [0] time deploy+7d (2026-12-23): expected[2]" \
  "$(jq -r '.results.purge | "\(.verdict) \(.covered) \(.waiting_on) \(.next)"' "$G5/auto/ops-2026-12-17.json")"

# A case that changes something: the card judges it as merge does.
fresh5; approve5 "$WRITE"; mkdir -p "$G5/auto"
echo '{"prefix": "Runs (2026-12-16, API/CLI):", "date": "2026-12-16", "results": {"writes": {"verdict": "open", "covered": [0], "changed": true, "evidence": ["made"], "waiting_on": "time", "next": "deploy+1d: expected[1]"}}}' > "$G5/auto/tier3.json"
card5 >/dev/null; written5() { jq -r --arg t "$WRITE" '.release.tests[] | select(.title == $t) | .result // "open"' "$FAKE_CROW_DB"; }
check "a write whose log read waits is open" "open" "$(written5)"
say5 writes#1 skipped; card5 >/dev/null
check "  …and has passed once that read is skipped" "passed" "$(written5)"

# Checks that came from an earlier release.
fresh5; db5 '.release.later += [{name: "old#0", test: "Read-only checks: Docs", days: 1, from: "acme/api@v2.4.0"}]'
check "one with no case here is named, and stays" '["old#0"] 5' "$(card5 | jq -c '[.later_from_earlier[].name]') $(jq '.release.later | length' "$FAKE_CROW_DB")"
jq '. + [.[1] | .id = "v2.4.0:old"]' "$G5/cases/ops.json" > "$TMP/x" && mv "$TMP/x" "$G5/cases/ops.json"
check "once its case is made, that one takes over" '[] ["purge#0","purge#1","weekly#0","writes#1","v2.4.0:old#0"]' "$(card5 | jq -c '[.later_from_earlier[].name]') $(jq -c '[.release.later[].name]' "$FAKE_CROW_DB")"

fresh5; db5 '.release.closed = {at: "t", by: "Crow", reason: "r", tested: true} | .release.later = []'; card5 >/dev/null
check "one that Crow closed since all had a result takes new checks" "4 null" "$(jq '.release.later | length' "$FAKE_CROW_DB") $(card5 | jq -r '.over')"
fresh5; db5 '.release.replaced = {by: "acme/api@v2.6.0"} | .release.later = []'; card5 >/dev/null
check "one that is over takes none" "0" "$(jq '.release.later | length' "$FAKE_CROW_DB")"
fresh5; db5 '.release.later = []'; out=$(q5 ops-run)
contains "one that Crow doesn't have yet isn't run" "$(queried) $(jq -r '.not_allowed[0].why' <<<"$out")" "0 "
approve5 "$READS"; out=$(q5 ops-run)
contains "  …approved or not, until it is on the card" "$(queried) $(jq -r '.not_allowed[] | select(.key == "purge#0") | .why' <<<"$out")" "0 Crow does not have it yet"
n=$(laters); check "a dry run only says what it would send" "4 0" "$(card5 --dry-run | jq '[.would_change[] | select(.kind == "later")] | length') $(($(laters) - n))"
fresh5; approve5 "$READS"; n=$(laters); export FAKE_CROW_OLD=1; out=$(card5); rc=$?
check "a crowd that knows no later checks is told of none" "0 null 0" "$rc $(jq -r '.later' <<<"$out") $(($(laters) - n))"
check "  …and they run here, as the card lets them" '["purge#0"]' "$(q5 ops-run | jq -c '.pass')"
unset FAKE_CROW_OLD
fresh5; approve5 "$READS"; mkdir -p "$G5/ops"; echo 'half {' > "$G5/ops/runs.json"; out=$(card5); rc=$?
contains "a damaged runs.json is said, not read as nothing ran" "$rc $out" "2 {\"status\":\"error\",\"step\":\"card\",\"message\":\"ops/runs.json can't be read"
unset FAKE_CROW_DB

echo "== ops runner (Corveil profile: logs_insights.sh) =="
LI="$SCRIPT_DIR/profiles/corveil-corveil/logs_insights.sh"
cat > "$O/fake/aws" <<'SH'
#!/usr/bin/env bash
echo "aws $*" >> "$FAKE_OPS/aws-calls"
[[ -f "$FAKE_OPS/aws-expired" ]] && { echo "Error when retrieving token from sso: Token has expired and refresh failed" >&2; exit 255; }
for a in "$@"; do
  case "$a" in
    start-query) echo '{"queryId":"q-1"}'; exit 0 ;;
    get-query-results)
      n=$(cat "$FAKE_OPS/polls" 2>/dev/null || echo 0); echo $((n + 1)) > "$FAKE_OPS/polls"
      if [[ $n -lt 1 ]]; then echo '{"status":"Running","results":[]}'
      else echo '{"status":"Complete","results":[[{"field":"bin(1d)","value":"2026-12-15"},{"field":"n","value":"240"}],[{"field":"n","value":"787"},{"field":"@message","value":"key sk-citadel-TESTTESTTEST"}]]}'; fi
      exit 0 ;;
  esac
done
exit 1
SH
chmod +x "$O/fake/aws"
echo 'filter @message like /commit warning/' > "$O/fake/q1.txt"
li() { AWS_BIN="$O/fake/aws" bash "$LI" --timeout 10 --start 2026-12-09T14:00:00Z --end 2026-12-16T14:00:00Z "$@"; }
out=$(li --query-file "$O/fake/q1.txt" --log-group /ecs/corveil-prod-corveil-api); rc=$?
check "the runner waits for the query and sums n" '0 {"status":"ok","count":1027,"rows":2}' "$rc $out"
lacks "  …and never prints a log line" "$out" 'sk-citadel'
start_call=$(grep 'start-query' "$FAKE_OPS/aws-calls")
contains "  …appending a count to a query with no stats" "$start_call" '/commit warning/ | stats count(*) as n'
contains "  …on the read-only profile, by epoch seconds" "$start_call" '--profile corveil-prod --region us-east-1 --output json logs start-query --log-group-names /ecs/corveil-prod-corveil-api --start-time 1796824800 --end-time 1797429600'
echo 'stats count(*) by bin(1d)' > "$O/fake/q2.txt"
out=$(li --query-file "$O/fake/q2.txt" --log-group /x); rc=$?
check "a stats query that doesn't name its count n exits 2" "2" "$rc"
out=$(li --query-file "$O/fake/q1.txt"); rc=$?
check "no --log-group exits 2" "2" "$rc"
touch "$FAKE_OPS/aws-expired"
out=$(li --query-file "$O/fake/q1.txt" --log-group /x); rc=$?
check "an expired SSO sign-in exits 3 as access" "3 access" "$rc $(jq -r '.status' <<<"$out")"
contains "  …naming the sign-in" "$out" 'aws sso login --profile corveil-prod'
rm -f "$FAKE_OPS/aws-expired"

# A test pass the crow-release-test skill started: its release.json names the
# runner by its path in that skill, and Crow has removed that skill since.
OLD="$TMP/old-root"; O6="$OLD/.claude/release-test/acme-v2.5.0"; mkdir -p "$O6/cases" "$O6/prs"
echo 61 > "$O6/prs/list.txt"
OLD_LI=.claude/skills/crow-release-test/profiles/corveil-corveil/logs_insights.sh
jq -n '[{id: "purge", area: "Ops", title: "The purge logs", prs: [61], what_changed: "x", steps: ["s"], expected: ["It logs"],
         checks: [{expect: 0, how: "ops", needs: "ops", query: "filter @message like /purge/", log_groups: ["/ecs/api"], trend: "present", when: "deploy+1d"}]}]' > "$O6/cases/ops.json"
old() { ( cd "$OLD" && AWS_BIN="$O/fake/aws" rt "$@" --dir "$O6" --now 2026-12-19T15:00:00Z ); }
runner() { jq --argjson r "$1" '{repo, tag, deploy_at, ops: {runner: $r}}' "$O/release.json" > "$O6/release.json"; rm -rf "$O6/auto" "$O6/ops"; }
runner "$(jq -cn --arg li "$OLD_LI" '["bash", $li, "--profile", "acme-prod", "--region", "us-east-1"]')"
check "an old pass's ops check runs, though the old skill is gone" '1 ["purge#0"] []' "$(old ops-run | jq -r '"\(.ran) \(.pass) \(.errors // [])"')"
contains "  …with the rest of its runner as it was" "$(tail -1 "$FAKE_OPS/aws-calls")" "--profile acme-prod"
check "  …and its baseline is taken" "1" "$(old ops-baseline --refresh | jq -r '.ran')"
runner "$(jq -cn --arg li "$OLD/$OLD_LI" '["bash", $li]')"
check "  …also when the path is absolute" "1" "$(old ops-run | jq -r '.ran')"
ln -s "$LI" "$O/fake/li"; runner "$(jq -cn --arg li "$O/fake/li" '$li')"
check "a runner anywhere else is left as it is" "1" "$(old ops-run | jq -r '.ran')"
# The operator's own profile stayed in the old folder: it is the one that runs.
mkdir -p "$OLD/$(dirname "$OLD_LI")"; printf '#!/usr/bin/env bash\necho mine >> "$FAKE_OPS/mine"; echo "{\\"status\\":\\"ok\\",\\"count\\":3}"\n' > "$OLD/$OLD_LI"
runner "$(jq -cn --arg li "$OLD_LI" '["bash", $li]')"
check "  …and a file that is still in the old folder is used" "1 mine" "$(old ops-run | jq -r '.ran') $(cat "$FAKE_OPS/mine")"
runner '["bash", ".claude/skills/crow-release-test/profiles/acme-api/ops_query.sh"]'
contains "  …and one that is nowhere is an error" "$(old ops-run | jq -r '.errors | tostring')" "crow-release-test/profiles/acme-api/ops_query.sh"

echo "== usage =="
out=$(rt bogus --dir "$RUN"); rc=$?
check "an unknown subcommand exits 2" "2" "$rc"
out=$(rt check-cases --dir "$RUN" --nope); rc=$?
check "an unknown flag exits 2" "2" "$rc"
out=$(rt check-cases); rc=$?
check "no --dir exits 2" "2" "$rc"
out=$(rt); rc=$?
check "no subcommand prints usage and exits 2" "2" "$rc"

echo
echo "tests_test: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
