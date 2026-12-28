#!/usr/bin/env bash
# Unit tests for release.sh (crow#2020): the facts from Crow's record, what is
# new since the plan, the write-ups and their ids, the page build, what the page
# sends back and how it reaches the record, taking over an old dossier, and a
# shared job's state. Nothing touches Crow, GitHub or claude.ai: fake_crow.sh
# stands in for crow.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R_SH="$SCRIPT_DIR/release.sh"
export CROW_BIN="$SCRIPT_DIR/fake_crow.sh"

pass=0; fail=0
check() { # check <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"
  else fail=$((fail+1)); echo "  FAIL: $1"; echo "    expected: [$2]"; echo "    actual:   [$3]"; fi
}
contains() { # contains <description> <haystack> <needle>
  if [[ "$2" == *"$3"* ]]; then pass=$((pass+1)); echo "  ok: $1"
  else fail=$((fail+1)); echo "  FAIL: $1"; echo "    [$2] does not contain [$3]"; fi
}
lacks() { # lacks <description> <haystack> <needle>
  if [[ "$2" != *"$3"* ]]; then pass=$((pass+1)); echo "  ok: $1"
  else fail=$((fail+1)); echo "  FAIL: $1"; echo "    [$2] should not contain [$3]"; fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-2020-release.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
export FAKE_CROW_DB="$TMP/crow.json"
r() { bash "$R_SH" "$@"; }
calls() { grep -c "^release|$1|" "$FAKE_CROW_DB.log" 2>/dev/null || true; }

HEAD=1111111111111111111111111111111111111111
BASE=0000000000000000000000000000000000000000
DIRECT=abcdef0123456789abcdef0123456789abcdef01
fresh_db() {
  rm -f "$FAKE_CROW_DB.log"
  jq -n --arg head "$HEAD" --arg base "$BASE" --arg direct "$DIRECT" '
    [ {id: "#51", pr: 51, title: "Retry-After on 429s", url: "https://github.com/acme/api/pull/51", commits: ["aaa"]},
      {id: "#52", pr: 52, title: "Drop the old column", url: "https://github.com/acme/api/pull/52", commits: ["bbb"]},
      {id: $direct[0:12], pr: null, title: "Bump the version", url: null, commits: [$direct]} ] as $changes
    | {approved: {},
       release: {id: "acme/api@v2.4.0", repo: "acme/api", version: "v2.4.0", commit: $head, since: "v2.3.0", since_commit: $base, changes: $changes,
                 holds: [], questions: [], after: [], reads: [{check: "Read the log", approval: null}], tests: [], stopped: null, live: null, session: "s", page: null,
                 notes: [{kind: "check", name: "CI", result: "passed", commit: $base}, {kind: "baseline", name: "Errors", result: "missing"}, {kind: "risk", name: "#52", note: "Drops a column"}],
                 recipe: {version: 1, status: "draft"}, watch: {state: "planned", detail: "Not tagged yet", red_jobs: []},
                 card: {headline: "Not ready to tag", approvals: {offers: [{kind: "recipe", title: "Approve the recipe", locks: []}], given: [], stopped: null}}},
       changes: {repo: "acme/api", commit: $head, since: "v2.3.0", since_commit: $base, changes: $changes, warnings: []},
       list: []}' > "$FAKE_CROW_DB"
}
db() { jq "$@" "$FAKE_CROW_DB" > "$FAKE_CROW_DB.t" && mv "$FAKE_CROW_DB.t" "$FAKE_CROW_DB"; }
item() { # item <pr or sha> <title> [jq filter]
  jq -n --arg k "$1" --arg t "$2" '{title: $t, audience: "API users", category: "api", before: "B", after: "A", fixes: "F", pros: ["p"], cons: ["None found"], risk_level: "low", risk: "None"}
    + (if ($k | test("^[0-9]+$") and ($k | length) < 12) then {pr: ($k | tonumber), url: "https://github.com/acme/api/pull/\($k)"} else {sha: $k} end) | '"${3:-.}"
}

echo "== facts =="
fresh_db
D="$TMP/release/api-v2.4.0"
out=$(r facts --dir "$D" --release acme/api@v2.4.0); rc=$?
check "facts exits 0" "0" "$rc"
check "names the release and its state" "acme/api@v2.4.0 planned true" "$(jq -r '"\(.release) \(.state) \(.planned)"' <<<"$out")"
check "the card's approvals say that the trial is on" "on" "$(jq -r '.approvals' <<<"$out")"
check "every change waits for a write-up" '["pr-51","pr-52","c-abcdef012345"]' "$(jq -c '[.to_study[].id]' <<<"$out")"
check "a check noted at another commit is stale" "true" "$(jq -r '.checks[0].stale' <<<"$out")"
check "says what the card offers" "recipe" "$(jq -r '.offers[0].kind' <<<"$out")"
check "release.json follows the record" "acme/api v2.4.0 v2.3.0 null" "$(jq -r '"\(.repo) \(.tag) \(.prev_tag) \(.deploy_at)"' "$D/release.json")"
db '.release.card.approvals = null | .release.live = {at: "2026-12-28T09:00:00Z"} | .release.watch.state = "live"'
jq '.product = "Acme"' "$D/release.json" > "$D/r" && mv "$D/r" "$D/release.json"
out=$(r facts --dir "$D")
check "a later run needs only the folder" "acme/api@v2.4.0" "$(jq -r '.release' <<<"$out")"
check "no approvals on the card: the trial is off" "off" "$(jq -r '.approvals' <<<"$out")"
check "deploy_at is when Crow saw it live, and the rest is kept" "2026-12-28T09:00:00Z Acme" "$(jq -r '"\(.deploy_at) \(.product)"' "$D/release.json")"
out=$(FAKE_CROW_DOWN=1 r facts --dir "$D"); rc=$?
check "no daemon exits 2" "2" "$rc"
contains "and says why" "$(jq -r '.message' <<<"$out")" "connection failed"
N="$TMP/release/api-v2.2.0"
out=$(r facts --dir "$N" --repo acme/api --version v2.2.0 --since v2.1.0)
check "a release Crow has no record of has no card" "no_card false 3" "$(jq -r '"\(.approvals) \(.planned) \(.changes)"' <<<"$out")"
contains "its contents come from crow release changes" "$(cat "$FAKE_CROW_DB.log")" "release|changes|--repo|acme/api|--commit|v2.2.0|--since|v2.1.0|"
n=$(calls changes); r facts --dir "$N" >/dev/null
check "and are not asked again" "$n" "$(calls changes)"

echo "== current =="
db '.list = [{id: "acme/api@v2.4.0", repo: "acme/api", version: "v2.4.0", state: null, blockers: [], change_count: 3, live_at: null},
             {id: "acme/api@v2.3.9", repo: "acme/api", version: "v2.3.9", state: "running", blockers: [], change_count: 1, live_at: null},
             {id: "acme/api@v2.3.0", repo: "acme/api", version: "v2.3.0", state: "live", blockers: [], change_count: 9, live_at: "2026-12-01T00:00:00Z"}]'
out=$(r current --repo acme/api)
check "sorts planned, under way and done" "v2.4.0 v2.3.9 v2.3.0" "$(jq -r '"\(.planned[0].version) \(.under_way[0].version) \(.last_done.version)"' <<<"$out")"
check "names each run folder" "api-v2.4.0" "$(jq -r '.planned[0].folder' <<<"$out")"
check "guesses the next version" "v2.4.1" "$(jq -r '.next_version_guess' <<<"$out")"

db '.list = [] | .changes.since = "v2.3.0"'
check "with no release in Crow, guesses from the last tag" "v2.3.1" "$(r current --repo acme/api | jq -r '.next_version_guess')"
db '.changes.since = "abcdef0123"'
check "a start that is no version gives no guess" "null" "$(r current --repo acme/api | jq -r '.next_version_guess')"

echo "== news =="
fresh_db; r facts --dir "$D" --release acme/api@v2.4.0 >/dev/null
out=$(r news --dir "$D")
check "nothing merged since the plan" "0 false" "$(jq -r '"\(.count) \(.can_move)"' <<<"$out")"
db '.changes.commit = "2222" | .changes.changes += [{id: "#53", pr: 53, title: "New", url: "u"}]'
out=$(r news --dir "$D")
check "something merged, and nothing is approved: the plan can move" '["#53"] true' "$(jq -r '"\([.new[].change]) \(.can_move)"' <<<"$out")"
db '.release.card.approvals.given = [{kind: "recipe", state: "In force"}]'
check "the recipe's approval survives a move" "true" "$(r news --dir "$D" | jq -r '.can_move')"
db '.release.card.approvals.given += [{kind: "reads", state: "In force"}]'
out=$(r news --dir "$D")
check "any other approval would end" "false" "$(jq -r '.can_move' <<<"$out")"
contains "and it says so" "$(jq -r '.why' <<<"$out")" "ask before you move it"
db '.release.card.approvals.given = [] | .release.watch.state = "running"'
contains "a tag that is out can't move" "$(r news --dir "$D" | jq -r '.why')" "belongs to the next release"
check "news changes nothing" "0" "$(calls hold)$(calls note | sed 's/^0$//')"

echo "== check and add =="
fresh_db; r facts --dir "$D" --release acme/api@v2.4.0 >/dev/null
jq -s '.' <(item 51 "Retry-After on 429s") <(item 52 "Drop the old column" '.risk_level = "high" | .blocker = "Old workers read it" | .no_test = "Nothing to see"') > "$TMP/s1.json"
item "$DIRECT" "Version bump" | jq -s '{items: .}' > "$TMP/s2.json"
check "good study files pass" '{"status":"ok","items":3}' "$(r check --study "$TMP/s1.json" --study "$TMP/s2.json")"
jq '.[0].risk_level = "huge" | del(.[1].before)' "$TMP/s1.json" > "$TMP/bad.json"
out=$(r check --study "$TMP/bad.json"); rc=$?
check "a bad study file exits 1" "1" "$rc"
contains "and names each problem" "$(jq -r '.errors | join(" | ")' <<<"$out")" "before is required"
out=$(r add --dir "$D" --study "$TMP/bad.json"); rc=$?
check "add refuses it and writes nothing" "1 no" "$rc $([[ -f "$D/items.json" ]] && echo yes || echo no)"
out=$(r add --dir "$D" --study "$TMP/s1.json" --study "$TMP/s2.json")
check "add fills the ids" '["pr-51","pr-52","c-abcdef012345"]' "$(jq -c '.added' <<<"$out")"
check "nothing is left to study" "0" "$(r facts --dir "$D" | jq '.to_study | length')"
item 51 "Retry-After on every 429" | jq -s '.' > "$TMP/s3.json"
out=$(r add --dir "$D" --study "$TMP/s3.json")
check "a change studied again keeps its id and place" '[] ["pr-51"] Retry-After on every 429' "$(jq -r '"\(.added) \(.changed)"' <<<"$out") $(jq -r '.items[0].title' "$D/items.json")"
# The record has the first 12 digits of a commit. A shorter hash is the same one.
mkdir -p "$TMP/short"; cp "$D/record.json" "$D/release.json" "$TMP/short/"
item abcdef0 "Version bump" | jq -s '.' > "$TMP/s0.json"
r add --dir "$TMP/short" --study "$TMP/s1.json" --study "$TMP/s0.json" >/dev/null
check "a short hash is its change" 'c-abcdef012345 [] []' "$(jq -r '.items[2].id' "$TMP/short/items.json") $(r facts --dir "$TMP/short" | jq -r '"\([.to_study[].id]) \(.gone)"')"
check "and the page builds" "ok" "$(r build --dir "$TMP/short" | jq -r '.status')"
jq '.items[2] |= (.sha = "abcdef0" | .id = "bump")' "$TMP/short/items.json" > "$TMP/x" && mv "$TMP/x" "$TMP/short/items.json"
check "also one that is on the page already" '[] []' "$(r facts --dir "$TMP/short" | jq -r '"\([.to_study[].id]) \(.gone)"')"
out=$(r add --dir "$TMP/short" --study "$TMP/s2.json")
check "the full hash replaces it, and it keeps its id" '["bump"] 3' "$(jq -c '.changed' <<<"$out") $(jq '.items | length' "$TMP/short/items.json")"
jq '.changes += [{id: "abcdef099999", pr: null}]' "$TMP/short/record.json" > "$TMP/x" && mv "$TMP/x" "$TMP/short/record.json"
jq '.items[2].sha = "abcdef0"' "$TMP/short/items.json" > "$TMP/x" && mv "$TMP/x" "$TMP/short/items.json"
contains "one that fits two changes is neither" "$(r build --dir "$TMP/short" | jq -c '.unwritten')" "abcdef012345"
item 54 "Later" | jq -s '.' > "$TMP/s4.json"
r add --dir "$D" --study "$TMP/s4.json" --now 2026-12-27T00:00:00Z >/dev/null
check "a change added later carries the day" "2026-12-27" "$(jq -r '.items[3].added' "$D/items.json")"
check "one that is not in the record is reported" '["pr-54"]' "$(r facts --dir "$D" | jq -c '.gone')"
jq 'del(.items[3])' "$D/items.json" > "$D/i" && mv "$D/i" "$D/items.json"
item 51 "The infra change it needs" '.url = "https://github.com/acme/infra/pull/51"' | jq -s '.' > "$TMP/s5.json"
r add --dir "$D" --study "$TMP/s5.json" >/dev/null
check "a pull request of another repo never takes this repo's number" "infra-51 0" "$(jq -r '.items[3].id' "$D/items.json") $(r facts --dir "$D" | jq '.gone | length')"

echo "== build =="
jq '. + {verdict: {level: "medium", headline: "Ship </script> it", paragraphs: ["Because."]}, blockers: [{title: "T", why: "W"}], rollback: [{text: "Tag the old commit", cmd: "x"}]}' "$D/items.json" > "$D/i" && mv "$D/i" "$D/items.json"
out=$(r build --dir "$D" --now 2026-12-27T08:00:00Z); rc=$?
check "build exits 0" "0" "$rc"
check "counts" "4 0" "$(jq -r '"\(.items) \(.cases)"' <<<"$out")"
lacks "fills both placeholders" "$(cat "$D/page.html")" "__RELEASE_"
contains "the title names the version" "$(grep -m1 '<title>' "$D/page.html")" "<title>Acme v2.4.0 release</title>"
lacks "no text can close the data block" "$(sed -n '/id="data"/,/<\/script>/p' "$D/page.html" | sed '$d')" "</script>"
check "the page knows whether the card takes approvals" "true" "$(sed -n '/id="data"/,/<\/script>/p' "$D/page.html" | sed '1d;$d' | jq '.meta.approvals')"
E="$D/published/items.json"
check "the envelope keeps the contract" "decision-page/1 crow-release api-v2.4.0 null" "$(jq -r '"\(.contract) \(.surface) \(.run_id) \(.page_url)"' "$E")"
check "every item has every field" '["choices","evidence","group","id","recommend","risk","summary","title","url"]' "$(jq -c '[.items[] | keys] | unique | .[0]' "$E")"
check "a blocker recommends Hold" "hold" "$(jq -r '.items[] | select(.id == "pr-52") | .recommend.choice' "$E")"
echo 'https://claude.ai/code/artifact/0000' > "$D/artifact-url"
r build --dir "$D" >/dev/null
check "the URL comes from artifact-url" "https://claude.ai/code/artifact/0000" "$(jq -r '.page_url' "$E")"
if command -v node >/dev/null 2>&1; then
  check "the data round-trips and the page's script parses (node)" "Ship </script> it | v2.4.0 | 1" "$(node -e '
    const html = require("fs").readFileSync(process.argv[1], "utf8");
    const m = html.match(/<script type="application\/json" id="data">\n([\s\S]*?)\n<\/script>/);
    const d = JSON.parse(m[1]);
    const code = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(x => x[1]);
    code.forEach(c => new Function(c));
    console.log([d.page.verdict.headline, d.meta.version, code.length].join(" | "));' "$D/page.html" 2>&1)"
fi
mkdir -p "$D/prs" "$D/cases"
printf '51\n52\n' > "$D/prs/list.txt"
case_for() { jq -n --argjson prs "$1" '[{id: "c1", area: "API", title: "T", prs: $prs, what_changed: "w", steps: ["s"], expected: ["e"], checks: [{expect: 0, how: "api", needs: "auth-read"}]}]'; }
case_for '[]' > "$D/cases/a.json"
out=$(r build --dir "$D"); rc=$?
check "once there are cases, a PR with none fails the build" "1 [51]" "$rc $(jq -c '.untested' <<<"$out")"
case_for '[51]' > "$D/cases/a.json"
out=$(r build --dir "$D"); rc=$?
check "a no_test reason stands in for a case" "0 1" "$rc $(jq -r '.cases' <<<"$out")"
db '.release.changes += [{id: "#60", pr: 60, title: "Unstudied", url: "u"}]'; r facts --dir "$D" >/dev/null
out=$(r build --dir "$D"); rc=$?
check "a change with no write-up fails the build" '1 ["#60"]' "$rc $(jq -c '.unwritten' <<<"$out")"
T="$TMP/old-pass"; mkdir -p "$T/cases" "$T/prs"; cp "$D/cases/a.json" "$T/cases/"; echo 51 > "$T/prs/list.txt"
echo '{"repo": "acme/api", "tag": "v2.2.0", "prev_tag": "v2.1.0", "product": "Acme"}' > "$T/release.json"
out=$(r build --dir "$T"); rc=$?
check "a test pass from before builds too: tests, no write-ups" "0 0 1 Acme v2.2.0 release" "$rc $(jq -r '"\(.items) \(.cases) \(.title)"' <<<"$out")"
out=$(r report --dir "$D" --out "$D/report.md"); contains "the report is Markdown" "$(cat "$D/report.md")" "## Verdict: medium risk"

# The recipe's own list. The record only names its version.
cp "$FAKE_CROW_DB" "$TMP/db-r"; db '.release.changes |= map(select(.id != "#60"))'
starts() { r facts --dir "$D" >/dev/null; r build --dir "$D" --out "$TMP/starts/page.html" >/dev/null; sed -n '/id="data"/,/<\/script>/p' "$TMP/starts/page.html" | sed '1d;$d' | jq -c '.record.starts'; }
check "with no recipe to read, the page says nothing of its own" '[]' "$(starts)"
db '.recipes = [{version: 1, status: "draft", recipe: {tag_starts: [{workflow: "deploy.yml", does: "Builds <it> and deploys it"}]}}, {version: 2, recipe: {tag_starts: []}}]'
check "what the tag starts is on the page" '["deploy.yml: Builds <it> and deploys it"]' "$(starts)"
contains "and in the report" "$(r report --dir "$D")" "- deploy.yml: Builds <it> and deploys it"
jq '.recipe.version = 2' "$D/record.json" > "$D/x" && mv "$D/x" "$D/record.json"
lacks "never of another version than the release uses" "$(r report --dir "$D")" "deploy.yml"
cp "$TMP/db-r" "$FAKE_CROW_DB"

echo "== read-back =="
fresh_db; r facts --dir "$D" --release acme/api@v2.4.0 >/dev/null
B="$D/dbdump"; mkdir -p "$B/decisions" "$B/seen"
# As the page writes them: dec changes the mark, noted only types a note.
dec() { jq -n --arg s "$2" --arg n "$3" --arg at "$4" '{status: (if $s == "" then null else $s end), note: $n, by: "user_1", at: $at, marked_at: $at}' > "$B/decisions/$1.json"; }
noted() { jq -n --arg n "$2" --arg at "$3" '{status: null, note: $n, by: "user_1", at: $at}' > "$B/decisions/$1.json"; }
# shellcheck disable=SC2016
dec pr-52 hold 'Wait for the workers $(touch /tmp/never) `x`' 2026-12-27T09:00:00Z
dec pr-51 question "" 2026-12-27T09:01:00Z
out=$(r read-back --dir "$D")
check "without --apply it only says what it would do" "2 false 0" "$(jq -r '"\(.record | length) \(.applied)"' <<<"$out") $(calls hold)"
out=$(r read-back --dir "$D" --apply); rc=$?
check "a Hold reaches the record, on its change" "0 #52" "$rc $(jq -r '.release.holds[0].change' "$FAKE_CROW_DB")"
# shellcheck disable=SC2016
check "with the operator's words, exactly" 'On the page: Wait for the workers $(touch /tmp/never) `x`' "$(jq -r '.release.holds[0].reason' "$FAKE_CROW_DB")"
check "a Question reaches it too, also with no words" "#51 On the page: marked Question, with no words" "$(jq -r '.release.questions[0] | "\(.change) \(.question)"' "$FAKE_CROW_DB")"
check "both wait on Claude" '["pr-51","pr-52"]' "$(jq -c '[.to_act[].id]' <<<"$out")"
check "record.json has them" "1" "$(jq '.holds | length' "$D/record.json")"
r read-back --dir "$D" --apply >/dev/null
check "reading again adds nothing" "1 1" "$(calls hold) $(calls ask)"
dec pr-52 hold "Wait for the old workers" 2026-12-27T09:30:00Z
r read-back --dir "$D" --apply >/dev/null
check "new words replace the hold, never leaving a gap" '["hold","clear"] h2' "$(grep -v '|show|' "$FAKE_CROW_DB.log" | tail -2 | cut -d'|' -f2 | jq -Rsc 'split("\n")[:2]') $(jq -r '[.release.holds[] | select(.cleared == null)][0].id' "$FAKE_CROW_DB")"
rm "$B/decisions/pr-51.json"
r read-back --dir "$D" --apply >/dev/null
check "a decision that is missing from the dump ends nothing" "null" "$(jq -c '.release.questions[0].cleared' "$FAKE_CROW_DB")"
dec pr-51 ship "" 2026-12-27T09:40:00Z
r read-back --dir "$D" --apply >/dev/null
check "OK to ship ends the question" "The page now says OK to ship." "$(jq -r '.release.questions[0].cleared.note' "$FAKE_CROW_DB")"
db '.release.holds[1].cleared = {at: "2026-12-27T10:00:00Z", note: "Ended on the card"}'
out=$(r read-back --dir "$D" --apply)
check "a hold the operator ended in Crow is not put back" "0 [\"pr-52\"]" "$(jq '[.release.holds[] | select(.cleared == null)] | length' "$FAKE_CROW_DB") $(jq -c '[.ended_in_crow[].id]' <<<"$out")"
dec pr-52 hold "Wait for the old workers" 2026-12-27T11:00:00Z
r read-back --dir "$D" --apply >/dev/null
check "held again on the page after that, it is" "1" "$(jq '[.release.holds[] | select(.cleared == null)] | length' "$FAKE_CROW_DB")"
db '.release.holds += [{id: "h9", change: "#52", reason: "Set by the session", cleared: null}]'
dec pr-52 "" "" 2026-12-27T11:30:00Z
r read-back --dir "$D" --apply >/dev/null
check "taking the mark off ends the page's hold and no other" '["h9"]' "$(jq -c '[.release.holds[] | select(.cleared == null) | .id]' "$FAKE_CROW_DB")"
# Crow trims what it stores, and the page saves what was typed, 900 ms after the
# last key. The page is the same on every read, so the record is too.
on_52() { jq -r --arg f "$1" '[.release[$f][] | select(.change == "#52" and .cleared == null and (.reason // .question | startswith("On the page:")))] | length' "$FAKE_CROW_DB"; }
said=0
for pad in "trailing space|Drain first " $'trailing newline|Drain first\n' $'both ends|\n\t Drain first \r\n' $'no-break and zero-width space|\xc2\xa0Drain first\xe2\x80\x8b' "only spaces|   " "nothing|"; do
  for mark in hold:holds question:questions; do
    said=$((said + 4))
    dec pr-52 "${mark%%:*}" "${pad#*|}" "$(printf '2026-12-27T11:30:%02dZ' "$said")"
    r read-back --dir "$D" --apply >/dev/null; n=$(grep -vc '|show|' "$FAKE_CROW_DB.log")
    out=$(r read-back --dir "$D" --apply)
    check "${mark%%:*}, ${pad%%|*}: a second read changes nothing" "1 [] 0" "$(on_52 "${mark#*:}") $(jq -c '.record' <<<"$out") $(($(grep -vc '|show|' "$FAKE_CROW_DB.log") - n))"
    db --arg f "${mark#*:}" --arg at "$(printf '2026-12-27T11:30:%02dZ' $((said + 2)))" '.release[$f] |= map(if .cleared == null and .change == "#52" and (.reason // .question | startswith("On the page:")) then .cleared = {at: $at, note: "Ended on the card"} else . end)'
    r read-back --dir "$D" --apply >/dev/null
    check "${mark%%:*}, ${pad%%|*}: ended on the card, it stays ended" "0" "$(on_52 "${mark#*:}")"
  done
done
db '.release.holds |= map(if .id == "h9" then . else .cleared = (.cleared // {at: "2026-12-27T11:30:59Z", note: "x"}) end)'
dec pr-52 hold " " 2026-12-27T11:31:00.500Z; r read-back --dir "$D" --apply >/dev/null
dec pr-52 ship " " 2026-12-27T11:31:00.600Z; r read-back --dir "$D" --apply >/dev/null
check "OK to ship ends a hold whose note is blank" "0" "$(on_52 holds)"
check "a blank note alone asks nothing" "false" "$(noted pr-52 $' \n' 2026-12-27T11:31:00.700Z; r read-back --dir "$D" | jq '[.to_act[].id] | index("pr-52") != null')"
dec pr-52 "" "" 2026-12-27T11:31:00.800Z
# An open pull request the release waits for: pr-60 is no change of it until it
# merges, and its mark is one hold all the way.
cp "$D/items.json" "$TMP/items-60"; cp "$FAKE_CROW_DB" "$TMP/db-60"; cp -R "$B" "$TMP/dump-60"
of_60() { jq -r --arg f "$1" '[.release[$f][] | select(.reason // .question | startswith("On the page, pr-60: ") or startswith("On the page: ")) | select(.change == "#60" or .change == null) | select(.cleared == null)] | length' "$FAKE_CROW_DB"; }
changes_60() { grep -vc '|show|' "$FAKE_CROW_DB.log"; }
merge_60() { db '.release.changes += [{id: "#60", pr: 60, title: "The other half", url: "https://github.com/acme/api/pull/60", commits: ["ccc"]}]'; jq '(.items[] | select(.id == "pr-60")) |= del(.not_merged)' "$D/items.json" > "$D/x" && mv "$D/x" "$D/items.json"; }
unmerge_60() { db '.release.changes |= map(select(.id != "#60"))'; }
for mark in hold:holds question:questions; do
  cp "$TMP/db-60" "$FAKE_CROW_DB"; f="${mark#*:}"
  jq --argjson i "$(item 60 "The other half" '.id = "pr-60" | .not_merged = true')" '.items += [$i]' "$TMP/items-60" > "$D/items.json"
  dec pr-60 "${mark%%:*}" "Until it merges" 2026-12-27T11:32:00Z; r read-back --dir "$D" --apply >/dev/null
  check "${mark%%:*} on an open pull request: one on the record, on no change" "1 null" "$(of_60 "$f") $(jq -c --arg f "$f" '.release[$f][-1].change' "$FAKE_CROW_DB")"
  merge_60; n=$(changes_60); r read-back --dir "$D" --apply >/dev/null
  check "${mark%%:*}: it merged, and the same mark is still that one" "1 $n" "$(of_60 "$f") $(changes_60)"
  dec pr-60 "${mark%%:*}" "Until the workers are out" 2026-12-27T11:33:00Z; r read-back --dir "$D" --apply >/dev/null
  check "${mark%%:*}: other words replace it, on the change now" '1 "#60"' "$(of_60 "$f") $(jq -c --arg f "$f" '.release[$f][-1].change' "$FAKE_CROW_DB")"
  unmerge_60; n=$(changes_60); r read-back --dir "$D" --apply >/dev/null
  check "${mark%%:*}: the plan moved back without it, and nothing changes" "1 $n" "$(of_60 "$f") $(changes_60)"
  dec pr-60 ship "" 2026-12-27T11:34:00Z; r read-back --dir "$D" --apply >/dev/null
  check "${mark%%:*}: OK to ship ends it" "0" "$(of_60 "$f")"
  dec pr-60 "${mark%%:*}" "Until it has merged" 2026-12-27T11:35:00Z; r read-back --dir "$D" --apply >/dev/null; merge_60
  dec pr-60 ship "" 2026-12-27T11:36:00Z; r read-back --dir "$D" --apply >/dev/null
  check "${mark%%:*}: set while it was open, OK to ship after it merged ends it" "0" "$(of_60 "$f")"
  unmerge_60; dec pr-60 "${mark%%:*}" "Until it merges, please" 2026-12-27T11:37:00Z; r read-back --dir "$D" --apply >/dev/null; merge_60
  db --arg f "$f" '.release[$f] |= map(.cleared = (.cleared // {at: "2026-12-27T11:38:00Z", note: "Ended on the card"}))'
  r read-back --dir "$D" --apply >/dev/null
  check "${mark%%:*}: ended on the card before it merged, it stays ended" "0" "$(of_60 "$f")"
done
mv "$TMP/items-60" "$D/items.json"; cp "$TMP/db-60" "$FAKE_CROW_DB"; rm -rf "$B"; mv "$TMP/dump-60" "$B"
dec infra-51 hold "Not yet" 2026-12-27T11:40:00Z
r read-back --dir "$D" --apply >/dev/null
check "a hold on another repo's change names the item, not a change" "null On the page, infra-51: Not yet" "$(jq -r '.release.holds[-1] | "\(.change) \(.reason)"' "$FAKE_CROW_DB")"
echo '{"status": "SHIP IT NOW", "note": "x", "at": "2026-12-27T12:00:00Z"}' > "$B/decisions/pr-51.json"
out=$(r read-back --dir "$D")
check "a status outside the vocabulary is reported and does nothing" '["pr-51"] false' "$(jq -r '"\([.invalid[].id]) \([.to_act[].id] | index("pr-51") != null)"' <<<"$out")"
dec pr-51 question "Why?" 2026-12-27T12:00:00Z
jq '. + {result: "Answered: because."}' "$B/decisions/pr-51.json" > "$B/x" && mv "$B/x" "$B/decisions/pr-51.json"
echo '{"at": "2026-12-27T12:00:00Z"}' > "$B/seen/pr-51.json"
out=$(r read-back --dir "$D" --apply)
check "an answered question no longer waits on Claude" "null" "$(jq -c '[.to_act[].id] | index("pr-51")' <<<"$out")"
check "but it locks the tag until the operator ends it" "1" "$(jq '[.release.questions[] | select(.cleared == null)] | length' "$FAKE_CROW_DB")"
echo '{"at": "2026-12-27T11:00:00Z"}' > "$B/seen/pr-51.json"
check "one changed since the answer is a follow-up" "true" "$(r read-back --dir "$D" | jq -r '.to_act[] | select(.id == "pr-51") | .follow_up')"
db '.release.watch.state = "running"'; n=$(calls hold)
dec pr-52 hold "Too late" 2026-12-27T13:00:00Z
out=$(r read-back --dir "$D" --apply)
check "once the tag is out nothing is put on hold" "$n" "$(calls hold)"
contains "and it says so" "$(jq -r '.not_recorded' <<<"$out")" "the tag is out"
db '.release.watch.state = "planned" | .release.stopped = {at: "t", by: "x", moved_to: "acme/api@v2.5.0"} | .release.holds[-1].moved_to = "acme/api@v2.5.0"'; n=$(calls hold)
out=$(r read-back --dir "$D" --apply)
contains "nor on a release the operator stopped: it is on the next plan" "$(calls hold) $(jq -r '.not_recorded' <<<"$out")" "$n the operator stopped this release"
open_holds=$(jq '[.release.holds[] | select(.cleared == null and .moved_to == null)] | length' "$FAKE_CROW_DB")
db '.release.tests = [{title: "a", result: null, moved_to: "acme/api@v2.5.0"}, {title: "b", result: null}] | .release.replaced = {by: "acme/api@v2.5.0", at: "t"}
    | .release.objects = [{name: "Key 1", note: "Delete it", cleaned_at: null}, {name: "Key 2", cleaned_at: "t"}]
    | .release.rollback = {commands: ["x"], note: "n", approval: "rollback-1"} | .release.actions = [{kind: "tag", outcome: "pushed"}, {kind: "rerun", outcome: "started"}]'
out=$(r facts --dir "$D")
check "facts leaves out what moved to the next release" "$open_holds 1 acme/api@v2.5.0" "$(jq -r '"\(.holds | length) \(.tests.open) \(.replaced_by)"' <<<"$out")"
check "and says what is left in production, and whether a roll-back may run" '["Key 1"] true rerun started' "$(jq -r '"\([.left_in_production[].name]) \(.rollback.approved) \(.last_action.kind) \(.last_action.outcome)"' <<<"$out")"
lacks "no call tags or approves" "$(cut -d'|' -f2 "$FAKE_CROW_DB.log" | sort -u | tr '\n' ' ')" "tag"

# A hold or a question that Crow moved here from a stopped release keeps the old
# page's words. This page never had its mark.
moved_in() { # the plan after a stopped one, with a hold and a question that moved
  fresh_db; rm -f "$B/decisions"/*.json "$B/seen"/*.json
  db '.release.holds = [{id: "h1", change: "#52", reason: "On the page: needs the drain first", at: "2026-12-26T10:00:00Z", cleared: null, from: "acme/api@v2.3.9"}]
    | .release.questions = [{id: "q1", change: "#51", question: "On the page: which clients?", at: "2026-12-26T10:00:00Z", cleared: null, from: "acme/api@v2.3.9"}]'
}
still_open() { r read-back --dir "$D" --apply >/dev/null; jq -c '[(.release.holds[], .release.questions[]) | select(.cleared == null) | .id]' "$FAKE_CROW_DB"; }
moved_in; noted pr-52 "Who tested this?" 2026-12-27T09:00:00Z; noted pr-51 "And this?" 2026-12-27T09:00:00Z
check "a note alone ends no hold and no question that moved in" '["h1","q1"]' "$(still_open)"
check "and it still waits for an answer" '["pr-51","pr-52"]' "$(r read-back --dir "$D" | jq -c '[.to_act[].id]')"
dec pr-52 hold "Mine" 2026-12-27T09:10:00Z; dec pr-51 hold "" 2026-12-27T09:10:00Z
check "a mark of this page stands beside what moved in" '["h1","h2","h3","q1"]' "$(still_open)"
dec pr-52 "" "" 2026-12-27T09:20:00Z; dec pr-51 question "Why?" 2026-12-27T09:20:00Z
check "taking it off, or changing it, ends this page's own only" '["h1","q1","q2"]' "$(still_open)"
dec pr-52 ship "" 2026-12-27T09:30:00Z; dec pr-51 ship "" 2026-12-27T09:30:00Z
check "OK to ship ends what moved in too" '[]' "$(still_open)"
# An OK to ship that was there first says nothing about what moved in after it.
older() { r read-back --dir "$D" | jq -c '[.ok_is_older[] | [.record_id, .id, .from]]'; }
moved_in; dec pr-52 ship "" 2026-12-26T09:59:59.900Z; dec pr-51 ship "" 2026-12-26T09:00:00Z
check "an OK to ship from before it moved in ends neither" '["h1","q1"]' "$(still_open)"
check "and read-back names both" '[["q1","pr-51","acme/api@v2.3.9"],["h1","pr-52","acme/api@v2.3.9"]]' "$(older)"
for p in pr-51 pr-52; do jq '.note = "Tell support" | .at = "2026-12-27T09:00:00Z"' "$B/decisions/$p.json" > "$B/x" && mv "$B/x" "$B/decisions/$p.json"; done
check "a note typed since is no newer OK to ship" '["h1","q1"]' "$(still_open)"
db '.release.holds += [{id: "h2", change: "#52", reason: "On the page: mine", at: "2026-12-26T10:30:00Z", cleared: null}]'
check "a hold of this page still ends with it, whenever it was read" '["h1","q1"]' "$(still_open)"
dec pr-52 ship "" 2026-12-27T09:30:00Z
check "marked again after it moved in, it ends that one only" '["q1"]' "$(still_open)"
check "and only the other is still named" '[["q1","pr-51","acme/api@v2.3.9"]]' "$(older)"
jq 'del(.marked_at) | .at = "2026-12-27T09:40:00Z"' "$B/decisions/pr-51.json" > "$B/x" && mv "$B/x" "$B/decisions/pr-51.json"
check "a mark with no time of its own goes by the time it was saved" '[]' "$(still_open)"
# The next plan lacked #60 then, so Crow put the change in front of the words.
fresh_db; rm -f "$B/decisions"/*.json; cp "$D/items.json" "$TMP/items-m"
db '.release.holds = [{id: "h1", change: null, reason: "#60: On the page: not yet", at: "2026-12-26T10:00:00Z", cleared: null, from: "acme/api@v2.3.9"}, {id: "h2", change: null, reason: "#6: On the page: another", at: "2026-12-26T10:00:00Z", cleared: null, from: "acme/api@v2.3.9"}]
  | .release.questions = [{id: "q1", change: null, question: "#60: On the page: when?", at: "2026-12-26T10:00:00Z", cleared: null, from: "acme/api@v2.3.9"}]'
jq --argjson i "$(item 60 "The other half" '.id = "pr-60" | .not_merged = true')" '.items += [$i]' "$TMP/items-m" > "$D/items.json"
dec pr-60 hold "Mine" 2026-12-27T09:00:00Z
check "one whose change this plan lacks stands beside a mark" '["h1","h2","h3","q1"]' "$(still_open)"
dec pr-60 ship "" 2026-12-26T09:00:00Z
check "an OK to ship from before that ends its own only" '["h1","h2","q1"]' "$(still_open)"
dec pr-60 ship "" 2026-12-27T09:10:00Z
check "and OK to ship ends it" '["h2"]' "$(still_open)"
mv "$TMP/items-m" "$D/items.json"
fresh_db; rm -f "$B/decisions"/*.json; dec pr-52 hold "Wait" 2026-12-27T09:00:00Z; still_open >/dev/null
noted pr-52 "A new page, and only a note" 2026-12-27T10:00:00Z
check "nor does a note alone end a hold of this release, on a page that never had the mark" '["h1"]' "$(still_open)"
contains "the page says when the mark changed, and only then" "$(cat "$SCRIPT_DIR/page.html")" 'if (q.col === "decisions" && "status" in patch) patch.marked_at = patch.at;'

echo "== a repo with capitals in its name =="
# Crow writes owner/name in lower case; GitHub, and so every URL, as its owner did.
fresh_db
db '(.. | strings) |= (gsub("github.com/acme/api"; "github.com/Acme/Widgets") | gsub("acme/api"; "acme/widgets"))'
W="$TMP/release/widgets-v2.4.0"
r facts --dir "$W" --release acme/widgets@v2.4.0 >/dev/null
jq -s '.' <(item 51 "Retry-After on 429s" '.url = "https://github.com/Acme/Widgets/pull/51"') <(item 52 "Drop the old column" '.url = "https://github.com/Acme/Widgets/pull/52"') \
  <(item "$DIRECT" "Version bump") <(item 51 "The infra change it needs" '.url = "https://github.com/Acme/infra/pull/51"') > "$TMP/w1.json"
out=$(r add --dir "$W" --study "$TMP/w1.json")
check "its changes get the ids of this repo's, another repo's does not" '["pr-51","pr-52","c-abcdef012345","infra-51"]' "$(jq -c '.added' <<<"$out")"
check "nothing is left to study, and nothing is gone" "[] []" "$(r facts --dir "$W" | jq -c '.to_study, .gone' | paste -sd' ' -)"
out=$(r build --dir "$W"); rc=$?
check "the page builds: every change has its write-up" "0 ok" "$rc $(jq -r '.status' <<<"$out")"
mkdir -p "$W/dbdump/decisions"
jq -n '{status: "hold", note: "Wait for the client", by: "u1", at: "2026-12-27T10:00:00Z"}' > "$W/dbdump/decisions/pr-51.json"
r read-back --dir "$W" --apply >/dev/null
check "a hold on the page is on the record with its change" "#51" "$(jq -r '.release.holds[0].change' "$FAKE_CROW_DB")"
db '.list = [{id: "acme/widgets@v2.4.0", repo: "acme/widgets", version: "v2.4.0", state: null, blockers: [], change_count: 3, live_at: null}]'
out=$(r current --repo Acme/Widgets)
check "current finds the plan, whatever the case it is asked in" "acme/widgets v2.4.0 widgets-v2.4.0" "$(jq -r '"\(.repo) \(.planned[0].version) \(.planned[0].folder)"' <<<"$out")"

echo "== adopt (an old dossier) =="
O="$TMP/release-review/acme"; mkdir -p "$O/raw/decisions" "$O/raw/checks" "$O/raw/runbook"
jq -n '{title: "Acme Release Review", verdict: {level: "low", headline: "Ship", paragraphs: ["p"]}, deploy_order: ["Infra first"], blockers: [],
  repos: [{id: "api", name: "API", repo: "acme/api", from: "v2.3.0", to: "v2.4.0", how: ["A tag deploys"]}, {id: "infra", name: "Infra", repo: "acme/infra", from: "v1", to: "v2"}],
  runbook: [{id: "rb-01", phase: "Before", action: "Dry run"}, {id: "rb-02", phase: "Before", action: "Warn staff"}],
  items: [ {id: "api-51", repo: "api", pr: 51, url: "https://github.com/acme/api/pull/51", test_steps: [{id: "api-51-1", step: "Header", how: "curl", expect: "set", needs: "agent"}, {id: "api-51-2", step: "Mail", how: "look", expect: "one mail", needs: "human"}]},
           {id: "api-52", repo: "api", pr: 52, url: "https://github.com/acme/api/pull/52", test_steps: []},
           {id: "api-c", repo: "api", sha: "abcdef0", test_steps: []},
           {id: "api-40", repo: "api", pr: 40, shipped_in: "v2.3.0", test_steps: [{id: "api-40-1", step: "S", how: "h", expect: "e", needs: "agent+aws"}]},
           {id: "infra-9", repo: "infra", pr: 9, test_steps: []} ] | map(. + {title: "T", audience: "a", category: "api", before: "b", after: "a", fixes: "f", pros: ["p"], cons: ["c"], risk_level: "low", risk: "r"})}' > "$O/items.json"
echo '{"status": "hold", "note": "Not yet", "at": "t"}' > "$O/raw/decisions/api-52.json"
echo '{"status": "pass", "note": "Seen", "by": "agent"}' > "$O/raw/checks/api-51-1.json"
echo '{"done": true}' > "$O/raw/runbook/rb-01.json"
out=$(r adopt --from "$O" --dir "$TMP/release/none"); rc=$?
check "a dossier of several repos needs --repo-id" "1" "$rc"
A="$TMP/release/adopted"; mkdir -p "$A"; fresh_db; r facts --dir "$A" --release acme/api@v2.4.0 >/dev/null
out=$(r adopt --from "$O" --dir "$A" --repo-id api --now 2026-12-27T00:00:00Z); rc=$?
check "takes this repo's unshipped changes, with their old ids" '0 ["api-51","api-52","api-c"]' "$rc $(jq -c '[.items[].id]' "$A/items.json")"
check "they count as studied" "0 0" "$(r facts --dir "$A" | jq -r '"\(.to_study | length) \(.gone | length)"')"
check "the taken-over write-ups pass the check" "ok" "$(r check --dir "$A" | jq -r '.status')"
check "test steps become a case that passes check-cases" "ok 1" "$(bash "$SCRIPT_DIR/tests.sh" check-cases --dir "$A" | jq -r '"\(.status) \(.cases)"')"
check "what had run comes along as a source" "open [0]" "$(jq -r '.results["t-api-51"] | "\(.verdict) \(.covered)"' "$A/auto/review.json")"
check "decisions are listed to bring over" "#52 hold Not yet false" "$(jq -r '.decisions[0] | "\(.change) \(.decision) \(.note) \(.done)"' <<<"$out")"
check "so are the steps nobody ticked" '["Warn staff"]' "$(jq -c '[.steps_left[].action]' <<<"$out")"
out=$(r adopt --from "$O" --dir "$A" --repo-id api); rc=$?
check "it never overwrites a page that exists" "2" "$rc"
out=$(r adopt --from "$O" --dir "$TMP/release/shipped" --repo-id api --shipped v2.3.0)
check "changes that shipped unverified go to their own release" '["api-40"] 1' "$(jq -c '[.items[].id]' "$TMP/release/shipped/items.json") $(jq -r '.cases' <<<"$out")"

echo "== state (a shared job) =="
S="$TMP/job/release/api"; mkdir -p "$TMP/job"
jq '.identities = {admin: {email: "a@example.com"}}' "$D/release.json" > "$D/x" && mv "$D/x" "$D/release.json"
out=$(CROW_JOB_STATE_DIR="$TMP/job" r state pull --root "$TMP/other" --state-dir "$S"); rc=$?
check "nothing saved yet is fine" "0 null" "$rc $(jq -r '.dir' <<<"$out")"
out=$(CROW_JOB_STATE_DIR="$TMP/job" r state push --dir "$D" --state-dir "$S"); rc=$?
check "push saves the run" '0 ["slug","items.json","release.json","cases.json","artifact-url","sync.json"]' "$rc $(jq -c '.files' <<<"$out")"
lacks "never who is signed in" "$(cat "$S/release.json")" "example.com"
out=$(CROW_JOB_STATE_DIR="$TMP/job" r state pull --root "$TMP/other" --state-dir "$S")
check "pull puts it back in the same folder" "$TMP/other/api-v2.4.0" "$(jq -r '.dir' <<<"$out")"
check "with its cases and its URL" "same same" "$(cmp -s <(jq -S . "$D/cases/a.json") <(jq -S . "$TMP/other/api-v2.4.0/cases/a.json") && echo same) $(cmp -s "$D/artifact-url" "$TMP/other/api-v2.4.0/artifact-url" && echo same)"
out=$(CROW_JOB_STATE_DIR="$TMP/job" r state push --dir "$D" --state-dir "$TMP/job"); rc=$?
check "push refuses the job state itself" "2" "$rc"
out=$(CROW_JOB_STATE_DIR="$TMP/gone" r state push --dir "$D" --state-dir "$TMP/gone/release/api"); rc=$?
check "a run that has ended says so" "1" "$rc"
# A pull into a folder that has work of its own. This machine is $M1 and the
# other operator's $M2, with one job state between them.
JOB="$TMP/job2"; J="$JOB/release/api"; M1="$TMP/m1/api-v2.4.0"; M2="$TMP/m2/api-v2.4.0"; mkdir -p "$JOB" "$M1/cases"
st() { CROW_JOB_STATE_DIR="$JOB" r state "$@"; }
pull1() { st pull --root "$TMP/m1" --state-dir "$J"; }
pull2() { st pull --root "$TMP/m2" --state-dir "$J"; }
push1() { st push --dir "$M1" --state-dir "$J"; }
push2() { st push --dir "$M2" --state-dir "$J"; }
ed() { jq "$2" "$1" > "$TMP/ed" && mv "$TMP/ed" "$1"; } # ed <file> <jq program>
echo '{"verdict": {"headline": "Ship"}, "items": [{"id": "pr-1", "after": "one"}, {"id": "pr-2", "after": "two"}]}' > "$M1/items.json"
echo '{"version": "v2.4.0", "cases": {"a": 1}, "ops": {"region": "r1", "job": {"id": "job-1"}}, "clone": "/m1/api", "env": ["no org"], "identities": {"admin": {"email": "a@example.com"}}}' > "$M1/release.json"
echo '[{"id": "k", "does": "Creates one key."}]' > "$M1/cases/a.json"
echo 'https://claude.ai/artifact/one' > "$M1/artifact-url"
check "a first push" "ok" "$(push1 | jq -r '.status')"
lacks "nothing of this machine alone is in the copy" "$(cat "$J/release.json")" 'job-1\|/m1/api\|no org\|a@example.com'
rev=$(jq -r '.rev' "$J/sync.json"); push1 >/dev/null
check "a quiet push saves the same copy" "$rev" "$(jq -r '.rev' "$J/sync.json")"
# The release's own session goes on: only a job's run can push.
ed "$M1/cases/a.json" '.[0].does = "Creates one key and deletes it." | . + [{id: "n", does: "Sends one mail."}]'
ed "$M1/release.json" '.deploy_at = "2026-12-27T09:00:00Z"'
ed "$M1/items.json" '.items[0].after = "one, reworded"'
cp -R "$M1" "$TMP/m1-before"
out=$(pull1); rc=$?
check "a pull of the copy this folder came from changes nothing" "0 []" "$rc $(jq -c '.updated + .conflicts' <<<"$out")"
check "it names what is newer here" '["artifact-url","cases.json","items.json","release.json"]' "$(jq -c '(.kept + ["artifact-url"]) | map(split("/")[0]) | unique' <<<"$out")"
check "the cases, the write-ups, the settings and the sign-ins are as they were" "" "$(diff -r -x state "$TMP/m1-before" "$M1")"
push1 >/dev/null
out=$(pull2)
check "the other machine gets it all" "Creates one key and deletes it. 2 one, reworded 2026-12-27T09:00:00Z" "$(jq -r '"\(.[0].does) \(length)"' "$M2/cases/a.json") $(jq -r '.items[0].after' "$M2/items.json") $(jq -r '.deploy_at' "$M2/release.json")"
# Both go on, in different places.
ed "$M2/items.json" '.items[1].after = "two, from the other machine" | .items += [{id: "pr-3", after: "three"}]'
ed "$M2/release.json" '.order = ["infra first"] | .clone = "/m2/api"'
echo '[{"id": "z", "does": "Reads."}]' > "$M2/cases/b.json"
push2 >/dev/null
ed "$M1/items.json" '.items[0].after = "one, again" | .items += [{id: "pr-4", after: "four"}]'
ed "$M1/cases/a.json" '.[1].does = "Sends one mail to us."'
out=$(pull1); rc=$?
check "work in two places is merged" '0 [] ["pr-1","pr-2","pr-3","pr-4"]' "$rc $(jq -c '.conflicts' <<<"$out") $(jq -c '[.items[].id] | sort' "$M1/items.json")"
check "each side's words are there" "one, again|two, from the other machine|Sends one mail to us.|Reads." "$(jq -r '"\(.items[0].after)|\(.items[1].after)"' "$M1/items.json")|$(jq -r '.[1].does' "$M1/cases/a.json")|$(jq -r '.[0].does' "$M1/cases/b.json")"
check "what the pull took is named" "true true" "$(jq -r '(.updated | index("items.json/items/pr-2") != null), (.updated | index("cases.json/b.json") != null)' <<<"$out" | xargs)"
check "settings of this machine alone survive the write" '["/m1/api",["no org"],"a@example.com","job-1","r1",["infra first"]]' "$(jq -c '[.clone, .env, .identities.admin.email, .ops.job.id, .ops.region, .order]' "$M1/release.json")"
# Both change the same words.
push1 >/dev/null; pull2 >/dev/null
check "the other machine's own settings stay too" "/m2/api" "$(jq -r '.clone' "$M2/release.json")"
ed "$M2/cases/a.json" '.[0].does = "Creates two keys."'; rm "$M2/cases/b.json"; push2 >/dev/null
ed "$M1/cases/a.json" '.[0].does = "Creates one TEST key."'
out=$(push1); rc=$?
check "push never replaces a copy that was not pulled" "1 true Creates two keys." "$rc $(jq -r '.errors[0] | contains("run state pull first")' <<<"$out") $(jq -r '.["a.json"][0].does' "$J/cases.json")"
out=$(pull1)
check "the same words changed on both: this machine's stay" "Creates one TEST key." "$(jq -r '.[0].does' "$M1/cases/a.json")"
check "and the pull says so" '["cases.json/a.json/k/does"]' "$(jq -c '.conflicts' <<<"$out")"
check "with both texts in its file" '["Creates one TEST key.","Creates two keys."]' "$(jq -c '.[0] | [.here, .saved]' "$(jq -r '.conflicts_file' <<<"$out")")"
check "a case file deleted on the other machine is deleted here" "gone" "$([[ -e "$M1/cases/b.json" ]] || echo gone)"
pull1 >/dev/null
check "a second pull keeps the conflict listed" "1" "$(jq 'length' "$M1/state/job/conflicts.json")"
check "and push names it" '["cases.json/a.json/k/does"]' "$(push1 | jq -c '.unsettled')"
echo '[]' > "$M1/state/job/conflicts.json"
check "until it is settled" '[]' "$(push1 | jq -c '.unsettled')"
# Crow drops a save when another run saved first: the copy is then an old one.
cp -R "$J" "$TMP/old-copy"
ed "$M1/items.json" '.verdict.headline = "Wait"'; push1 >/dev/null
rm -rf "$J"; cp -R "$TMP/old-copy" "$J"
out=$(pull1)
check "a copy older than the last push changes nothing" 'Wait [] []' "$(jq -r '.verdict.headline' "$M1/items.json") $(jq -c '.updated' <<<"$out") $(jq -c '.conflicts' <<<"$out")"
check "and the next push is allowed" "ok Wait" "$(push1 | jq -r '.status') $(jq -r '.verdict.headline' "$J/items.json")"
# A folder that never saw the copy: nothing says which side is newer.
mkdir -p "$TMP/m3/api-v2.4.0"; echo '{"verdict": {"headline": "Mine"}, "own": 1}' > "$TMP/m3/api-v2.4.0/items.json"
out=$(st pull --root "$TMP/m3" --state-dir "$J")
check "with no common copy, a difference is a conflict and the rest is joined" 'Mine 1 4 ["items.json/verdict/headline"]' "$(jq -r '"\(.verdict.headline) \(.own) \(.items | length)"' "$TMP/m3/api-v2.4.0/items.json") $(jq -c '.conflicts' <<<"$out")"
echo '[{' > "$M1/cases/a.json"; cp "$M1/items.json" "$TMP/items-before"
ed "$M2/items.json" '.verdict.headline = "Other"'; pull2 >/dev/null; push2 >/dev/null
out=$(pull1); rc=$?
check "a broken file here stops the pull before it writes" "1 [{ " "$rc $(cat "$M1/cases/a.json") $(diff "$TMP/items-before" "$M1/items.json")"

echo '../../evil' > "$S/slug"
out=$(CROW_JOB_STATE_DIR="$TMP/job" r state pull --root "$TMP/other" --state-dir "$S"); rc=$?
check "a saved folder name can't leave the root" "1" "$rc"

echo
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
