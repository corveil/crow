#!/usr/bin/env bash
# Unit tests for release.sh (CROW-1371): items.json validation and id filling,
# assemble, the page build (placeholders, escaping, the data round-trip), the
# read-back of the four collections in every shape ArtifactData produces, the
# Markdown report, the subagent JSON extractor, and scope against real git
# repos with a fake gh.
#
# Nothing touches claude.ai or GitHub. When node is on PATH the built page's
# data block is parsed back and its inline script syntax-checked.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_SH="$SCRIPT_DIR/release.sh"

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1371-release-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

rr() { bash "$RELEASE_SH" "$@"; }

# A synthetic two-repo release. The ids are left out: assemble fills them.
PAGE="$TMP/page.json"
cat > "$PAGE" <<'JSON'
{
  "title": "Acme <Release> & Review",
  "heading": "Acme release review: api v2.4.0 and infra v0.9.0",
  "generated": "2026-10-27",
  "repos": [
    {"id": "api", "name": "API", "repo": "acme/api", "from": "v2.3.0", "to": "v2.4.0", "head": "aaaaaaaaaaaa",
     "count_label": "2 PRs", "how": ["A v* tag builds the image and rolls the API."], "live": "curl -s https://api.example.com/version"},
    {"id": "infra", "name": "Infra", "repo": "acme/infra", "from": "v0.8.0", "to": "v0.9.0", "how": ["A tag applies the saved plan."]}
  ],
  "verdict": {"level": "medium", "headline": "Ship infra, then the API.", "paragraphs": ["Nothing is high risk.", "The pipeline is new."]},
  "blockers": [{"title": "Rehearse the pipeline", "why": "New runners.", "action": "Dry run.", "soft": true}],
  "top_risks": ["First run of the new pipeline."],
  "user_visible": ["Retry-After on 429s."],
  "cleared": ["CI is green on main."],
  "progress": [{"state": "waiting", "label": "Infra v0.9.0"}],
  "runbook_intro": ["Do these in order."],
  "runbook": [
    {"phase": "Before tagging", "action": "Confirm main has not moved", "cmd": "git -C api rev-parse origin/main\ngit -C infra rev-parse origin/main"},
    {"phase": "Infra v0.9.0", "action": "Tag v0.9.0", "why": "Applies the saved plan."}
  ],
  "rollback": [{"repo": "api", "text": "Redeploy v2.3.0.", "cmd": "deploy v2.3.0"}],
  "agent_notes": ["Read-only cloud calls only."],
  "method": ["Read every PR at main."]
}
JSON
STUDY_A="$TMP/study-a.json"
cat > "$STUDY_A" <<'JSON'
[
  {"repo": "api", "pr": 51, "title": "Retry-After on 429s", "url": "https://github.com/acme/api/pull/51",
   "category": "api", "audience": "API clients", "before": "No header.", "after": "A Retry-After header.",
   "fixes": "Clients retry blind.", "pros": ["Better backoff"], "cons": ["None found"], "risk_level": "low", "risk": "Header only.",
   "test_steps": [
     {"step": "Header present", "how": "curl -sI https://api.example.com/limited", "expect": "Retry-After is set", "needs": "agent"},
     {"step": "Dashboard looks right", "how": "Open the dashboard", "expect": "No gaps", "needs": "human", "when": "the next morning"}
   ]},
  {"repo": "api", "pr": 52, "title": "Staff sessions </script><script>alert(1)</script> and <!-- a comment", "category": "security",
   "audience": "Staff", "before": "7-day cookies.", "after": "12-hour sessions.", "fixes": "Stolen cookies.",
   "pros": ["Real logout"], "cons": ["Everyone signs in again once"], "risk_level": "medium", "risk": "A new, empty table.",
   "questions": ["Are 12 hours enough?"],
   "test_steps": [
     {"step": "Migration applied", "how": "Query the logs", "expect": "One event", "needs": "agent+aws", "baseline": "the session count"},
     {"step": "Optional deep check", "how": "Look closer", "expect": "Fine", "needs": "agent", "optional": true}
   ]}
]
JSON
STUDY_B="$TMP/study-b.json"
cat > "$STUDY_B" <<'JSON'
{"items": [
  {"repo": "infra", "pr": 7, "title": "Latency alarm", "category": "infra", "audience": "On-call", "before": "No alarm.",
   "after": "An alarm.", "fixes": "Slow gateways go unnoticed.", "pros": ["Pages on-call"], "cons": ["Could be noisy"],
   "risk_level": "low", "risk": "Additive.", "test_steps": [{"step": "Alarm exists", "how": "describe-alarms", "expect": "OK state", "needs": "agent+aws"}]},
  {"repo": "api", "label": "infra", "pr": 9, "not_merged": true, "title": "Pin the worker image", "category": "infra",
   "audience": "Nobody directly", "before": "Mutable tag.", "after": "Pinned tag.", "fixes": "Surprise deploys.",
   "pros": ["Reviewed deploys"], "cons": ["A restart"], "risk_level": "high", "risk": "Restarts the worker.", "blocker": "Conflicts with main."}
]}
JSON

ITEMS="$TMP/items.json"

# mutate <jq filter> → path of a copy of $ITEMS with the filter applied
n_mut=0
mutate() {
  n_mut=$((n_mut+1))
  local f="$TMP/mut-$n_mut.json"
  jq "$1" "$ITEMS" > "$f"
  printf '%s' "$f"
}

echo "== check --study =="
out=$(rr check --study "$STUDY_A"); rc=$?
check "a valid study file exits 0" "0" "$rc"
check "counts its items and steps" '{"items":2,"steps":4}' "$(jq -c '{items, steps}' <<<"$out")"
out=$(rr check --study "$STUDY_B"); rc=$?
check "an {items} study file is valid too" "0" "$rc"
jq '.[0].risk_level = "huge" | .[0].test_steps[0].needs = "robot" | del(.[1].before) | .[1].pros = []' "$STUDY_A" > "$TMP/bad-study.json"
out=$(rr check --study "$TMP/bad-study.json"); rc=$?
check "a bad study file exits 1" "1" "$rc"
errs=$(jq -r '.errors | join(" | ")' <<<"$out")
contains "names the risk level" "$errs" "item 1: risk_level must be one of high, medium, low"
contains "names the needs" "$errs" "step 1: needs must be one of agent, agent+aws, agent+staff, human"
contains "names a missing before" "$errs" "item 2: before is required"
contains "an empty pros list fails" "$errs" "item 2: pros is required"
echo '{"x": 1}' > "$TMP/not-study.json"
out=$(rr check --study "$TMP/not-study.json"); rc=$?
check "a study file that is neither an array nor {items} exits 1" "1" "$rc"
out=$(rr check --study "$STUDY_A" --items "$PAGE"); rc=$?
check "--study with --items exits 2" "2" "$rc"

echo "== assemble =="
out=$(rr assemble --page "$PAGE" --study "$STUDY_A" --study "$STUDY_B" --out "$ITEMS"); rc=$?
check "assemble exits 0" "0" "$rc"
check "assigns every id" '{"items":4,"steps":5,"runbook":2}' "$(jq -c .assigned <<<"$out")"
check "items keep the study order" '["api-51","api-52","infra-7","infra-9"]' "$(jq -c '[.items[].id]' "$ITEMS")"
check "a label prefixes the id" "infra-9" "$(jq -r '.items[3].id' "$ITEMS")"
check "step ids are {item id}-{n}" '["api-51-1","api-51-2"]' "$(jq -c '[.items[0].test_steps[].id]' "$ITEMS")"
check "runbook ids are rb-NN" '["rb-01","rb-02"]' "$(jq -c '[.runbook[].id]' "$ITEMS")"
check "the id comes first in each item" "id" "$(jq -r '.items[0] | keys_unsorted[0]' "$ITEMS")"
check "summary counts risk" '{"high":1,"medium":1,"low":2}' "$(jq -c .risk <<<"$out")"
check "summary counts needs" '{"agent":2,"agent+aws":2,"agent+staff":0,"human":1}' "$(jq -c .needs <<<"$out")"
contains "warns about a high-risk item with no steps" "$(jq -r '.warnings | join(" | ")' <<<"$out")" 'item "infra-9" is high risk but has no test steps'
out=$(rr assemble --page "$PAGE" --study "$STUDY_A" --out "$ITEMS"); rc=$?
check "assemble refuses to overwrite items.json" "2" "$rc"
contains "says why" "$out" "Its ids are the page's db keys"
cp "$ITEMS" "$TMP/items-keep.json"
out=$(rr assemble --page "$PAGE" --study "$STUDY_A" --out "$TMP/forced.json"); rc=$?
out=$(rr assemble --page "$PAGE" --study "$STUDY_B" --out "$TMP/forced.json" --force); rc=$?
check "--force overwrites" "0" "$rc"
check "--force wrote the new items" '["infra-7","infra-9"]' "$(jq -c '[.items[].id]' "$TMP/forced.json")"
jq '. + {items: [{"repo": "api"}]}' "$PAGE" > "$TMP/page-with-items.json"
out=$(rr assemble --page "$TMP/page-with-items.json" --study "$STUDY_A" --out "$TMP/x.json"); rc=$?
check "a page.json carrying items exits 2" "2" "$rc"
echo '"text"' > "$TMP/scalar.json"
out=$(rr assemble --page "$PAGE" --study "$TMP/scalar.json" --out "$TMP/y.json"); rc=$?
check "a study file that is not a list exits 2" "2" "$rc"
jq '.[1].title = ""' "$STUDY_A" > "$TMP/study-bad-title.json"
out=$(rr assemble --page "$PAGE" --study "$TMP/study-bad-title.json" --out "$TMP/z.json"); rc=$?
check "assemble reports validation errors with exit 1" "1" "$rc"
check "and still writes the file so it can be fixed" "yes" "$([[ -f "$TMP/z.json" ]] && echo yes || echo no)"

echo "== ids =="
# A new runbook step inserted mid-list, a new test step, a new item: each gets
# the next free number, and no existing id moves.
f=$(mutate '.runbook = [.runbook[0], {"phase": "Before tagging", "action": "Send the heads-up"}, .runbook[1]]
            | .items[0].test_steps += [{"step": "New", "how": "h", "expect": "e", "needs": "agent"}]
            | .items += [{"repo": "infra", "pr": 8, "title": "t", "category": "c", "audience": "a", "before": "b", "after": "a",
                          "fixes": "f", "pros": ["p"], "cons": ["c"], "risk_level": "low", "risk": "r",
                          "test_steps": [{"step": "s", "how": "h", "expect": "e", "needs": "agent"}]}]')
out=$(rr ids --items "$f"); rc=$?
check "ids exits 0" "0" "$rc"
check "ids counts what it filled" '{"items":1,"steps":2,"runbook":1}' "$(jq -c .assigned <<<"$out")"
check "an inserted runbook step gets the next number" '["rb-01","rb-03","rb-02"]' "$(jq -c '[.runbook[].id]' "$f")"
check "a new step continues its item's numbering" '["api-51-1","api-51-2","api-51-3"]' "$(jq -c '[.items[0].test_steps[].id]' "$f")"
check "a new item gets {repo}-{pr}" "infra-8" "$(jq -r '.items[4].id' "$f")"
before=$(jq -c . "$f")
rr ids --items "$f" >/dev/null
check "ids is idempotent" "$before" "$(jq -c . "$f")"
f=$(mutate '.items[0].test_steps[0].id = "api-51-7" | .items[0].test_steps += [{"step": "n", "how": "h", "expect": "e", "needs": "agent"}]')
rr ids --items "$f" >/dev/null
check "numbering continues after the highest id" "api-51-8" "$(jq -r '.items[0].test_steps[2].id' "$f")"
f=$(mutate '.items += [{"repo": "api", "title": "No PR", "category": "c", "audience": "a", "before": "b", "after": "a",
                        "fixes": "f", "pros": ["p"], "cons": ["c"], "risk_level": "low", "risk": "r"}]')
out=$(rr ids --items "$f"); rc=$?
check "an item with no id and no pr exits 1" "1" "$rc"
contains "asks for an id" "$(jq -r '.errors | join(" | ")' <<<"$out")" 'item "No PR" has no id and no pr'
# A runbook step removed after its release never hands its id (and its old
# tick in the db) to a new step: runbook_seq remembers the highest number.
check "assemble records the highest runbook number" "2" "$(jq -r '.runbook_seq' "$ITEMS")"
f=$(mutate '.runbook = [.runbook[0]] + [{"phase": "Next release", "action": "Tag the next version"}]')
rr ids --items "$f" >/dev/null
check "a new step after a removed one skips its number" '["rb-01","rb-03"]' "$(jq -c '[.runbook[].id]' "$f")"
check "and runbook_seq moves up" "3" "$(jq -r '.runbook_seq' "$f")"
f=$(mutate 'del(.runbook_seq) | .runbook += [{"phase": "p", "action": "a"}]')
rr ids --items "$f" >/dev/null
check "a page from before runbook_seq numbers from its runbook" '["rb-01","rb-02","rb-03"]' "$(jq -c '[.runbook[].id]' "$f")"

echo "== check =="
out=$(rr check --items "$ITEMS"); rc=$?
check "valid items exit 0" "0" "$rc"
check "counts per repo" '[{"id":"api","items":3,"steps":4},{"id":"infra","items":1,"steps":1}]' "$(jq -c .repos <<<"$out")"

expect_error() { # expect_error <description> <jq mutation> <needle>
  local f out rc
  f=$(mutate "$2")
  out=$(rr check --items "$f"); rc=$?
  check "$1 exits 1" "1" "$rc"
  contains "$1 names the problem" "$(jq -r '.errors | join(" | ")' <<<"$out")" "$3"
}
expect_error "duplicate item id" '.items[1].id = "api-51"' 'item id "api-51" is used more than once'
expect_error "duplicate step id" '.items[1].test_steps[0].id = "api-52-2"' 'step id "api-52-2" is used more than once'
expect_error "step id outside its item" '.items[1].test_steps[0].id = "api-51-9"' 'must start with "api-52-"'
expect_error "a slash in an id" '.items[0].id = "api/51"' 'may use only letters, digits'
expect_error "a missing item id" 'del(.items[0].id)' 'id is missing; run release.sh ids'
expect_error "a missing step id" 'del(.items[0].test_steps[0].id)' 'step 1: id is missing'
expect_error "a missing runbook id" 'del(.runbook[0].id)' 'runbook step 1: id is missing'
expect_error "a runbook id that is not rb-NN" '.runbook[0].id = "step-1"' 'must look like rb-01'
expect_error "duplicate runbook id" '.runbook[1].id = "rb-01"' 'runbook id "rb-01" is used more than once'
expect_error "an unknown repo" '.items[0].repo = "web"' 'repo must be one of api, infra'
expect_error "an unknown risk level" '.items[0].risk_level = "spicy"' 'risk_level must be one of high, medium, low'
expect_error "an unknown needs" '.items[0].test_steps[0].needs = "robot"' 'needs must be one of agent, agent+aws, agent+staff, human'
expect_error "a step without how" 'del(.items[0].test_steps[0].how)' 'how is required'
expect_error "a step without expect" '.items[0].test_steps[0].expect = ""' 'expect is required'
expect_error "a non-boolean optional" '.items[0].test_steps[0].optional = "yes"' 'optional must be true or false'
expect_error "a fractional pr" '.items[0].pr = 5.5' 'pr must be a positive whole number'
expect_error "a non-http url" '.items[0].url = "javascript:alert(1)"' 'url must be an http(s) URL'
expect_error "no cons" 'del(.items[0].cons)' 'cons is required'
expect_error "no title" 'del(.title)' 'title is required'
expect_error "no repos" '.repos = []' 'repos must be a non-empty array'
expect_error "duplicate repo id" '.repos[1].id = "api"' 'repo id "api" is used more than once'
expect_error "a repo without from" 'del(.repos[0].from)' 'repo 1 (api): from is required'
expect_error "no verdict" 'del(.verdict)' 'verdict is required'
expect_error "a bad verdict level" '.verdict.level = "meh"' 'verdict: level must be one of high, medium, low'
expect_error "a verdict without paragraphs" '.verdict.paragraphs = []' 'verdict: paragraphs is required'
expect_error "a bad progress state" '.progress[0].state = "shipping"' 'state must be one of done, running, waiting, held'
expect_error "a blocker without why" 'del(.blockers[0].why)' 'blocker 1: why is required'
expect_error "a non-boolean soft" '.blockers[0].soft = 1' 'soft must be true or false'
expect_error "a finding without title" '.findings = [{"why": "x"}]' 'finding 1: title is required'
expect_error "a bad generated date" '.generated = "yesterday"' 'generated must be a date'
expect_error "a top_risks that is not a list" '.top_risks = "x"' 'top_risks must be an array of strings'
expect_error "no items" '.items = []' 'items must be a non-empty array'
expect_error "a bad checked_at" '.checked_at = "this morning"' 'checked_at must be an ISO 8601 time'
expect_error "a bad studied_at" '.studied_at = "2026-12-11"' 'studied_at must be an ISO 8601 time'
expect_error "a bad added date" '.items[0].added = "Dec 11"' 'added must be a date, YYYY-MM-DD'
expect_error "a bad sha" '.items[0].sha = "not-a-sha"' 'sha must be a commit hash'
expect_error "a bad runbook_seq" '.runbook_seq = -1' 'runbook_seq must be a whole number'
expect_error "a bad retired list" '.retired = ["api/51"]' 'retired must be an array of item and runbook ids'
expect_error "a retired id back on the page" '.retired = ["api-51"]' 'item id "api-51" was retired when it shipped'
expect_error "a retired runbook id back on the page" '.retired = ["rb-01"]' 'runbook id "rb-01" was retired'
expect_error "a to_guessed that is not a boolean" '.repos[0].to_guessed = "yes"' 'to_guessed must be true or false'
expect_error "no items on a page that never shipped" '.items = []' 'items must be a non-empty array'
f=$(mutate '.checked_at = "2026-12-11T08:30:00Z" | .studied_at = "2026-12-10T08:30:00.123+01:00" | .check_note = "Nothing new."
            | .items[0].added = "2026-12-10" | .items[0].sha = "abc1234" | .retired = ["api-40"] | .repos[0].since_sha = "abc"')
out=$(rr check --items "$f"); rc=$?
check "the daily check's fields are valid" "0" "$rc"
f=$(mutate '.repos += [{"id": "web", "name": "Web", "from": "v1", "to": "v2"}] | del(.runbook)')
out=$(rr check --items "$f"); rc=$?
check "an empty repo and no runbook are only warnings" "0" "$rc"
contains "warns about the empty repo" "$(jq -r '.warnings | join(" | ")' <<<"$out")" 'repo "web" has no changes'
contains "warns about the missing runbook" "$(jq -r '.warnings | join(" | ")' <<<"$out")" 'the page has no runbook'
printf 'not json' > "$TMP/bad.json"
out=$(rr check --items "$TMP/bad.json"); rc=$?
check "unparseable items exit 2" "2" "$rc"
out=$(rr check --items "$TMP/missing.json"); rc=$?
check "a missing items file exits 2" "2" "$rc"

echo "== build =="
OUTPAGE="$TMP/out/page.html"
out=$(rr build --items "$ITEMS" --out "$OUTPAGE" --url-file "$TMP/no-url-yet"); rc=$?
check "build exits 0 before there is an artifact-url" "0" "$rc"
check "build reports no url yet" "null" "$(jq -r .url <<<"$out")"
html=$(cat "$OUTPAGE")
lacks "no data placeholder left" "$html" "__RELEASE_DATA__"
lacks "no title placeholder left" "$html" "__RELEASE_TITLE__"
check "the title is HTML-escaped" "<title>Acme &lt;Release&gt; &amp; Review</title>" "$(head -n 1 "$OUTPAGE")"
check "item text cannot close the data block" "0" "$(grep -c '</script><script>alert' "$OUTPAGE")"
data_line=$(grep -A1 'id="release-data"' "$OUTPAGE" | tail -n 1)
lacks "item text cannot open a comment in the data block" "$data_line" "<!--"
# The backslash is built at run time: a literal backslash-u escape in this
# file would be one more thing to keep from being decoded.
bs=$(printf "%s" "\\")
check "the escaped text is still in the data" "1" "$(grep -cF "Staff sessions ${bs}u003c/script>" "$OUTPAGE")"
check "exactly one data block" "1" "$(grep -c 'id="release-data"' "$OUTPAGE")"
contains "the page subscribes to checks, and reads seen" "$html" 'const COLS = ["decisions", "checks", "runbook", "notes", "seen"]'
contains "the page reads the db through claude.use" "$html" 'c.use("db")'
contains "the page asks whether the viewer may write" "$html" 'user.can("data.write")'
# The tab panels are display: grid, which beats the browser's own [hidden]
# rule: without this every tab renders at once.
contains "hidden tab panels stay hidden" "$html" '[hidden] { display: none !important; }'

echo "https://claude.ai/artifact/AbC123  " > "$TMP/artifact-url"
out=$(rr build --items "$ITEMS" --out "$OUTPAGE" --url-file "$TMP/artifact-url"); rc=$?
check "build with --url-file exits 0" "0" "$rc"
check "build reports the url" "https://claude.ai/artifact/AbC123" "$(jq -r .url <<<"$out")"
check "the url is embedded for the agent brief" "1" "$(grep -cF '"url":"https://claude.ai/artifact/AbC123"' "$OUTPAGE")"
lacks "items.json itself is not changed" "$(cat "$ITEMS")" "AbC123"
out=$(rr build --items "$ITEMS" --out "$OUTPAGE" --url "javascript:alert(1)"); rc=$?
check "a non-http url exits 2" "2" "$rc"
out=$(rr build --items "$ITEMS" --out "$OUTPAGE" --url "https://x" --url-file "$TMP/artifact-url"); rc=$?
check "--url with --url-file exits 2" "2" "$rc"

echo "== build: items as data =="
DOSSIER="$TMP/acme-dossier"
mkdir -p "$DOSSIER"
out=$(rr build --items "$ITEMS" --out "$DOSSIER/page.html" --url-file "$DOSSIER/artifact-url" --now 2026-12-11T08:30:00Z); rc=$?
check "build exits 0" "0" "$rc"
contains "build writes the items as data next to the page" "$(jq -r .items_out <<<"$out")" "acme-dossier/published/items.json"
E=$(cat "$DOSSIER/published/items.json")
check "the envelope keeps the decision-page contract" \
  '{"contract":"decision-page/1","surface":"crow-release-review","title":"Acme <Release> & Review","run_id":"acme-dossier","run_at":"2026-12-11T08:30:00Z","page_url":null}' \
  "$(jq -c 'del(.items)' <<<"$E")"
check "items go in page order, tab by tab" '["api-51","api-52","infra-9","infra-7"]' "$(jq -c '[.items[].id]' <<<"$E")"
check "every item has every field" '["choices","evidence","group","id","recommend","risk","summary","title","url"]' "$(jq -c '[.items[] | keys] | unique | .[0]' <<<"$E")"
check "choices are the three buttons" '[{"value":"ship","label":"OK to ship","hint":null},{"value":"question","label":"Question","hint":null},{"value":"hold","label":"Hold","hint":null}]' \
  "$(jq -c '.items[0].choices' <<<"$E")"
check "an item reads as summary, risk, url and group" \
  '{"summary":"Clients retry blind.","risk":{"level":"low","text":"Header only."},"url":"https://github.com/acme/api/pull/51","group":"api","recommend":null}' \
  "$(jq -c '.items[0] | {summary, risk, url, group, recommend}' <<<"$E")"
check "a blocker recommends Hold" '{"choice":"hold","text":"Hold","why":"Conflicts with main."}' "$(jq -c '.items[2].recommend' <<<"$E")"
lacks "no decision, result or test step goes in the data" "$E" '"test_steps"'
echo "https://claude.ai/artifact/D0ss1er" > "$DOSSIER/artifact-url"
rr build --items "$ITEMS" --out "$DOSSIER/page.html" --url-file "$DOSSIER/artifact-url" >/dev/null
check "after the first publish the data carries page_url" "https://claude.ai/artifact/D0ss1er" "$(jq -r .page_url "$DOSSIER/published/items.json")"
out=$(rr build --items "$ITEMS" --out "$DOSSIER/page.html" --items-out "$ITEMS"); rc=$?
check "--items-out may not overwrite the items file" "2" "$rc"
out=$(rr build --items "$ITEMS" --out "$DOSSIER/page.html" --now yesterday); rc=$?
check "a bad --now exits 2" "2" "$rc"

if command -v node >/dev/null 2>&1; then
  rt=$(node -e '
    const fs = require("fs");
    const html = fs.readFileSync(process.argv[1], "utf8");
    const m = html.match(/<script type="application\/json" id="release-data">\n([\s\S]*?)\n<\/script>/);
    const data = JSON.parse(m[1]);
    const src = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
    const same = JSON.stringify(Object.assign({}, src, {url: data.url})) === JSON.stringify(data);
    const code = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(x => x[1]);
    new Function(code[0]);
    console.log(same + " " + code.length);
  ' "$OUTPAGE" "$ITEMS" 2>&1)
  check "data round-trips and the page script parses (node)" "true 1" "$rt"
else
  echo "  skip: node not on PATH (data round-trip + script parse)"
fi

f=$(mutate '.items[1].id = "api-51"')
out=$(rr build --items "$f" --out "$TMP/never.html"); rc=$?
check "invalid items fail the build" "1" "$rc"
check "no page is written for invalid items" "no" "$([[ -e "$TMP/never.html" ]] && echo yes || echo no)"
grep -v '^__RELEASE_DATA__$' "$SCRIPT_DIR/page.html" > "$TMP/broken-template.html"
out=$(rr build --items "$ITEMS" --out "$TMP/x.html" --template "$TMP/broken-template.html"); rc=$?
check "a template without the data line exits 2" "2" "$rc"
contains "names the missing marker" "$out" "__RELEASE_DATA__"
out=$(rr build --items "$ITEMS"); rc=$?
check "build without --out exits 2" "2" "$rc"

echo "== readback =="
RAW="$TMP/raw"
mkdir -p "$RAW/checks" "$RAW/decisions" "$RAW/notes" "$RAW/runbook"
# out_dir files are bare doc bodies, one per doc, named <doc_id>.json.
echo '{"status": "pass", "note": "Retry-After: 30", "by": "agent", "at": "2026-10-27T16:08:00Z"}' > "$RAW/checks/api-51-1.json"
echo '{"status": "", "note": "Baseline: 412 sessions", "by": "agent", "at": "2026-10-27T15:00:00Z"}' > "$RAW/checks/api-52-1.json"
echo '{"status": "fail", "note": "", "by": "u_operator1234567890abcd", "at": "2026-10-27T16:10:00Z"}' > "$RAW/checks/infra-7-1.json"
echo '{"status": "maybe", "note": 4, "by": 9, "at": "x"}' > "$RAW/checks/api-99-1.json"
echo '{"value": "hold", "at": "2026-10-27T15:30:00Z"}' > "$RAW/decisions/api-52.json"
echo '{"value": "ship", "at": "2026-10-27T15:31:00Z"}' > "$RAW/decisions/api-51.json"
echo '{"value": "yes"}' > "$RAW/decisions/infra-7.json"
echo '{"text": "Do we warn staff first?", "at": "2026-10-27T15:32:00Z"}' > "$RAW/notes/api-52.json"
echo '{"text": "old item", "at": "x"}' > "$RAW/notes/api-1.json"
echo '{"done": true, "at": "2026-10-27T15:00:00Z"}' > "$RAW/runbook/rb-01.json"
printf '{"done": tru' > "$RAW/runbook/rb-02.json"

out=$(rr readback --items "$ITEMS" --data "$RAW"); rc=$?
check "readback exits 0" "0" "$rc"
check "counts" '{"items":4,"shipped":0,"steps":5,"pass":1,"fail":1,"pending":3,"noted":1,"set_by_people":1,"ship":1,"question":0,"hold":1,"undecided":2,"notes":1,"to_act":1,"runbook_done":1,"runbook_total":2}' "$(jq -c .counts <<<"$out")"
check "per-repo counts" '[{"id":"api","pass":1,"fail":0,"pending":3,"hold":1},{"id":"infra","pass":0,"fail":1,"pending":0,"hold":0}]' "$(jq -c '[.repos[] | {id, pass, fail, pending, hold}]' <<<"$out")"
check "to_run skips done, optional and people steps" '["api-52-1"]' "$(jq -c '[.to_run[].id]' <<<"$out")"
check "to_run carries how and expect" '{"how":"Query the logs","expect":"One event"}' "$(jq -c '.to_run[0] | {how, expect}' <<<"$out")"
check "the agent may write over its own baseline" "true" "$(jq -r '.to_run[0].agent_may_write' <<<"$out")"
check "for_people lists the human step" '["api-51-2"]' "$(jq -c '[.for_people[].id]' <<<"$out")"
check "a recorded baseline is not needed again" '[]' "$(jq -c '.baselines_needed' <<<"$out")"
check "time_gated lists steps with a when" '[{"id":"api-51-2","when":"the next morning"}]' "$(jq -c '[.time_gated[] | {id, when}]' <<<"$out")"
check "failed carries the owner" '[{"id":"infra-7-1","owner":"viewer"}]' "$(jq -c '[.failed[] | {id, owner}]' <<<"$out")"
check "passed carries the evidence" "Retry-After: 30" "$(jq -r '.passed[0].note' <<<"$out")"
check "a person's tick is not the agent's to overwrite" "false" "$(jq -r '.steps[] | select(.id == "infra-7-1") | .owner == "agent"' <<<"$out")"
check "decisions per value" '{"ship":["api-51"],"question":[],"hold":["api-52"],"undecided":["infra-7","infra-9"]}' "$(jq -c .decisions <<<"$out")"
check "notes carry the decision" '[{"id":"api-52","decision":"hold","text":"Do we warn staff first?"}]' "$(jq -c '[.notes[] | {id, decision, text}]' <<<"$out")"
check "the runbook's next step" '{"id":"rb-02","phase":"Infra v0.9.0","action":"Tag v0.9.0"}' "$(jq -c .runbook.next <<<"$out")"
check "orphans from every collection" '["checks:api-99-1","notes:api-1"]' "$(jq -c '[.orphans[] | "\(.collection):\(.id)"]' <<<"$out")"
check "invalid fields are reported" '["checks:api-99-1:status","checks:api-99-1:note","checks:api-99-1:by","decisions:infra-7:value","runbook:rb-02:doc"]' \
  "$(jq -c '[.invalid[] | "\(.collection):\(.id):\(.field)"]' <<<"$out")"
check "an invalid decision reads as none" '""' "$(jq -c '.items[] | select(.id == "infra-7") | .decision' <<<"$out")"
check "an unreadable runbook doc reads as not done" "false" "$(jq -r '.runbook.steps[1].done' <<<"$out")"
check "out_dir files carry no version" "null" "$(jq -c '.steps[0].version' <<<"$out")"
check "write says how to record each step" '{"api-51-1":"update","api-51-2":"set","api-52-1":"update","api-52-2":"set","infra-7-1":"leave"}' \
  "$(jq -c '[.steps[] | {(.id): .write}] | add' <<<"$out")"
check "docs Claude may update with no version known need a pin" '["checks:api-51-1","checks:api-52-1","runbook:rb-02","decisions:api-52"]' \
  "$(jq -c '[.pins_needed[] | "\(.collection):\(.id)"]' <<<"$out")"
check "a runbook tick with no by is a person's" '{"owner":null,"write":"leave"}' "$(jq -c '.runbook.steps[0] | {owner, write}' <<<"$out")"
check "to_run carries the write mode" '{"exists":true,"write":"update"}' "$(jq -c '.to_run[0] | {exists, write}' <<<"$out")"
check "items carry their step counts" '{"id":"api-51","pass":1,"fail":0,"pending":1}' "$(jq -c '.items[0] | {id, pass, fail, pending}' <<<"$out")"

rm "$RAW/checks/api-52-1.json"
out=$(rr readback --items "$ITEMS" --data "$RAW" --repo api)
check "a step with a baseline and nothing recorded needs one" '["api-52-1"]' "$(jq -c '[.baselines_needed[].id]' <<<"$out")"
check "--repo narrows to_run" '["api-52-1"]' "$(jq -c '[.to_run[].id]' <<<"$out")"
out=$(rr readback --items "$ITEMS" --data "$RAW" --repo infra)
check "--repo infra has nothing to run" '[]' "$(jq -c '.to_run' <<<"$out")"
check "--repo keeps the full counts" "5" "$(jq -r '.counts.steps' <<<"$out")"
out=$(rr readback --items "$ITEMS" --data "$RAW" --repo web); rc=$?
check "an unknown --repo exits 2" "2" "$rc"

# A viewer who unticked a step leaves an empty doc: nothing to clobber.
echo '{"status": "", "note": "", "by": "u_operator1234567890abcd", "at": "x"}' > "$RAW/checks/api-52-1.json"
out=$(rr readback --items "$ITEMS" --data "$RAW")
check "an empty doc a person left is safe to write" "true" "$(jq -r '.to_run[] | select(.id == "api-52-1") | .agent_may_write' <<<"$out")"
echo '{"status": "", "note": "Holding this one", "by": "u_operator1234567890abcd", "at": "x"}' > "$RAW/checks/api-52-1.json"
out=$(rr readback --items "$ITEMS" --data "$RAW")
check "a person's note is not safe to overwrite" "false" "$(jq -r '.to_run[] | select(.id == "api-52-1") | .agent_may_write' <<<"$out")"
check "and its write mode is leave" "leave" "$(jq -r '.to_run[] | select(.id == "api-52-1") | .write' <<<"$out")"
check "a leave is never in pins_needed" '["api-51-1"]' "$(jq -c '[.pins_needed[] | select(.collection == "checks") | .id]' <<<"$out")"
# A page that couldn't learn the viewer's id writes by "viewer": still a person.
echo '{"status": "pass", "note": "Baseline: 412 sessions", "by": "viewer", "at": "x"}' > "$RAW/checks/api-52-1.json"
out=$(rr readback --items "$ITEMS" --data "$RAW")
check "by viewer reads as a person" '{"owner":"viewer","write":"leave"}' "$(jq -c '.steps[] | select(.id == "api-52-1") | {owner, write}' <<<"$out")"

mkdir -p "$TMP/fresh"
out=$(rr readback --items "$ITEMS" --data "$TMP/fresh")
check "a fresh page has everything pending" '{"pending":5,"undecided":4,"runbook_done":0}' "$(jq -c '.counts | {pending, undecided, runbook_done}' <<<"$out")"
check "a fresh page needs its baselines" '["api-52-1"]' "$(jq -c '[.baselines_needed[].id]' <<<"$out")"
mkdir -p "$TMP/wrong"; echo x > "$TMP/wrong/other.txt"
out=$(rr readback --items "$ITEMS" --data "$TMP/wrong"); rc=$?
check "a directory with none of the collections exits 2" "2" "$rc"
out=$(rr readback --items "$ITEMS" --data "$TMP/nowhere"); rc=$?
check "a missing data directory exits 2" "2" "$rc"
out=$(rr readback --items "$ITEMS"); rc=$?
check "readback without --data exits 2" "2" "$rc"
f=$(mutate '.items[1].id = "api-51"')
out=$(rr readback --items "$f" --data "$RAW"); rc=$?
check "readback refuses invalid items" "2" "$rc"

# The inline `ArtifactData list` output, one {id, data, version} per line, saved
# as a file per collection; and the array and {id: doc} map shapes.
mkdir -p "$TMP/inline"
cat > "$TMP/inline/checks" <<'JSON'
{"id":"api-51-1","data":{"status":"pass","note":"ok","by":"agent","at":"2026-10-27T16:08:00Z"},"version":3,"updatedAt":"2026-10-27T16:08:01Z"}
{"id":"infra-7-1","data":{"status":"fail","note":"no alarm","by":"agent","at":"2026-10-27T16:08:00Z"},"version":1,"updatedAt":"2026-10-27T16:08:01Z"}
JSON
jq -s . <<'JSON' > "$TMP/inline/decisions"
{"id":"infra-9","data":{"value":"question","at":"x"},"version":2}
JSON
echo '{"rb-02": {"done": true, "at": "x"}}' > "$TMP/inline/runbook"
out=$(rr readback --items "$ITEMS" --data "$TMP/inline")
check "JSON Lines input reads the statuses" '{"pass":1,"fail":1}' "$(jq -c '.counts | {pass, fail}' <<<"$out")"
check "JSON Lines input keeps the version" "3" "$(jq -r '.steps[] | select(.id == "api-51-1") | .version' <<<"$out")"
check "an array of docs reads the same" '["infra-9"]' "$(jq -c .decisions.question <<<"$out")"
check "an array keeps the decision's version" "2" "$(jq -r '.items[] | select(.id == "infra-9") | .decision_version' <<<"$out")"
check "an {id: doc} map reads the same" '{"id":"rb-02","done":true}' "$(jq -c '.runbook.steps[1] | {id, done}' <<<"$out")"
check "with versions known, nothing needs a pin" '[]' "$(jq -c '.pins_needed' <<<"$out")"

# Runbook write modes: Claude ticks only a new doc, its own, or an empty one.
mkdir -p "$TMP/rb/runbook"
echo '{"done": true, "at": "x", "by": "agent"}' > "$TMP/rb/runbook/rb-01.json"
out=$(rr readback --items "$ITEMS" --data "$TMP/rb")
check "an absent runbook doc is a set" "set" "$(jq -r '.runbook.steps[1].write' <<<"$out")"
check "Claude's own tick is an update that needs a pin" '{"owner":"agent","write":"update","pin":["runbook:rb-01"]}' \
  "$(jq -c '{owner: .runbook.steps[0].owner, write: .runbook.steps[0].write, pin: [.pins_needed[] | "\(.collection):\(.id)"]}' <<<"$out")"
echo '{"done": false, "at": "x", "by": "u_operator1234567890abcd"}' > "$TMP/rb/runbook/rb-01.json"
out=$(rr readback --items "$ITEMS" --data "$TMP/rb")
check "a person's untick is left alone" '{"owner":"viewer","write":"leave"}' "$(jq -c '.runbook.steps[0] | {owner, write}' <<<"$out")"
check "and is not in pins_needed" '[]' "$(jq -c '.pins_needed' <<<"$out")"
echo '{"done": false, "at": "x"}' > "$TMP/rb/runbook/rb-01.json"
out=$(rr readback --items "$ITEMS" --data "$TMP/rb")
check "an empty runbook doc is safe to update" "update" "$(jq -r '.runbook.steps[0].write' <<<"$out")"

echo "== readback: the decision-page shape =="
NEW="$TMP/raw-new"
mkdir -p "$NEW/decisions" "$NEW/notes"
echo '{"status": "question", "note": "Do staff need warning?", "by": "u_op", "at": "2026-12-11T09:00:00Z"}' > "$NEW/decisions/api-52.json"
echo '{"status": "ship", "note": "", "by": "u_op", "at": "2026-12-11T09:01:00Z"}' > "$NEW/decisions/api-51.json"
echo '{"status": "hold", "note": "", "by": "u_op", "at": "x", "result": "Pending: asking about the revert", "ticket": "https://github.com/acme/infra/issues/12"}' > "$NEW/decisions/infra-9.json"
# An older page's docs: {value} kept the decision and `notes` the note. A
# viewer who then cleared the decision on the new page wrote status null.
echo '{"value": "hold", "at": "x", "status": null, "by": "u_op"}' > "$NEW/decisions/infra-7.json"
echo '{"text": "Older note on 7", "at": "2026-10-27T15:32:00Z"}' > "$NEW/notes/infra-7.json"
echo '{"text": "A note the new doc replaced", "at": "x"}' > "$NEW/notes/api-52.json"
out=$(rr readback --items "$ITEMS" --data "$NEW"); rc=$?
check "readback reads the decision-page shape" "0" "$rc"
check "status is the decision" '{"ship":["api-51"],"question":["api-52"],"hold":["infra-9"],"undecided":["infra-7"]}' "$(jq -c .decisions <<<"$out")"
check "status null wins over an older value" '""' "$(jq -c '.items[] | select(.id == "infra-7") | .decision' <<<"$out")"
check "the doc's note wins over a notes doc" "Do staff need warning?" "$(jq -r '.items[] | select(.id == "api-52") | .note' <<<"$out")"
check "an older page's note still reads back" "Older note on 7" "$(jq -r '.items[] | select(.id == "infra-7") | .note' <<<"$out")"
check "by, ticket and result read back" '{"by":"u_op","ticket":"https://github.com/acme/infra/issues/12","result":"Pending: asking about the revert"}' \
  "$(jq -c '.items[] | select(.id == "infra-9") | {by, ticket, result}' <<<"$out")"
check "waiting on Claude: a question, a note, a hold with an interim result" '["api-52","infra-7","infra-9"]' "$(jq -c '[.to_act[].id]' <<<"$out")"
check "an OK to ship with no note waits on nobody" "false" "$(jq -c '[.to_act[].id] | index("api-51") != null' <<<"$out")"
check "Claude updates a doc that exists" '{"write":"update","base":null}' "$(jq -c '.to_act[0] | {write, base}' <<<"$out")"
check "legacy docs are counted" "1" "$(jq -r .legacy <<<"$out")"
echo '{"result": "Answered on the page: a heads-up goes out at 09:00."}' > "$TMP/result.json"
jq -s '.[0] + .[1]' "$NEW/decisions/api-52.json" "$TMP/result.json" > "$TMP/r.json" && mv "$TMP/r.json" "$NEW/decisions/api-52.json"
out=$(rr readback --items "$ITEMS" --data "$NEW")
check "a final result takes it off the list" '["infra-7","infra-9"]' "$(jq -c '[.to_act[].id]' <<<"$out")"
# The page lives for days: a follow-up after Claude's answer waits on Claude
# again. With each result Claude writes the item's seen doc, {at}: the
# decision's at it acted on. The page writes a new at on every change.
cp "$NEW/decisions/api-52.json" "$TMP/api-52-saved.json"
mkdir -p "$NEW/seen"
echo '{"at": "2026-12-11T09:00:00Z"}' > "$NEW/seen/api-52.json"
out=$(rr readback --items "$ITEMS" --data "$NEW")
check "a result for the at Claude saw stays off the list" '["infra-7","infra-9"]' "$(jq -c '[.to_act[].id]' <<<"$out")"
check "with no seen doc yet, Claude sets one with its result" '{"at":"x","seen":null,"seen_write":"set"}' \
  "$(jq -c '.to_act[] | select(.id == "infra-9") | {at, seen, seen_write}' <<<"$out")"
jq '. + {status: "hold", note: "New concern next day: EU staff too?", at: "2026-12-12T09:00:00.000Z"}' \
  "$TMP/api-52-saved.json" > "$NEW/decisions/api-52.json"
out=$(rr readback --items "$ITEMS" --data "$NEW")
check "a change after Claude's result is back on the list, as a follow-up" '[["api-52",true,"hold"],["infra-7",false,""],["infra-9",false,"hold"]]' \
  "$(jq -c '[.to_act[] | [.id, .follow_up, .decision]]' <<<"$out")"
check "with the earlier result to read, and the at to write to its seen doc" \
  '{"result":"Answered on the page: a heads-up goes out at 09:00.","at":"2026-12-12T09:00:00.000Z","seen":"2026-12-11T09:00:00Z","seen_write":"update"}' \
  "$(jq -c '.to_act[0] | {result, at, seen, seen_write}' <<<"$out")"
check "an out_dir seen doc needs a pin, like its decision" '["decisions:api-52","seen:api-52"]' \
  "$(jq -c '[.pins_needed[] | select(.id == "api-52") | "\(.collection):\(.id)"]' <<<"$out")"
echo '{"at": "2026-12-12T09:00:00.000Z"}' > "$NEW/seen/api-52.json"
out=$(rr readback --items "$ITEMS" --data "$NEW")
check "answered again, it leaves the list" '["infra-7","infra-9"]' "$(jq -c '[.to_act[].id]' <<<"$out")"
echo '{"at": 5}' > "$NEW/seen/api-52.json"
out=$(rr readback --items "$ITEMS" --data "$NEW")
check "a seen at that isn't a string is reported, and the result read as final" '["seen:api-52:at"] ["infra-7","infra-9"]' \
  "$(jq -c '[.invalid[] | select(.collection == "seen") | "\(.collection):\(.id):\(.field)"]' <<<"$out") $(jq -c '[.to_act[].id]' <<<"$out")"
rm -r "$NEW/seen"
cp "$TMP/api-52-saved.json" "$NEW/decisions/api-52.json"
rm "$NEW/decisions/infra-7.json"
out=$(rr readback --items "$ITEMS" --data "$NEW")
check "a note with no decision doc is set, carrying the note" '{"write":"set","base":{"status":null,"note":"Older note on 7","by":null,"at":"2026-10-27T15:32:00Z"}}' \
  "$(jq -c '.to_act[] | select(.id == "infra-7") | {write, base}' <<<"$out")"
echo '{"status": "maybe", "note": 3, "ticket": "javascript:x", "result": 5}' > "$NEW/decisions/infra-7.json"
out=$(rr readback --items "$ITEMS" --data "$NEW")
check "bad decision fields are reported, never trusted" '["decisions:infra-7:status","decisions:infra-7:note","decisions:infra-7:ticket","decisions:infra-7:result"]' \
  "$(jq -c '[.invalid[] | "\(.collection):\(.id):\(.field)"]' <<<"$out")"
check "and read as no decision" '{"decision":"","ticket":null,"result":null}' "$(jq -c '.items[] | select(.id == "infra-7") | {decision, ticket, result}' <<<"$out")"
# Docs of a change that shipped and was retired are its release's record.
mkdir -p "$NEW/checks" "$NEW/runbook"
echo '{"status": "ship"}' > "$NEW/decisions/api-40.json"
echo '{"status": "pass", "note": "ok", "by": "agent"}' > "$NEW/checks/api-40-1.json"
echo '{"done": true}' > "$NEW/runbook/rb-01.json"
echo '{"done": true}' > "$NEW/runbook/rb-07.json"
echo '{"text": "stray"}' > "$NEW/notes/api-41.json"
mkdir -p "$NEW/seen"
echo '{"at": "x"}' > "$NEW/seen/api-40.json"
echo '{"at": "x"}' > "$NEW/seen/api-41.json"
f=$(mutate '.retired = ["api-40"] | .runbook = [.runbook[1]] | .runbook_seq = 2')
out=$(rr readback --items "$f" --data "$NEW")
check "a runbook step removed by hand is an orphan, even below runbook_seq" '["notes:api-41","runbook:rb-01","runbook:rb-07","seen:api-41"]' \
  "$(jq -c '[.orphans[] | "\(.collection):\(.id)"]' <<<"$out")"
f=$(mutate '.retired = ["api-40", "rb-01"] | .runbook = [.runbook[1]] | .runbook_seq = 2')
out=$(rr readback --items "$f" --data "$NEW")
check "retired docs are not orphans" '["notes:api-41","runbook:rb-07","seen:api-41"]' "$(jq -c '[.orphans[] | "\(.collection):\(.id)"]' <<<"$out")"
check "they are counted as retired" '{"checks":1,"decisions":1,"notes":0,"runbook":1,"seen":1}' "$(jq -c .retired <<<"$out")"

echo "== report =="
md=$(rr report --items "$ITEMS" --data "$RAW"); rc=$?
check "report exits 0" "0" "$rc"
check "the report starts with the heading" "# Acme release review: api v2.4.0 and infra v0.9.0" "$(head -n 1 <<<"$md")"
contains "the report has the verdict" "$md" "## Verdict: Medium risk"
contains "the report has the do-first item" "$md" "- **Do first: Rehearse the pipeline** New runners. **Action:** Dry run."
contains "the report has each repo" "$md" "## Infra: v0.8.0 → v0.9.0"
contains "the report ticks a passed step" "$md" "- [x] **Header present** (\`agent\`, \`api-51-1\`)"
contains "the report marks a failed step" "$md" "- [ ] **Alarm exists** (\`agent+aws\`, \`infra-7-1\`) — **FAILED**"
contains "the report shows the evidence" "$md" "Evidence (agent): Retry-After: 30"
contains "the report shows the decision" "$md" "decision: **Hold**"
contains "the report shows the note" "$md" "- **Note on the page:** Do we warn staff first?"
contains "the report ticks the runbook" "$md" "1. [x] **Before tagging: Confirm main has not moved** (\`rb-01\`)"
contains "the report indents every line of a command" "$md" $'   git -C api rev-parse origin/main\n   git -C infra rev-parse origin/main'
contains "the report has the rollback" "$md" "## Rollback"
md=$(rr report --items "$ITEMS"); rc=$?
check "report without --data exits 0" "0" "$rc"
contains "with no data nothing is ticked" "$md" "- [ ] **Header present**"
out=$(rr report --items "$ITEMS" --out "$TMP/report.md"); rc=$?
check "report --out exits 0" "0" "$rc"
check "report --out writes the file" "# Acme release review: api v2.4.0 and infra v0.9.0" "$(head -n 1 "$TMP/report.md")"

echo "== extract =="
T="$TMP/agent.jsonl"
cat > "$T" <<'JSONL'
{"type":"user","message":{"role":"user","content":"Study PRs 51 and 52. ```json\n[\"from the prompt\"]\n```"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Plan:\n```json\n{\"draft\": true}\n```"}]}}
not json at all
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"hand_back","input":{"result":"Done.\n```json\n[{\"pr\": 51}, {\"pr\": 52}]\n```"}}]}}
JSONL
out=$(rr extract --transcript "$T" --out "$TMP/x/group.json"); rc=$?
check "extract exits 0" "0" "$rc"
check "extract finds the JSON inside a tool_use input" '[{"pr":51},{"pr":52}]' "$(jq -c . "$TMP/x/group.json")"
check "extract reports the shape" '{"type":"array","length":2}' "$(jq -c '{type, length}' <<<"$out")"
cat > "$TMP/two.jsonl" <<'JSONL'
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"```json\n[1]\n```\nthen\n```json\n[2, 3]\n```"}]}}
JSONL
rr extract --transcript "$TMP/two.jsonl" --out "$TMP/two.json" >/dev/null
check "extract takes the last block in a message" "[2,3]" "$(jq -c . "$TMP/two.json")"
cat > "$TMP/out.md" <<'MD'
Here it is:
```json
{"items": [1]}
```
MD
rr extract --transcript "$TMP/out.md" --out "$TMP/md.json" >/dev/null
check "extract reads saved Markdown output" '{"items":[1]}' "$(jq -c . "$TMP/md.json")"
cat > "$TMP/none.jsonl" <<'JSONL'
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"No JSON here."}]}}
JSONL
out=$(rr extract --transcript "$TMP/none.jsonl" --out "$TMP/none.json"); rc=$?
check "no block exits 2" "2" "$rc"
contains "says there was no block" "$out" "no closed"
cat > "$TMP/broken.jsonl" <<'JSONL'
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"```json\n[1, 2\n```"}]}}
JSONL
out=$(rr extract --transcript "$TMP/broken.jsonl" --out "$TMP/broken.json"); rc=$?
check "an invalid block exits 2" "2" "$rc"
contains "says the block is not JSON" "$out" "is not valid JSON"
cat > "$TMP/open.jsonl" <<'JSONL'
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"```json\n[1, 2]"}]}}
JSONL
out=$(rr extract --transcript "$TMP/open.jsonl" --out "$TMP/open.json"); rc=$?
check "an unclosed block exits 2" "2" "$rc"

echo "== scope =="
if command -v git >/dev/null 2>&1; then
  G="$TMP/git"
  mkdir -p "$G"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  git init -q --bare "$G/origin.git"
  git -C "$G/origin.git" symbolic-ref HEAD refs/heads/main
  git init -q -b main "$G/work" 2>/dev/null || { git init -q "$G/work"; git -C "$G/work" checkout -q -b main; }
  commit() { echo "$1" >> "$G/work/f.txt"; git -C "$G/work" add f.txt; git -C "$G/work" commit -q -m "$1"; git -C "$G/work" rev-parse HEAD; }
  c0=$(commit "Initial")
  c1=$(commit "Old change (#10)")
  git -C "$G/work" tag -a v2.3.0 -m v2.3.0
  c2=$(commit "Retry-After on 429s (#51)")
  c3=$(commit "Fix a typo")
  c4=$(commit "Staff sessions (#52)")
  git -C "$G/work" tag v2.4.0-rc1 "$c3"
  git -C "$G/work" remote add origin "$G/origin.git"
  git -C "$G/work" push -q origin main --tags
  git clone -q "$G/origin.git" "$G/clone"
  : "$c0" "$c1"

  mkdir -p "$TMP/gh"
  cat > "$TMP/fake-gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_GH_DIR/calls"
[[ -f "$FAKE_GH_DIR/fail" ]] && { echo "HTTP 401: Bad credentials" >&2; exit 1; }
case "$*" in
  *"--state merged"*) cat "$FAKE_GH_DIR/merged.json" ;;
  *"--state open"*)   cat "$FAKE_GH_DIR/open.json" ;;
  "api repos/acme/api/commits/"*"/pulls")
    [[ -f "$FAKE_GH_DIR/pulls-fail" ]] && { echo "HTTP 502" >&2; exit 1; }
    sha="${2#repos/acme/api/commits/}"; sha="${sha%/pulls}"
    if [[ -f "$FAKE_GH_DIR/pulls-$sha.json" ]]; then cat "$FAKE_GH_DIR/pulls-$sha.json"; else echo '[]'; fi ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
SH
  chmod +x "$TMP/fake-gh"
  jq -n --arg c2 "$c2" --arg c4 "$c4" '[
    {number: 52, title: "Staff sessions", url: "https://github.com/acme/api/pull/52", mergedAt: "2026-10-26T10:00:00Z",
     mergeCommit: {oid: $c4}, author: {login: "dana"}, labels: [{name: "security"}], baseRefName: "main"},
    {number: 51, title: "Retry-After on 429s", url: "https://github.com/acme/api/pull/51", mergedAt: "2026-10-25T10:00:00Z",
     mergeCommit: {oid: $c2}, author: {login: "sam"}, labels: [], baseRefName: "main"},
    {number: 60, title: "Merged to a release branch", url: "https://github.com/acme/api/pull/60", mergedAt: "2026-10-25T11:00:00Z",
     mergeCommit: {oid: "0000000000000000000000000000000000000000"}, author: {login: "sam"}, labels: [], baseRefName: "release"}
  ]' > "$TMP/gh/merged.json"
  echo '[{"number": 9, "title": "Pin the worker", "url": "https://github.com/acme/infra/pull/9", "isDraft": false,
          "reviewDecision": "APPROVED", "mergeable": "CONFLICTING", "baseRefName": "main", "headRefName": "pin", "labels": [], "updatedAt": "x"},
         {"number": 3, "title": "Old draft", "url": "https://github.com/acme/infra/pull/3", "isDraft": true,
          "reviewDecision": null, "mergeable": "MERGEABLE", "baseRefName": "main", "headRefName": "d", "labels": [{"name": "wip"}], "updatedAt": "x"}]' > "$TMP/gh/open.json"

  scope() { GH_BIN="$TMP/fake-gh" FAKE_GH_DIR="$TMP/gh" bash "$RELEASE_SH" scope "$@"; }
  out=$(scope --repo acme/api --path "$G/clone" --out "$TMP/scope/api.json"); rc=$?
  check "scope exits 0" "0" "$rc"
  S=$(cat "$TMP/scope/api.json")
  check "since defaults to the newest v* tag reachable from main" "v2.4.0-rc1" "$(jq -r .since <<<"$S")"
  check "head is origin's default branch" "$c4" "$(jq -r .head <<<"$S")"
  check "target is origin's default branch" "origin/main" "$(jq -r .target <<<"$S")"
  check "only PRs merged since the tag" '[52]' "$(jq -c '[.prs[].pr]' <<<"$S")"

  out=$(scope --repo acme/api --path "$G/clone" --since v2.3.0 --out "$TMP/scope/api.json"); rc=$?
  S=$(cat "$TMP/scope/api.json")
  check "an explicit --since" "v2.3.0" "$(jq -r .since <<<"$S")"
  check "the summary line" '{"commits":3,"prs":2,"direct_commits":1,"to_study":3,"open_prs":2}' "$(jq -c .counts <<<"$out")"
  check "no warnings on a clean range" '[]' "$(jq -c .warnings <<<"$out")"
  check "only the unmatched commit is looked up" "1" "$(grep -c "commits/$c3/pulls" "$TMP/gh/calls")"
  check "PRs come oldest first, matched by merge commit" '[51,52]' "$(jq -c '[.prs[].pr]' <<<"$S")"
  check "a PR carries its author and labels" '{"author":"dana","labels":["security"]}' "$(jq -c '.prs[1] | {author, labels}' <<<"$S")"
  check "a PR merged elsewhere is left out" "0" "$(jq '[.prs[] | select(.pr == 60)] | length' <<<"$S")"
  check "a commit with no PR is a direct commit" '[{"subject":"Fix a typo","pr_hint":null,"via_pr":null,"covered":false}]' \
    "$(jq -c '[.direct_commits[] | {subject, pr_hint, via_pr, covered}]' <<<"$S")"

  # A rebase-merged PR: only its last commit is the merge commit, so its
  # earlier commit is unmatched. The lookup ties it to the PR already listed.
  echo '[{"number": 52, "merged_at": "2026-10-26T10:00:00Z"}]' > "$TMP/gh/pulls-$c3.json"
  out=$(scope --repo acme/api --path "$G/clone" --since v2.3.0 --out "$TMP/scope/api.json")
  check "a rebase-merged PR's earlier commit is covered" '{"via_pr":52,"covered":true}' "$(jq -c '.direct_commits[0] | {via_pr, covered}' "$TMP/scope/api.json")"
  check "a covered commit isn't counted to study" "2" "$(jq -r .counts.to_study <<<"$out")"
  rm "$TMP/gh/pulls-$c3.json"

  touch "$TMP/gh/pulls-fail"
  out=$(scope --repo acme/api --path "$G/clone" --since v2.3.0 --out "$TMP/scope/api.json"); rc=$?
  check "a failed lookup does not fail scope" "0" "$rc"
  contains "but warns" "$(jq -r '.warnings | join(" | ")' <<<"$out")" "could not look up the PR for 1 direct commits"
  rm "$TMP/gh/pulls-fail"

  cp "$TMP/gh/merged.json" "$TMP/gh/merged-keep.json"
  jq '. + [range(0; 997) | {number: (1000 + .), title: "old", url: "https://github.com/acme/api/pull/1", mergedAt: "2026-10-01T00:00:00Z",
                             mergeCommit: {oid: "1111111111111111111111111111111111111111"}, author: null, labels: [], baseRefName: "main"}]' \
    "$TMP/gh/merged-keep.json" > "$TMP/gh/merged.json"
  out=$(scope --repo acme/api --path "$G/clone" --since v2.3.0 --out "$TMP/scope/api.json")
  contains "hitting gh's 1000-PR limit warns" "$(jq -r '.warnings | join(" | ")' <<<"$out")" "returned 1000 merged PRs, its limit"
  mv "$TMP/gh/merged-keep.json" "$TMP/gh/merged.json"
  check "open PRs, sorted, with review state" '[{"pr":3,"draft":true,"labels":["wip"]},{"pr":9,"review":"APPROVED","mergeable":"CONFLICTING"}]' \
    "$(jq -c '[.open_prs[] | if .pr == 3 then {pr, draft, labels} else {pr, review, mergeable} end]' <<<"$S")"
  check "the merged search starts a day before the tag" "1" "$(grep -c 'merged:>=' "$TMP/gh/calls" | awk '{print ($1 > 0)}')"

  # Unmatched (#N) subjects keep their hint: a rebase-merged PR's other commits.
  jq '[.[] | select(.number != 51)]' "$TMP/gh/merged.json" > "$TMP/gh/m2.json" && mv "$TMP/gh/m2.json" "$TMP/gh/merged.json"
  scope --repo acme/api --path "$G/clone" --since v2.3.0 --out "$TMP/scope/api.json" >/dev/null
  check "a (#N) subject with no matched PR keeps its hint" "51" "$(jq -r '.direct_commits[] | select(.subject | startswith("Retry")) | .pr_hint' "$TMP/scope/api.json")"
  # The search missed #51, but the lookup still finds it: study it as a PR.
  echo '[{"number": 51, "merged_at": "2026-10-25T10:00:00Z"}, {"number": 49, "merged_at": null}]' > "$TMP/gh/pulls-$c2.json"
  scope --repo acme/api --path "$G/clone" --since v2.3.0 --out "$TMP/scope/api.json" >/dev/null
  check "the lookup names a PR the search missed, and it isn't covered" '{"via_pr":51,"covered":false}' \
    "$(jq -c '.direct_commits[] | select(.subject | startswith("Retry")) | {via_pr, covered}' "$TMP/scope/api.json")"

  out=$(scope --repo acme/api --path "$G/clone" --since v2.3.0 --target "$c3" --out "$TMP/scope/t.json"); rc=$?
  check "an explicit --target" "$c3" "$(jq -r .head "$TMP/scope/t.json")"

  # The daily check: --studied is the head the page last studied. Everything
  # in the range that it reaches was studied then.
  rm -f "$TMP/gh/pulls-$c2.json"
  out=$(scope --repo acme/api --path "$G/clone" --since v2.3.0 --studied "${c2:0:12}" --out "$TMP/scope/s.json"); rc=$?
  check "scope --studied exits 0" "0" "$rc"
  check "it records the studied commit" "${c2:0:12} $c2" "$(jq -r '"\(.studied_ref) \(.studied)"' "$TMP/scope/s.json")"
  # (#51 is a direct commit here: the search above stopped returning it.)
  check "a PR after it wasn't studied" '[{"pr":52,"studied":false}]' "$(jq -c '[.prs[] | {pr, studied}]' "$TMP/scope/s.json")"
  check "the commit it names was, a later one wasn't" '[{"subject":"Retry-After on 429s (#51)","studied":true},{"subject":"Fix a typo","studied":false}]' \
    "$(jq -c '[.direct_commits[] | {subject, studied}]' "$TMP/scope/s.json")"
  out=$(scope --repo acme/api --path "$G/clone" --since v2.3.0 --studied 0123456789ab --out "$TMP/scope/s.json"); rc=$?
  check "an unknown studied commit does not fail scope" "0" "$rc"
  contains "but warns that everything counts as new" "$(jq -r '.warnings | join(" | ")' <<<"$out")" "is not in this clone"
  check "and marks nothing" "null null" "$(jq -r '"\(.studied) \(.prs[0].studied)"' "$TMP/scope/s.json")"
  scope --repo acme/api --path "$G/clone" --since v2.3.0 --out "$TMP/scope/s.json" >/dev/null
  check "without --studied no row carries the mark" "0" "$(jq '[.prs[], .direct_commits[] | select(has("studied"))] | length' "$TMP/scope/s.json")"

  git init -q "$G/notags"
  echo x > "$G/notags/a"; git -C "$G/notags" add a; git -C "$G/notags" commit -q -m one
  git -C "$G/notags" remote add origin "$G/notags"
  out=$(scope --repo acme/api --path "$G/notags" --target HEAD --out "$TMP/scope/n.json"); rc=$?
  check "no v* tag exits 2" "2" "$rc"
  contains "and says to pass --since" "$out" "pass --since"
  out=$(scope --repo acme/api --path "$G/clone" --since "$c4" --target "$c2" --out "$TMP/scope/n.json"); rc=$?
  check "a --since that is not an ancestor exits 2" "2" "$rc"
  contains "says so" "$out" "is not an ancestor"
  touch "$TMP/gh/fail"
  out=$(scope --repo acme/api --path "$G/clone" --out "$TMP/scope/n.json"); rc=$?
  check "a gh failure exits 2" "2" "$rc"
  contains "and passes gh's message on" "$out" "Bad credentials"
  rm "$TMP/gh/fail"
  out=$(scope --repo not-a-repo --path "$G/clone" --out "$TMP/scope/n.json"); rc=$?
  check "a malformed --repo exits 2" "2" "$rc"
  out=$(scope --repo acme/api --path "$TMP" --out "$TMP/scope/n.json"); rc=$?
  check "a path that is not a checkout exits 2" "2" "$rc"

  # A PR merged after the last check, and a tag cut on it before this one:
  # it shipped, and is in neither range. scope --studied lists it.
  scope --repo acme/api --path "$G/clone" --studied "$c4" --out "$TMP/scope/u.json" >/dev/null
  check "with nothing shipped past the studied head, none is listed" '[]' "$(jq -c .shipped_unstudied "$TMP/scope/u.json")"
  c5=$(commit "Late fix (#53)")
  git -C "$G/work" tag v2.4.0 "$c5"
  git -C "$G/work" push -q origin main --tags
  out=$(scope --repo acme/api --path "$G/clone" --studied "$c4" --out "$TMP/scope/u.json"); rc=$?
  check "scope sees the release past the studied head" "0 v2.4.0" "$rc $(jq -r .since "$TMP/scope/u.json")"
  check "and lists what it shipped unstudied" "[{\"sha\":\"$c5\",\"subject\":\"Late fix (#53)\",\"pr_hint\":53}]" "$(jq -c .shipped_unstudied "$TMP/scope/u.json")"
  scope --repo acme/api --path "$G/clone" --since v2.3.0 --studied "$c4" --out "$TMP/scope/u.json" >/dev/null
  check "a range that starts before the studied head lists none" '[]' "$(jq -c .shipped_unstudied "$TMP/scope/u.json")"
  scope --repo acme/api --path "$G/clone" --out "$TMP/scope/u.json" >/dev/null
  check "without --studied it is unknown" 'null' "$(jq -c .shipped_unstudied "$TMP/scope/u.json")"
else
  echo "  skip: git not on PATH (scope)"
fi

echo "== compare / advance (the daily check) =="
# A dossier studied at api aaaa… and infra bbbb…. The scopes below stand in for
# release.sh scope --studied, so no git or gh is needed.
DD="$TMP/daily"
mkdir -p "$DD"
A40=$(printf 'a%.0s' {1..40}); B40=$(printf 'b%.0s' {1..40}); S1=$(printf '1%.0s' {1..40}); S2=$(printf '2%.0s' {1..40})
jq --arg b "${B40:0:12}" '.repos[1].head = $b | .repos[1].repo = "acme/infra" | .studied_at = "2026-12-10T08:30:00Z"' "$ITEMS" > "$DD/items.json"
# scope_json <repo> <head> <studied> <since> <since_sha> <prs> <open> [direct] [shipped_unstudied]
scope_json() {
  jq -n --arg repo "$1" --arg head "$2" --arg studied "$3" --arg since "$4" --arg since_sha "$5" \
        --argjson prs "$6" --argjson open "$7" --argjson direct "${8:-[]}" --argjson unstudied "${9:-[]}" \
    '{status: "ok", repo: $repo, head: $head, head_short: $head[0:12], since: $since, since_sha: $since_sha,
      studied_ref: $studied[0:12], studied: $studied, shipped_unstudied: $unstudied,
      prs: [$prs[] | {pr: .[0], title: "PR \(.[0])", url: "https://github.com/\($repo)/pull/\(.[0])", sha: .[1], studied: .[2]}],
      open_prs: [$open[] | {pr: ., title: "open \(.)"}],
      direct_commits: $direct}'
}
scope_json acme/api "$A40" "$A40" v2.3.0 "$S1" "[[51, \"c51\", true], [52, \"c52\", true]]" '[]' > "$DD/api.json"
scope_json acme/infra "$B40" "$B40" v0.8.0 "$S2" '[[7, "c7", true]]' '[9]' > "$DD/infra.json"
dc() { rr compare --items "$DD/items.json" --scope "$DD/api.json" --scope "$DD/infra.json" --now 2026-12-11T08:30:00Z; }
da() { rr advance --items "$DD/items.json" --scope "$DD/api.json" --scope "$DD/infra.json" --now "${NOW_DA:-2026-12-11T08:30:00Z}" "$@"; }

out=$(dc); rc=$?
check "compare exits 0" "0" "$rc"
check "nothing moved" '{"status":"unchanged","count":0}' "$(jq -c '{status, count: .to_study.count}' <<<"$out")"
check "the note says so, with the study's date" "Nothing new on main since the last study (2026-12-10)." "$(jq -r .check_note <<<"$out")"
cp "$DD/items.json" "$DD/before.json"
out=$(da); rc=$?
check "advance with nothing moved exits 0" "0" "$rc"
check "it only stamps the check" '{"change":"unchanged","added":[],"retired":[]}' "$(jq -c '{change, added, retired}' <<<"$out")"
check "checked_at and check_note are the page's as-of line" '{"checked_at":"2026-12-11T08:30:00Z","check_note":"Nothing new on main since the last study (2026-12-10)."}' \
  "$(jq -c '{checked_at, check_note}' "$DD/items.json")"
check "the study's date stays" "2026-12-10T08:30:00Z" "$(jq -r .studied_at "$DD/items.json")"
check "each repo now records its full head and range start" "$A40 $S1" "$(jq -r '.repos[0] | "\(.head) \(.since_sha)"' "$DD/items.json")"
check "the items are as they were" "$(jq -c .items "$DD/before.json")" "$(jq -c .items "$DD/items.json")"
check "and the count label stays" "2 PRs" "$(jq -r '.repos[0].count_label' "$DD/items.json")"
echo '[]' > "$TMP/empty-study.json"
cp "$STUDY_A" "$TMP/again.json"
out=$(da --study "$TMP/again.json"); rc=$?
check "a study with nothing moved exits 1" "1" "$rc"
contains "and says there is nothing to add" "$out" "nothing moved on main"
check "items.json is untouched" "2026-12-11T08:30:00Z" "$(jq -r .checked_at "$DD/items.json")"

echo "-- main moved: a new PR, a direct commit, an open PR merged"
A2=$(printf 'c%.0s' {1..40}); B2=$(printf 'd%.0s' {1..40}); H1=$(printf 'e%.0s' {1..40})
scope_json acme/api "$A2" "$A40" v2.3.0 "$S1" "[[51, \"c51\", true], [52, \"c52\", true], [53, \"c53\", false]]" '[]' \
  "[{\"sha\": \"$H1\", \"subject\": \"Hotfix\", \"date\": \"x\", \"pr_hint\": null, \"via_pr\": null, \"covered\": false, \"studied\": false}]" > "$DD/api.json"
scope_json acme/infra "$B2" "$B40" v0.8.0 "$S2" '[[7, "c7", true], [9, "c9", false]]' '[]' > "$DD/infra.json"
out=$(dc)
check "compare sees it" "moved" "$(jq -r .status <<<"$out")"
check "only the new commits are to study" '{"count":2,"prs":["acme/api#53"],"direct":["Hotfix"]}' \
  "$(jq -c '{count: .to_study.count, prs: [.to_study.prs[].key], direct: [.to_study.direct_commits[].subject]}' <<<"$out")"
check "a not-merged item whose PR merged is named" '["infra-9"]' "$(jq -c '[.repos[].merged[]]' <<<"$out")"
check "the note sums it up" "API: 2 new changes; Infra: 1 open PR merged." "$(jq -r .check_note <<<"$out")"
out=$(da); rc=$?
check "advance without studying them exits 1" "1" "$rc"
contains "and names the PR" "$(jq -r '.errors | join(" | ")' <<<"$out")" "acme/api#53 is new on main and has no item"
check "items.json is untouched" "$A40" "$(jq -r '.repos[0].head' "$DD/items.json")"
cat > "$TMP/study-new.json" <<JSON
[{"repo": "api", "pr": 53, "url": "https://github.com/acme/api/pull/53", "title": "Faster search", "category": "api",
  "audience": "Everyone", "before": "Slow.", "after": "Fast.", "fixes": "Slow search.", "pros": ["Speed"], "cons": ["None found"],
  "risk_level": "medium", "risk": "A new index.", "test_steps": [{"step": "Index exists", "how": "psql", "expect": "it does", "needs": "agent+aws"}]},
 {"repo": "api", "id": "api-hotfix", "sha": "${H1:0:9}", "title": "Hotfix", "category": "ops", "audience": "Nobody",
  "before": "b", "after": "a", "fixes": "f", "pros": ["p"], "cons": ["c"], "risk_level": "low", "risk": "r"}]
JSON
out=$(da --study "$TMP/study-new.json"); rc=$?
check "advance with the study exits 0" "0" "$rc"
check "it adds just the new items" '{"change":"moved","added":["api-53","api-hotfix"]}' "$(jq -c '{change, added}' <<<"$out")"
check "new items are dated and get ids" '[{"id":"api-53","added":"2026-12-11","steps":["api-53-1"]},{"id":"api-hotfix","added":"2026-12-11","steps":[]}]' \
  "$(jq -c '[.items[] | select(.added != null) | {id, added, steps: [(.test_steps // [])[].id]}]' "$DD/items.json")"
check "the merged PR is no longer not_merged" "null" "$(jq -c '.items[] | select(.id == "infra-9") | .not_merged' "$DD/items.json")"
check "the study moved to the new heads" "$A2 $B2" "$(jq -r '[.repos[].head] | join(" ")' "$DD/items.json")"
check "a moved repo drops its count label" "null" "$(jq -c '.repos[0].count_label' "$DD/items.json")"
check "studied_at and checked_at are this check" "2026-12-11T08:30:00Z 2026-12-11T08:30:00Z" "$(jq -r '"\(.studied_at) \(.checked_at)"' "$DD/items.json")"
check "the old items keep their ids" '["api-51","api-52","infra-7","infra-9","api-53","api-hotfix"]' "$(jq -c '[.items[].id]' "$DD/items.json")"
rr build --items "$DD/items.json" --out "$DD/page.html" >/dev/null
check "the published data lists the new items too" '["api-51","api-52","infra-9","api-53","api-hotfix","infra-7"]' "$(jq -c '[.items[].id]' "$DD/published/items.json")"

echo "-- the next day: the same scopes, studied at the new heads"
scope_json acme/api "$A2" "$A2" v2.3.0 "$S1" "[[51, \"c51\", true], [52, \"c52\", true], [53, \"c53\", true]]" '[]' \
  "[{\"sha\": \"$H1\", \"subject\": \"Hotfix\", \"covered\": false, \"studied\": true}]" > "$DD/api.json"
scope_json acme/infra "$B2" "$B2" v0.8.0 "$S2" '[[7, "c7", true], [9, "c9", true]]' '[]' > "$DD/infra.json"
out=$(NOW_DA=2026-12-12T08:30:00Z da); rc=$?
check "nothing new the next day" "0 unchanged" "$rc $(jq -r .change <<<"$out")"
check "the hotfix, known by a short sha, is still in range" '{"gone":[],"unknown":[]}' "$(jq -c '{gone, unknown}' <<<"$out")"
check "the as-of line moves, the study date stays" "2026-12-12T08:30:00Z Nothing new on main since the last study (2026-12-11)." \
  "$(jq -r '"\(.checked_at) \(.check_note)"' "$DD/items.json")"

echo "-- a release tagged before the hotfix: it ships 51 and 52, and the hotfix stays"
A3=$(printf 'f%.0s' {1..40}); S3=$(printf '3%.0s' {1..40})
scope_json acme/api "$A3" "$A2" v2.4.0 "$S3" '[[53, "c53", true]]' '[]' \
  "[{\"sha\": \"$H1\", \"subject\": \"Hotfix\", \"covered\": false, \"studied\": true}]" > "$DD/api.json"
out=$(dc)
check "a short-sha item still in range is not shipped" '{"shipped":["api-51","api-52"],"gone":[]}' "$(jq -c '{shipped, gone}' <<<"$out")"

echo "-- a release: api v2.4.0 ships 51, 52 and the hotfix"
scope_json acme/api "$A3" "$A2" v2.4.0 "$S3" '[[53, "c53", true], [54, "c54", false]]' '[]' > "$DD/api.json"
cat > "$TMP/study-54.json" <<'JSON'
[{"repo": "api", "pr": 54, "title": "Dark mode", "category": "ui", "audience": "Everyone", "before": "Light.", "after": "Dark.",
  "fixes": "Glare.", "pros": ["Eyes"], "cons": ["None found"], "risk_level": "low", "risk": "CSS only."}]
JSON
out=$(dc)
check "the release is seen" '{"released":true,"from":"v2.4.0","to":"v2.4.1","to_guessed":true}' "$(jq -c '.repos[0] | {released, from, to, to_guessed}' <<<"$out")"
check "the shipped changes are named" '["api-51","api-52","api-hotfix"]' "$(jq -c .shipped <<<"$out")"
check "those with tests to run are kept to verify, the rest retired" '{"verify":["api-51","api-52"],"retire":["api-hotfix"]}' \
  "$(jq -c '{verify, retire}' <<<"$out")"
check "the note says what shipped" "API: v2.4.0 shipped (3 changes), 1 new change." "$(jq -r .check_note <<<"$out")"
out=$(da --study "$TMP/study-54.json"); rc=$?
check "advance through a release exits 0" "0" "$rc"
check "it retires the hotfix and keeps the others to verify" '{"shipped":["api-51","api-52","api-hotfix"],"verifying":["api-51","api-52"],"retired":["api-hotfix"],"added":["api-54"]}' \
  "$(jq -c '{shipped, verifying, retired, added}' <<<"$out")"
check "the shipped changes stay on the page, marked" '[["api-51","v2.4.0","2026-12-11"],["api-52","v2.4.0","2026-12-11"]]' \
  "$(jq -c '[.items[] | select(.shipped_in != null) | [.id, .shipped_in, .shipped_at]]' "$DD/items.json")"
check "with the current ones" '["api-51","api-52","infra-7","infra-9","api-53","api-54"]' "$(jq -c '[.items[].id]' "$DD/items.json")"
check "and only the hotfix is retired" '["api-hotfix"]' "$(jq -c .retired "$DD/items.json")"
check "the range starts at the release, the next version guessed" '{"from":"v2.4.0","to":"v2.4.1","to_guessed":true,"since_sha":"'"$S3"'"}' \
  "$(jq -c '.repos[0] | {from, to, to_guessed, since_sha}' "$DD/items.json")"
check "infra did not release" '{"from":"v0.8.0","to":"v0.9.0","to_guessed":null}' "$(jq -c '.repos[1] | {from, to, to_guessed}' "$DD/items.json")"
rr build --items "$DD/items.json" --out "$DD/page.html" >/dev/null
contains "the page carries the guess" "$(cat "$DD/page.html")" '"to_guessed":true'
contains "and the shipped changes" "$(cat "$DD/page.html")" '"shipped_in":"v2.4.0"'
check "the published items ask only about what is still to ship" '["infra-9","api-53","api-54","infra-7"]' "$(jq -c '[.items[].id]' "$DD/published/items.json")"

echo "-- verifying what shipped"
mkdir -p "$DD/raw/decisions" "$DD/raw/checks"
echo '{"status": "hold", "note": "", "by": "u_op", "at": "2026-12-10T09:00:00Z"}' > "$DD/raw/decisions/api-51.json"
echo '{"status": "pass", "note": "ok", "by": "agent", "at": "x"}' > "$DD/raw/checks/api-51-1.json"
out=$(rr readback --items "$DD/items.json" --data "$DD/raw")
check "its steps are still to run, marked shipped" '{"to_run":[["api-52-1","v2.4.0"]],"time_gated":[["api-51-2","v2.4.0"]],"for_people":[["api-51-2","v2.4.0"]]}' \
  "$(jq -c '[.to_run, .time_gated, .for_people] | map([.[] | select(.item == "api-51" or .item == "api-52") | [.id, .shipped_in]])
            | {to_run: .[0], time_gated: .[1], for_people: .[2]}' <<<"$out")"
check "a shipped change asks nothing" '{"to_act":[],"shipped":2,"undecided":[]}' \
  "$(jq -c '{to_act: [.to_act[] | select(.id | startswith("api-5"))], shipped: .counts.shipped, undecided: [.decisions.undecided[] | select(. == "api-51" or . == "api-52")]}' <<<"$out")"
check "and it is not verified while a step has no result" '[]' "$(jq -c .verified <<<"$out")"
check "its baseline is no longer asked for" '[]' "$(jq -c '[.baselines_needed[] | select(.item == "api-52")]' <<<"$out")"
echo '{"status": "pass", "note": "Dashboard fine.", "by": "u_op", "at": "x"}' > "$DD/raw/checks/api-51-2.json"
out=$(rr readback --items "$DD/items.json" --data "$DD/raw")
check "once every step that is not optional has a result, it is verified" '[{"id":"api-51","repo":"api","shipped_in":"v2.4.0"}]' "$(jq -c .verified <<<"$out")"
rr retire --items "$DD/items.json" --id api-51 >/dev/null
out=$(rr readback --items "$DD/items.json" --data "$DD/raw")
check "retired then, its docs are the release's record" '{"orphans":[],"retired":{"checks":2,"decisions":1,"notes":0,"runbook":0,"seen":0}}' "$(jq -c '{orphans, retired}' <<<"$out")"
# A failed check after the release is the worst outcome: never verified, and
# listed apart so it is not retired off the page unseen.
echo '{"status": "fail", "note": "Index missing.", "by": "agent", "at": "x"}' > "$DD/raw/checks/api-52-1.json"
out=$(rr readback --items "$DD/items.json" --data "$DD/raw")
check "a shipped change with a failed step is not verified" '[]' "$(jq -c .verified <<<"$out")"
check "it is listed apart, with its failed steps" '[{"id":"api-52","repo":"api","shipped_in":"v2.4.0","failed":["api-52-1"],"ticket":null}]' \
  "$(jq -c .failed_after_release <<<"$out")"
check "and the failure stays in failed" '["api-52-1"]' "$(jq -c '[.failed[] | select(.item == "api-52") | .id]' <<<"$out")"
echo '{"status": "pass", "note": "Re-run after the fix: index present.", "by": "agent", "at": "x"}' > "$DD/raw/checks/api-52-1.json"
out=$(rr readback --items "$DD/items.json" --data "$DD/raw")
check "a re-run that passes verifies it" '{"verified":["api-52"],"failed_after_release":[]}' "$(jq -c '{verified: [.verified[].id], failed_after_release}' <<<"$out")"

echo "-- the day after the release"
scope_json acme/api "$A3" "$A3" v2.4.0 "$S3" '[[53, "c53", true], [54, "c54", true]]' '[]' > "$DD/api.json"
out=$(dc)
check "a change still verifying is out of range but not gone" '{"status":"unchanged","gone":[],"unknown":[],"retire":[]}' \
  "$(jq -c '{status, gone, unknown, retire}' <<<"$out")"
NOW_DA=2026-12-12T08:30:00Z da >/dev/null
check "and stays on the page" '["api-52","v2.4.0"]' "$(jq -c '.items[] | select(.id == "api-52") | [.id, .shipped_in]' "$DD/items.json")"
A4=$(printf '9%.0s' {1..40}); S6=$(printf '6%.0s' {1..40})
scope_json acme/api "$A4" "$A3" v2.5.0 "$S6" '[]' '[]' '[]' \
  '[{"sha": "7777777777777777777777777777777777777777", "subject": "Late fix (#55)", "pr_hint": 55}]' > "$DD/api.json"
out=$(dc)
check "a commit the release shipped unstudied is named" '[{"repo":"api","sha":"7777777777777777777777777777777777777777","subject":"Late fix (#55)","pr_hint":55}]' \
  "$(jq -c .shipped_unstudied <<<"$out")"
check "and the note says so" "API: v2.5.0 shipped (2 changes), 1 commit shipped that the dossier never studied." "$(jq -r .check_note <<<"$out")"
check "the repo's next release lists it as overdue, and retires nothing it can't see" '{"shipped":["api-53","api-54"],"verify":["api-53"],"retire":["api-54"],"overdue":[{"id":"api-52","shipped_in":"v2.4.0"}]}' \
  "$(jq -c '{shipped, verify, retire, overdue}' <<<"$out")"
out=$(NOW_DA=2026-12-13T08:30:00Z da); rc=$?
check "advance reports the overdue change and the unstudied commit" '0 [{"id":"api-52","shipped_in":"v2.4.0"}] 1' \
  "$rc $(jq -c .overdue <<<"$out") $(jq -c '.shipped_unstudied | length' <<<"$out")"
check "and leaves the overdue change on the page" '["api-52","v2.4.0"]' "$(jq -c '.items[] | select(.id == "api-52") | [.id, .shipped_in]' "$DD/items.json")"

echo "-- a page from before the check: no since_sha, short heads"
jq --arg b "${B40:0:12}" '.repos[1].head = $b | .repos[1].repo = "acme/infra"' "$ITEMS" > "$DD/legacy.json"
scope_json acme/api "$A40" "$A40" v2.3.0 "$S1" "[[51, \"c51\", true], [52, \"c52\", true]]" '[]' > "$DD/api.json"
scope_json acme/infra "$B40" "$B40" v0.8.0 "$S2" '[[7, "c7", true]]' '[9]' > "$DD/infra.json"
out=$(rr compare --items "$DD/legacy.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "a short head matches the full one" "unchanged" "$(jq -r .status <<<"$out")"
jq '.repos[0].from = "release-2.3"' "$DD/legacy.json" > "$DD/legacy2.json"
out=$(rr compare --items "$DD/legacy2.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "a from that isn't the tag is no release while every item is in range" "false" "$(jq -r '.repos[0].released' <<<"$out")"
scope_json acme/api "$A40" "$A40" v2.4.0 "$S3" '[]' '[]' > "$DD/api.json"
out=$(rr compare --items "$DD/legacy.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "a new tag with items out of range is a release" '{"released":true,"shipped":["api-51","api-52"]}' "$(jq -c '{released: .repos[0].released, shipped}' <<<"$out")"
# A force-push drops #52 from the range on a page with no since_sha: no
# release is read from a from that isn't a v* tag, or from a pinned range.
scope_json acme/api "$A40" "$A40" v2.3.0 "$S1" "[[51, \"c51\", true]]" '[]' > "$DD/api.json"
out=$(rr compare --items "$DD/legacy2.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "a from that isn't a tag reads no release, even with an item out of range" '{"released":false,"shipped":[],"gone":["api-52"]}' \
  "$(jq -c '{released: .repos[0].released, shipped, gone}' <<<"$out")"
jq '.repos[0] |= (.since = "e2c90ea" | .from = "sha-e2c90ea")' "$DD/legacy.json" > "$DD/legacy-pinned.json"
scope_json acme/api "$A40" "$A40" e2c90ea "$S1" "[[51, \"c51\", true]]" '[]' > "$DD/api.json"
out=$(rr compare --items "$DD/legacy-pinned.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "nor does a pinned range with no since_sha" '{"released":false,"shipped":[],"gone":["api-52"]}' \
  "$(jq -c '{released: .repos[0].released, shipped, gone}' <<<"$out")"

echo "-- an open PR on the page that is no longer open"
jq --arg a "$A40" --arg s1 "$S1" --arg s2 "$S2" \
  '.repos[0] |= (.since_sha = $s1 | .head = $a) | .repos[1] |= (.since_sha = $s2)' "$DD/legacy.json" > "$DD/open.json"
scope_json acme/api "$A40" "$A40" v2.3.0 "$S1" "[[51, \"c51\", true], [52, \"c52\", true]]" '[]' > "$DD/api.json"
scope_json acme/infra "$B40" "$B40" v0.8.0 "$S2" '[[7, "c7", true]]' '[]' > "$DD/infra.json"
out=$(rr compare --items "$DD/open.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "with no release, it was closed: gone" '{"gone":["infra-9"],"unknown":[],"left_open":["infra-9"]}' \
  "$(jq -c '{gone, unknown, left_open: .repos[1].left_open}' <<<"$out")"
S5=$(printf '5%.0s' {1..40})
scope_json acme/infra "$B40" "$B40" v0.9.0 "$S5" '[]' '[]' > "$DD/infra.json"
out=$(rr compare --items "$DD/open.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "after a release it may have shipped: unknown, not gone" '{"shipped":["infra-7"],"gone":[],"unknown":["infra-9"]}' \
  "$(jq -c '{shipped, gone, unknown}' <<<"$out")"
check "and the note asks about it" "Infra: v0.9.0 shipped (1 change), 1 open PR closed or merged before the release." "$(jq -r .check_note <<<"$out")"
out=$(rr advance --items "$DD/open.json" --scope "$DD/api.json" --scope "$DD/infra.json" --now 2026-12-11T08:30:00Z); rc=$?
check "advance leaves it on the page" '0 ["infra-9"] ["api-51","api-52","infra-7","infra-9"]' \
  "$rc $(jq -c .unknown <<<"$out") $(jq -c '[.items[].id]' "$DD/open.json")"

echo "-- a label that names no tab"
# A Terraform PR filed on the api tab with label "tf", which names no tab, and
# no url: its #747 is not api's #747, so api's #747 is still new.
jq --arg a "$A40" --arg s1 "$S1" --arg s2 "$S2" '.repos[0] |= (.since_sha = $s1 | .head = $a) | .repos[1] |= (.since_sha = $s2)
  | .items += [.items[0] | .id = "tf-747" | ."label" = "tf" | .pr = 747 | del(.url) | .test_steps = []]' "$DD/legacy.json" > "$DD/label.json"
out=$(rr check --items "$DD/label.json")
contains "check warns about it" "$(jq -r '.warnings | join(" | ")' <<<"$out")" 'item "tf-747" has label "tf", which names no repo tab, and no PR url'
scope_json acme/api "$A40" "$A40" v2.3.0 "$S1" "[[51, \"c51\", true], [52, \"c52\", true], [747, \"c747\", false]]" '[]' > "$DD/api.json"
scope_json acme/infra "$B40" "$B40" v0.8.0 "$S2" '[[7, "c7", true]]' '[9]' > "$DD/infra.json"
out=$(rr compare --items "$DD/label.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "it does not cover the tab repo's PR of the same number" '["acme/api#747"]' "$(jq -c '[.to_study.prs[].key]' <<<"$out")"
jq '(.items[] | select(.id == "tf-747") | ."label") = "infra"' "$DD/label.json" > "$DD/label2.json"
out=$(rr check --items "$DD/label2.json")
check "a label that names a tab is not warned about" "0" "$(jq '[.warnings[] | select(contains("names no repo tab"))] | length' <<<"$out")"
scope_json acme/infra "$B40" "$B40" v0.8.0 "$S2" '[[7, "c7", true], [747, "i747", false]]' '[9]' > "$DD/infra.json"
out=$(rr compare --items "$DD/label2.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "and keys the item to that tab's repo: infra's #747 is covered, api's is new" '["acme/api#747"]' "$(jq -c '[.to_study.prs[].key]' <<<"$out")"

echo "-- a repo with a pinned since: its release shows once since moves"
# No v* tag marks the release, so the range start is pinned. Until someone
# moves since to the commit that shipped, scope starts at the same commit and
# nothing reads as released.
S4=$(printf '4%.0s' {1..40})
jq --arg a "$A40" --arg s "$S1" '.repos[0] |= (.since = "e2c90ea" | .since_sha = $s | .head = $a)' "$DD/legacy.json" > "$DD/pinned.json"
scope_json acme/api "$A40" "$A40" e2c90ea "$S1" "[[51, \"c51\", true], [52, \"c52\", true]]" '[]' > "$DD/api.json"
scope_json acme/infra "$B40" "$B40" v0.8.0 "$S2" '[[7, "c7", true]]' '[9]' > "$DD/infra.json"
out=$(rr compare --items "$DD/pinned.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "a pinned repo is flagged, and not released" '{"status":"unchanged","pinned":true,"released":false}' \
  "$(jq -c '{status, pinned: .repos[0].pinned, released: .repos[0].released}' <<<"$out")"
jq '.repos[0].since = "f00dfee"' "$DD/pinned.json" > "$DD/pinned2.json"
scope_json acme/api "$A40" "$A40" f00dfee "$S4" "[[52, \"c52\", true]]" '[]' > "$DD/api.json"
out=$(rr compare --items "$DD/pinned2.json" --scope "$DD/api.json" --scope "$DD/infra.json")
check "once since moves to what shipped, the release is seen" '{"released":true,"shipped":["api-51"]}' \
  "$(jq -c '{released: .repos[0].released, shipped}' <<<"$out")"
out=$(rr advance --items "$DD/pinned2.json" --scope "$DD/api.json" --scope "$DD/infra.json" --now 2026-12-11T08:30:00Z); rc=$?
check "advance marks it shipped in that commit and starts the range there" '0 ["api-51"] "f00dfee" {"from":"f00dfee","to":"next","to_guessed":true,"since_sha":"'"$S4"'"}' \
  "$rc $(jq -c .verifying <<<"$out") $(jq -c '.items[] | select(.id == "api-51") | .shipped_in' "$DD/pinned2.json") $(jq -c '.repos[0] | {from, to, to_guessed, since_sha}' "$DD/pinned2.json")"

echo "-- everything shipped"
jq --arg a "$A40" --arg s "$S1" '.repos[0] |= (.since_sha = $s | .head = $a) | .repos[1] |= (.since_sha = $s | .head = $a)
  | .items = [.items[] | select(.not_merged != true) | del(.test_steps)]' "$DD/legacy.json" > "$DD/all.json"
scope_json acme/api "$A40" "$A40" v2.4.0 "$S3" '[]' '[]' > "$DD/api.json"
scope_json acme/infra "$B40" "$A40" v0.9.0 "$S4" '[]' '[]' > "$DD/infra.json"
out=$(rr advance --items "$DD/all.json" --scope "$DD/api.json" --scope "$DD/infra.json" --now 2026-12-11T08:30:00Z); rc=$?
check "a release that ships every change, none with tests left, leaves an empty page" '0 ["api-51","api-52","infra-7"] []' \
  "$rc $(jq -c .retired <<<"$out") $(jq -c .items "$DD/all.json")"
out=$(rr build --items "$DD/all.json" --out "$DD/all.html"); rc=$?
check "and it still builds" "0" "$rc"

echo "-- retire: done runbook steps, and changes the operator says shipped"
cp "$DD/legacy.json" "$DD/ret.json"
out=$(rr retire --items "$DD/ret.json" --id rb-01 --id infra-9 --id rb-01); rc=$?
check "retire exits 0" '0 ["rb-01","infra-9"]' "$rc $(jq -c .retired <<<"$out")"
check "they leave the page" '["api-51","api-52","infra-7"] ["rb-02"]' "$(jq -c '[.items[].id]' "$DD/ret.json") $(jq -c '[.runbook[].id]' "$DD/ret.json")"
check "and are listed as retired" '["rb-01","infra-9"]' "$(jq -c .retired "$DD/ret.json")"
mkdir -p "$DD/rraw/runbook" "$DD/rraw/decisions"
echo '{"done": true, "by": "u_op"}' > "$DD/rraw/runbook/rb-01.json"
echo '{"status": "hold"}' > "$DD/rraw/decisions/infra-9.json"
out=$(rr readback --items "$DD/ret.json" --data "$DD/rraw")
check "their docs read back as retired" '{"orphans":[],"retired":{"checks":0,"decisions":1,"notes":0,"runbook":1,"seen":0}}' "$(jq -c '{orphans, retired}' <<<"$out")"
out=$(rr retire --items "$DD/ret.json" --id rb-01); rc=$?
check "retiring it again changes nothing" '0 [] ["rb-01"]' "$rc $(jq -c .retired <<<"$out") $(jq -c .already <<<"$out")"
cp "$DD/ret.json" "$DD/ret-before.json"
out=$(rr retire --items "$DD/ret.json" --id rb-02 --id nope-1); rc=$?
check "an id that is not on the page exits 1" "1" "$rc"
contains "and names it" "$(jq -r '.errors | join(" | ")' <<<"$out")" '"nope-1" is not an item or runbook id on the page'
check "and items.json is unchanged" "$(jq -c . "$DD/ret-before.json")" "$(jq -c . "$DD/ret.json")"
out=$(rr retire --items "$DD/ret.json"); rc=$?
check "retire without --id exits 2" "2" "$rc"
jq '.runbook += [{"phase": "Next release", "action": "Tag it"}]' "$DD/ret.json" > "$DD/ret2.json"
rr ids --items "$DD/ret2.json" >/dev/null
check "a new step never takes a retired number" '["rb-02","rb-03"]' "$(jq -c '[.runbook[].id]' "$DD/ret2.json")"

echo "-- setup errors"
scope_json acme/api "$A40" "$A40" v2.3.0 "$S1" "[[51, \"c51\", true], [52, \"c52\", true]]" '[]' > "$DD/api.json"
out=$(rr compare --items "$DD/legacy.json" --scope "$DD/api.json"); rc=$?
check "a repo without a scope exits 2" "2" "$rc"
contains "and names it" "$(jq -r '.errors | join(" | ")' <<<"$out")" 'repo "infra" (acme/infra) has no --scope'
jq 'del(.studied_ref, .studied)' "$DD/infra.json" > "$DD/infra-nostudied.json"
out=$(rr compare --items "$DD/legacy.json" --scope "$DD/api.json" --scope "$DD/infra-nostudied.json"); rc=$?
check "a scope without --studied exits 2" "2" "$rc"
contains "and says to pass it" "$(jq -r '.errors | join(" | ")' <<<"$out")" "run scope with --studied ${B40:0:12}"
scope_json acme/web "$A40" "$A40" v1 "$S1" '[]' '[]' > "$DD/web.json"
out=$(rr compare --items "$DD/legacy.json" --scope "$DD/api.json" --scope "$DD/infra.json" --scope "$DD/web.json"); rc=$?
check "a scope for another repo exits 2" "2" "$rc"
out=$(rr compare --items "$DD/legacy.json" --scope "$DD/api.json" --scope "$DD/api.json" --scope "$DD/infra.json"); rc=$?
contains "two scopes for one repo are refused" "$(jq -r '.errors | join(" | ")' <<<"$out")" "acme/api has more than one --scope"
jq '.repos[0].since = "e2c90ea"' "$DD/legacy.json" > "$DD/pinned.json"
out=$(rr compare --items "$DD/pinned.json" --scope "$DD/api.json" --scope "$DD/infra.json"); rc=$?
contains "a pinned range start must be passed again" "$(jq -r '.errors | join(" | ")' <<<"$out")" "run scope with --since e2c90ea"
out=$(rr compare --items "$DD/legacy.json" --scope "$DD/api.json" --scope "$DD/infra.json" --study "$STUDY_A"); rc=$?
check "compare takes no --study" "2" "$rc"
out=$(rr compare --items "$DD/legacy.json" --scope "$STUDY_A"); rc=$?
check "a file that is not a scope exits 2" "2" "$rc"
out=$(rr compare --items "$DD/legacy.json"); rc=$?
check "compare without --scope exits 2" "2" "$rc"
jq '.[0].risk_level = "huge"' "$TMP/study-54.json" > "$TMP/bad-54.json"
out=$(rr advance --items "$DD/legacy.json" --scope "$DD/api.json" --scope "$DD/infra.json" --study "$TMP/bad-54.json"); rc=$?
check "a bad study file exits 1" "1" "$rc"
contains "and names the file" "$(jq -r '.errors[0]' <<<"$out")" "bad-54.json: item 1: risk_level"

echo "== state (shared job) =="
SDIR="$TMP/state-review"; SS="$TMP/job-state/release-review/acme"
mkdir -p "$SDIR"
out=$(rr state pull --dir "$SDIR" --state-dir "$SS"); rc=$?
check "pull with nothing saved is fine" '0 []' "$rc $(jq -c .files <<<"$out")"
cp "$DD/items.json" "$SDIR/items.json"
echo "https://claude.ai/artifact/D0ss1er" > "$SDIR/artifact-url"
echo "scratch" > "$SDIR/page.html"
out=$(rr state push --dir "$SDIR" --state-dir "$SS"); rc=$?
check "push saves the items and the URL only" '0 ["items.json","artifact-url"]' "$rc $(jq -c .files <<<"$out")"
check "and nothing else" "artifact-url items.json" "$(find "$SS" -mindepth 1 | sed 's|.*/||' | sort | tr '\n' ' ' | sed 's/ $//')"
OD="$TMP/other-machine"
out=$(rr state pull --dir "$OD" --state-dir "$SS"); rc=$?
check "another machine pulls the same dossier" "0 https://claude.ai/artifact/D0ss1er" "$rc $(cat "$OD/artifact-url")"
check "with the same items" "$(jq -c . "$SDIR/items.json")" "$(jq -c . "$OD/items.json")"
echo '{"title": "older"}' > "$OD/items.json"
rr state pull --dir "$OD" --state-dir "$SS" >/dev/null
check "the saved state wins over an older local copy" "$(jq -c . "$SDIR/items.json")" "$(jq -c . "$OD/items.json")"
rm "$SS/artifact-url"; ln -s "$SDIR/artifact-url" "$SS/artifact-url"
out=$(rr state pull --dir "$OD" --state-dir "$SS"); rc=$?
check "a symlink in the state is refused" "1" "$rc"
contains "and named" "$out" "artifact-url is a symlink"
rm "$SS/artifact-url"; echo "not a url" > "$SS/artifact-url"
out=$(rr state pull --dir "$OD" --state-dir "$SS"); rc=$?
check "a state URL that isn't one is refused" "1" "$rc"
rm "$SS/artifact-url"
head -c 1048577 /dev/zero | tr '\0' 'x' > "$SDIR/artifact-url"
out=$(rr state push --dir "$SDIR" --state-dir "$SS"); rc=$?
check "a file over the job state's cap is refused" "1" "$rc"
contains "with its size" "$out" "over the job state's 1048576 a file"
echo "https://claude.ai/artifact/D0ss1er" > "$SDIR/artifact-url"
out=$(CROW_JOB_STATE_DIR="$TMP/job-state-gone" rr state push --dir "$SDIR" --state-dir "$TMP/job-state-gone/release-review/acme"); rc=$?
check "after the run's save, push stops" "1" "$rc"
contains "and says the run has ended" "$out" "this shared job run has ended"
check "and recreates nothing" "no" "$([[ -e "$TMP/job-state-gone" ]] && echo yes || echo no)"
mkdir -p "$TMP/job-state/other-skill"; echo keep > "$TMP/job-state/other-skill/state.json"
out=$(rr state push --dir "$SDIR" --state-dir "$TMP/job-state"); rc=$?
check "push refuses the job state itself" "2" "$rc"
contains "and says what it must be" "$out" "must be {job state}/release-review/{slug}"
check "and deletes nothing" "keep" "$(cat "$TMP/job-state/other-skill/state.json")"
out=$(rr state push --dir "$SDIR" --state-dir "$TMP/job-state/release-review/.."); rc=$?
check "push refuses a .. path" "2" "$rc"
out=$(CROW_JOB_STATE_DIR="$TMP/job-state" rr state push --dir "$SDIR" --state-dir "$TMP/elsewhere/release-review/acme"); rc=$?
check "in a shared job's run, push refuses a folder outside its state" "2" "$rc"
contains "and names the job state" "$out" "is not under $TMP/job-state"
out=$(CROW_JOB_STATE_DIR="$TMP/job-state" rr state push --dir "$SDIR" --state-dir "$TMP/job-state/release-review/acme"); rc=$?
check "and takes its own dossier's folder" '0 ["items.json","artifact-url"]' "$rc $(jq -c .files <<<"$out")"
out=$(rr state sync --dir "$SDIR" --state-dir "$SS"); rc=$?
check "state needs pull or push" "2" "$rc"

out=$(rr state push --state-dir "$SS"); rc=$?
check "state needs --dir" "2" "$rc"

echo "== usage =="
out=$(rr bogus --items "$ITEMS"); rc=$?
check "an unknown subcommand exits 2" "2" "$rc"
out=$(rr check --items "$ITEMS" --nope); rc=$?
check "an unknown flag exits 2" "2" "$rc"
out=$(rr); rc=$?
check "no subcommand prints usage and exits 2" "2" "$rc"

echo
echo "release_test: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
