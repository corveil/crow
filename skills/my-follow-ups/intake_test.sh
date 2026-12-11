#!/usr/bin/env bash
# shellcheck disable=SC2016  # expected values hold a literal $(...) and backticks
# Unit tests for intake.sh (#1711): collect's FollowUp filter (against a fake
# corveil CLI), the page build and its published items, readback's join of the
# `decisions` docs, and the shared-job state copy.
#
# Nothing touches Corveil or claude.ai. When node is on PATH the built page's
# data block is parsed back and its inline script syntax-checked.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INTAKE_SH="$SCRIPT_DIR/intake.sh"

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1711-intake-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

intake() { bash "$INTAKE_SH" "$@"; }

NOW="2026-12-11T08:00:00Z"
ME_A="aaaaaaaa-0000-4000-8000-000000000001"   # mine, open, in the window
ME_B="aaaaaaaa-0000-4000-8000-000000000002"   # mine, open, in the window, same meeting
ME_OLD="aaaaaaaa-0000-4000-8000-000000000003" # mine, open, older than the window
ME_WAIT="aaaaaaaa-0000-4000-8000-000000000004" # mine, open, older, decided and not acted on yet
ME_DONE="aaaaaaaa-0000-4000-8000-000000000005" # mine, done, decided on the page in the window
ME_GONE="aaaaaaaa-0000-4000-8000-000000000006" # mine, done, no decision: closed elsewhere
OTHER="bbbbbbbb-0000-4000-8000-000000000001"   # someone else's
ME_NODATE="aaaaaaaa-0000-4000-8000-000000000007" # mine, open, no meeting date
ME_PAGE2="aaaaaaaa-0000-4000-8000-000000000008" # mine, open, on the second page
MEET1="cccccccc-0000-4000-8000-000000000001"
MEET2="cccccccc-0000-4000-8000-000000000002"   # can't be read

# ── a fake corveil ───────────────────────────────────────────────────────────
mkdir -p "$TMP/bin" "$TMP/fx"
cat > "$TMP/fx/page0.json" <<JSON
{"total": 9, "entities": [
  {"id": "$ME_A", "canonical_name": "Ship the <intake> page (2026-12-09 16:12:22)",
   "properties": {"assignee": "  dustin HILGAERTNER ", "status": "open", "kind": "action_item",
     "quote": "I'll get a \"page\" up </script><script>alert(1)</script> \$(rm -rf /)",
     "meeting_date": "2026-12-09", "said_at": "16:12:22", "source_meeting_id": "$MEET1"}},
  {"id": "$ME_B", "canonical_name": "Send Andy the deck (2026-12-09 15:40:00)",
   "properties": {"assignee": "Dustin Hilgaertner", "status": "open", "kind": "commitment",
     "quote": "I'll send it over.", "meeting_date": "2026-12-09", "said_at": "15:40:00", "due": "2026-12-12",
     "source_meeting_id": "$MEET1", "ticket_url": "https://github.com/acme/api/issues/7"}},
  {"id": "$ME_OLD", "canonical_name": "Old thing",
   "properties": {"assignee": "Dustin Hilgaertner", "status": "open", "meeting_date": "2026-11-01", "said_at": "10:00:00"}},
  {"id": "$ME_WAIT", "canonical_name": "Old but decided",
   "properties": {"assignee": "Dustin Hilgaertner", "status": "open", "meeting_date": "2026-11-02", "said_at": "10:00:00",
     "source_meeting_id": "$MEET2"}},
  {"id": "$ME_DONE", "canonical_name": "Filed yesterday",
   "properties": {"assignee": "Dustin Hilgaertner", "status": "done", "meeting_date": "2026-12-10", "said_at": "09:00:00",
     "ticket_url": "https://github.com/acme/api/issues/9"}},
  {"id": "$ME_GONE", "canonical_name": "Closed in chat",
   "properties": {"assignee": "Dustin Hilgaertner", "status": "done", "meeting_date": "2026-12-10", "said_at": "09:30:00"}},
  {"id": "$OTHER", "canonical_name": "Not mine",
   "properties": {"assignee": "Danny Gershman", "status": "open", "meeting_date": "2026-12-10", "said_at": "09:00:00"}},
  {"id": "$ME_NODATE", "canonical_name": "No date",
   "properties": {"assignee": "Dustin Hilgaertner", "status": "open"}}
]}
JSON
cat > "$TMP/fx/page8.json" <<JSON
{"total": 9, "entities": [
  {"id": "$ME_PAGE2", "canonical_name": "From page two",
   "properties": {"assignee": "Dustin Hilgaertner", "status": "open", "meeting_date": "2026-12-10", "said_at": "11:00:00"}}
]}
JSON
cat > "$TMP/fx/meet1.json" <<JSON
{"id": "$MEET1", "canonical_name": "Google Meet — 2026-12-09 15:13 UTC",
 "properties": {"series": "Daily <Check-In>", "start_time": "2026-12-09T15:13:41.505848Z", "summary": "long text"}}
JSON
cat > "$TMP/bin/corveil" <<'SH'
#!/usr/bin/env bash
# Logs every call, then answers from the fixtures in $FX.
printf '%s|%s\n' "${CORVEIL_NO_CAPTURE:-}" "$*" >> "$FX/calls.log"
case "$1" in
  entities)
    off=0; prev=""
    for a in "$@"; do [[ "$prev" == "--offset" ]] && off="$a"; prev="$a"; done
    if [[ -n "${FX_EMPTY:-}" ]]; then echo '{"total": 0, "entities": []}'; exit 0; fi
    if [[ -n "${FX_FAIL:-}" ]]; then echo 'Error: unknown entity type FollowUp' >&2; exit 1; fi
    cat "$FX/page$off.json" ;;
  entity)
    case "$2" in
      cccccccc-0000-4000-8000-000000000001) cat "$FX/meet1.json" ;;
      *) echo "Error: not found" >&2; exit 1 ;;
    esac ;;
  *) echo "unexpected: $*" >&2; exit 9 ;;
esac
SH
chmod +x "$TMP/bin/corveil"
export FX="$TMP/fx" CORVEIL_BIN="$TMP/bin/corveil"

ID=(--me "Dustin Hilgaertner" --org "Acme")   # who corveil is signed in as (step 1)
PD="$TMP/page"          # the page folder, as {devRoot}/.claude/my-follow-ups/
OWN=(--config "$PD/config.json" "${ID[@]}")   # readback's owner check
mkdir -p "$PD/run/raw/decisions"
cat > "$PD/config.json" <<'JSON'
{"me": "Dustin Hilgaertner", "org": "Acme", "repo": "acme/api", "days": 7}
JSON
# Decisions read before collect: ME_WAIT is decided and not acted on, ME_DONE
# was filed by an earlier check, OTHER carries a stray decision.
printf '%s' '{"status":"drop","note":"","by":"u1","at":"2026-12-10T10:00:00Z"}' > "$PD/run/raw/decisions/$ME_WAIT.json"
printf '%s' '{"status":"file","note":"","by":"u1","at":"2026-12-10T10:00:00Z","result":"File: filed acme/api#9 and checked it off.","ticket":"https://github.com/acme/api/issues/9"}' > "$PD/run/raw/decisions/$ME_DONE.json"

echo "== collect =="
out=$(intake collect "${ID[@]}" --config "$PD/config.json" --decisions "$PD/run/raw/decisions" --out "$PD/run/followups.json" --now "$NOW"); rc=$?
check "collect exits 0" "0" "$rc"
check "collect reports what it kept" '{"status":"ok","total":9,"read":9,"mine_open":6,"shown":5,"window":3,"waiting":1,"decided":1,"older":1,"undated":1,"meetings_unread":1}' \
  "$(jq -c '{status, total, read, mine_open, shown, window, waiting, decided, older, undated, meetings_unread}' <<<"$out")"
F="$PD/run/followups.json"
check "the window starts N days back" "2026-12-04" "$(jq -r .since "$F")"
check "kept: mine, in the window, decided, or waiting on Claude" \
  "$(printf '%s\n' "$ME_A" "$ME_B" "$ME_DONE" "$ME_PAGE2" "$ME_WAIT" | sort | tr '\n' ' ')" \
  "$(jq -r '.followups[].id' "$F" | sort | tr '\n' ' ')"
why_shown() { jq -r --arg id "$1" '.followups[] | select(.id == $id) | .shown_because' "$F"; }
check "why each is shown" "window waiting decided" "$(why_shown "$ME_A") $(why_shown "$ME_WAIT") $(why_shown "$ME_DONE")"
check "the meeting is attached" '{"id":"cccccccc-0000-4000-8000-000000000001","name":"Google Meet — 2026-12-09 15:13 UTC","series":"Daily <Check-In>","start":"2026-12-09T15:13:41.505848Z"}' \
  "$(jq -c ".followups[] | select(.id == \"$ME_A\") | .meeting" "$F")"
check "an unreadable meeting leaves no meeting" "null" "$(jq -c ".followups[] | select(.id == \"$ME_WAIT\") | .meeting" "$F")"
check "quote kept verbatim" 'I'"'"'ll get a "page" up </script><script>alert(1)</script> $(rm -rf /)' "$(jq -r ".followups[] | select(.id == \"$ME_A\") | .quote" "$F")"
calls=$(cat "$FX/calls.log")
check "every corveil read passes --no-capture" "0" "$(grep -cv -- '--no-capture' "$FX/calls.log")"
check "every corveil read sets CORVEIL_NO_CAPTURE=1" "0" "$(grep -cv '^1|' "$FX/calls.log")"
contains "pages through with --offset" "$calls" "entities --type FollowUp --limit 1000 --offset 8 --no-capture"
check "each meeting is read once" "1" "$(grep -c "entity $MEET1" "$FX/calls.log")"

out=$(intake collect "${ID[@]}" --config "$PD/config.json" --out "$TMP/nodec.json" --now "$NOW")
check "without decisions only the window shows" "3" "$(jq -r .shown <<<"$out")"

out=$(FX_EMPTY=1 intake collect "${ID[@]}" --config "$PD/config.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "no FollowUps at all exits 1" "1" "$rc"
check "and names the Ledger" "ledger" "$(jq -r .step <<<"$out")"
out=$(FX_FAIL=1 intake collect "${ID[@]}" --config "$PD/config.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "a failing corveil exits 2" "2" "$rc"
contains "with its message" "$out" "unknown entity type FollowUp"
out=$(CORVEIL_BIN="$TMP/nope" intake collect "${ID[@]}" --config "$PD/config.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "a missing corveil CLI exits 2" "2" "$rc"
contains "and says the Ledger isn't set up here" "$out" "isn't set up here"
printf '%s' '{"repo": "acme/api"}' > "$TMP/nome.json"
out=$(intake collect "${ID[@]}" --config "$TMP/nome.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "collect needs me" "1" "$rc"
printf '%s' '{"me": "X", "repo": "acme/api; rm -rf /", "days": 0}' > "$TMP/badcfg.json"
out=$(intake collect "${ID[@]}" --config "$TMP/badcfg.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "a bad config exits 1" "1" "$rc"
check "with each error" "2" "$(jq '.errors | length' <<<"$out")"

# Whose page it is: collect stops before it reads anything when corveil is
# signed in as someone else.
out=$(intake collect --config "$PD/config.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "collect needs --me and --org" "2 parse_args" "$rc $(jq -r .step <<<"$out")"
calls=$(wc -l < "$FX/calls.log" | tr -d ' ')
out=$(intake collect --me "Danny Gershman" --org "Acme" --config "$PD/config.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "signed in as someone else exits 1" "1" "$rc"
check "at step identity, naming what differs" 'identity ["me"]' "$(jq -r '"\(.step) \(.differs | tojson)"' <<<"$out")"
contains "and says whose page it is" "$(jq -r .message <<<"$out")" "This page is Dustin Hilgaertner in Acme, but corveil is signed in as Danny Gershman in Acme."
out=$(intake collect --me "Dustin Hilgaertner" --org "Other Co" --config "$PD/config.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "another org exits 1 too" '1 ["org"]' "$rc $(jq -c .differs <<<"$out")"
check "neither read Corveil" "$calls" "$(wc -l < "$FX/calls.log" | tr -d ' ')"
out=$(intake collect --me "  dustin HILGAERTNER " --org "ACME" --config "$PD/config.json" --out "$TMP/x.json" --now "$NOW"); rc=$?
check "names compare as the assignee does: case and spaces aside" "0" "$rc"
# A config with no org can't say which org the page is for, so a run signed
# in to another org under the same name would read that org's follow-ups.
printf '%s' '{"me": "Dustin Hilgaertner", "repo": "acme/api"}' > "$TMP/noorg.json"
calls=$(wc -l < "$FX/calls.log" | tr -d ' ')
out=$(intake collect --me "Dustin Hilgaertner" --org "Other Co" --config "$TMP/noorg.json" --out "$TMP/noorg-out.json" --now "$NOW"); rc=$?
check "a config with no org is refused" "1 config" "$rc $(jq -r .step <<<"$out")"
contains "and says org is required" "$(jq -r '.errors | join(" ")' <<<"$out")" "org is required"
check "before any Corveil read" "$calls" "$(wc -l < "$FX/calls.log" | tr -d ' ')"
check "and no followups file is written" "no" "$([[ -e "$TMP/noorg-out.json" ]] && echo yes || echo no)"

echo "== build =="
cat > "$PD/recs.json" <<JSON
{"lede": "Five from **two** meetings.",
 "recs": {
   "$ME_A": {"choice": "triage", "why": "Needs the code read: which \`page.html\`?"},
   "$ME_B": {"choice": "commitment", "why": "Sending a deck isn't a code change."},
   "$ME_WAIT": {"choice": "drop", "why": null},
   "$ME_DONE": {"choice": "file", "why": "Concrete."},
   "dddddddd-0000-4000-8000-000000000009": {"choice": "drop", "why": "gone"}
 }}
JSON
PAGE="$PD/page.html"
out=$(intake build --followups "$F" --recs "$PD/recs.json" --config "$PD/config.json" --out "$PAGE" --now "$NOW"); rc=$?
check "build exits 0" "0" "$rc"
check "build reports the page" '{"status":"ok","items":5,"groups":3,"page_url":null,"older":1,"undated":1}' \
  "$(jq -c '{status, items, groups, page_url, older, undated}' <<<"$out")"
check "build counts the recommendations" '{"commitment":1,"drop":1,"file":1,"triage":1}' "$(jq -c .recommended <<<"$out")"
check "build warns about a missing rec and a stray one" "2" "$(jq '.warnings | length' <<<"$out")"
I="$PD/published/items.json"
contains "items land in published/" "$(jq -r .items_out <<<"$out")" "/page/published/items.json"
check "the envelope keeps the contract" '{"contract":"decision-page/1","surface":"my-follow-ups","title":"Follow-up intake","run_id":"2026-12-11","run_at":"2026-12-11T08:00:00Z","page_url":null}' \
  "$(jq -c '{contract, surface, title, run_id, run_at, page_url}' "$I")"
check "every item has every field" "true" \
  "$(jq '[.items[] | keys == ["choices","evidence","group","id","recommend","risk","summary","title","url"]] | all' "$I")"
check "cards run newest meeting first, then as said" \
  "$ME_DONE $ME_PAGE2 $ME_B $ME_A $ME_WAIT" "$(jq -r '[.items[].id] | join(" ")' "$I")"
check "the title loses its timestamp" "Ship the <intake> page" "$(jq -r ".items[] | select(.id == \"$ME_A\") | .title" "$I")"
check "the quote is the summary" 'I'"'"'ll get a "page" up </script><script>alert(1)</script> $(rm -rf /)' "$(jq -r ".items[] | select(.id == \"$ME_A\") | .summary" "$I")"
check "recommend maps to a choice" '{"choice":"triage","text":"Triage","why":"Needs the code read: which `page.html`?"}' \
  "$(jq -c ".items[] | select(.id == \"$ME_A\") | .recommend" "$I")"
check "no rec reads null" "null" "$(jq -c ".items[] | select(.id == \"$ME_PAGE2\") | .recommend" "$I")"
check "four choices, File naming the repo" "file triage commitment drop|files the quote as an issue in acme/api, then checks it off" \
  "$(jq -r '.items[0].choices | (map(.value) | join(" ")) + "|" + .[0].hint' "$I")"
check "the group names the meeting" "Daily <Check-In> · 2026-12-09 · 15:13 UTC" "$(jq -r ".items[] | select(.id == \"$ME_A\") | .group" "$I")"
check "evidence says who and when" '["Owner: Dustin Hilgaertner.","Said at 15:40 UTC on 2026-12-09 in Daily <Check-In>.","Kind: commitment.","Due: 2026-12-12."]' \
  "$(jq -c ".items[] | select(.id == \"$ME_B\") | .evidence" "$I")"
check "a linked ticket is the url" "https://github.com/acme/api/issues/7" "$(jq -r ".items[] | select(.id == \"$ME_B\") | .url" "$I")"
check "a done FollowUp says so" '"Checked off in Corveil."' "$(jq -c ".items[] | select(.id == \"$ME_DONE\") | .evidence[-1]" "$I")"
check "items never hold a decision" "false" "$(jq '[.items[] | has("status") or has("note") or has("result") or has("ticket")] | any' "$I")"

html=$(cat "$PAGE")
contains "the title is filled in and escaped" "$html" "<title>Follow-up intake</title>"
lacks "no placeholder is left" "$html" "__INTAKE_DATA__"
lacks "no meeting text can close the data block" "$html" "</script><script>alert"
contains "a < in the data is escaped" "$html" '</script>'
contains "the page reads its decisions" "$html" 'db.collection("decisions")'

if command -v node >/dev/null 2>&1; then
  rt=$(node -e '
    const fs = require("fs");
    const html = fs.readFileSync(process.argv[1], "utf8");
    const m = html.match(/<script type="application\/json" id="intake-data">\n([\s\S]*?)\n<\/script>/);
    const d = JSON.parse(m[1]);
    const code = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(x => x[1]);
    new Function(code[0]);
    console.log(d.items.length + " " + d.items.find(i => i.quote && i.quote.includes("</script>")).quote.length + " " + code.length);
  ' "$PAGE" 2>&1)
  check "data parses and the page script parses (node)" "5 67 1" "$rt"
else
  echo "  skip: node not on PATH (data parse + script parse)"
fi

printf 'https://claude.ai/artifact/Ex4mple\n' > "$PD/artifact-url"
out=$(intake build --followups "$F" --recs "$PD/recs.json" --config "$PD/config.json" --out "$PAGE" --now "$NOW")
check "a second build carries page_url" "https://claude.ai/artifact/Ex4mple" "$(jq -r .page_url "$I")"
out=$(intake build --followups "$F" --out "$TMP/norecs/page.html" --now "$NOW"); rc=$?
check "build works without recs or config" "0" "$rc"
check "and File asks which repo" "files the quote as an issue (Claude asks which repo), then checks it off" \
  "$(jq -r '.items[0].choices[0].hint' "$TMP/norecs/published/items.json")"

jq --arg id "$ME_A" '.recs[$id].choice = "close"' "$PD/recs.json" > "$TMP/badrecs.json"
out=$(intake build --followups "$F" --recs "$TMP/badrecs.json" --out "$TMP/bad/page.html" --now "$NOW"); rc=$?
check "an unknown choice fails the build" "1" "$rc"
contains "naming the choices" "$out" "choice must be one of file, triage, commitment, drop"
check "no page is written for a failed build" "no" "$([[ -e "$TMP/bad/page.html" ]] && echo yes || echo no)"
jq '.followups[0].id = "1; rm -rf /"' "$F" > "$TMP/badfu.json"
out=$(intake build --followups "$TMP/badfu.json" --out "$TMP/bad/page.html" --now "$NOW"); rc=$?
check "a non-UUID id fails the build" "1" "$rc"
jq '.followups += [.followups[0]]' "$F" > "$TMP/dupfu.json"
out=$(intake build --followups "$TMP/dupfu.json" --out "$TMP/bad/page.html" --now "$NOW"); rc=$?
check "a repeated follow-up fails the build" "1" "$rc"
grep -v '^__INTAKE_DATA__$' "$SCRIPT_DIR/page.html" > "$TMP/broken-template.html"
out=$(intake build --followups "$F" --out "$TMP/bad/page.html" --template "$TMP/broken-template.html" --now "$NOW"); rc=$?
check "a template without its data line exits 2" "2" "$rc"
out=$(intake build --followups "$F" --out "$TMP/bad/page.html" --items-out "$F" --now "$NOW"); rc=$?
check "--items-out can't overwrite an input" "2" "$rc"

echo "== readback =="
D="$TMP/dec"; mkdir -p "$D"
# ME_PAGE2: no doc (waiting on you). ME_DONE: filed, done. ME_B: picked
# commitment, not acted on. ME_A: filed earlier, then changed to triage (a
# re-decision). ME_WAIT: drop, Pending. An orphan with a UUID and one without.
printf '%s' '{"status":"file","note":"","by":"u1","at":"t","result":"File: filed acme/api#9 and checked it off.","ticket":"https://github.com/acme/api/issues/9"}' > "$D/$ME_DONE.json"
printf '%s' '{"status":"commitment","note":"Already sent it.","by":"u2","at":"t"}' > "$D/$ME_B.json"
printf '%s' '{"status":"triage","note":"","by":"u1","at":"t","result":"File: skipped, the repo is public. Left open."}' > "$D/$ME_A.json"
printf '%s' '{"status":"drop","note":"","by":"u1","at":"t","result":"Pending: the Corveil MCP write was refused."}' > "$D/$ME_WAIT.json"
printf '%s' '{"status":"file","note":"","by":"u1","at":"t"}' > "$D/$OTHER.json"
printf '%s' '{"status":"bogus","note":7,"by":"u3","at":"t","ticket":"javascript:alert(1)"}' > "$D/not-a-uuid.json"
printf '%s' 'not json' > "$D/eeeeeeee-0000-4000-8000-000000000001.json"
# readback hands Claude the cards to act on, so it checks the owner first too.
out=$(intake readback --items "$I" --decisions "$D"); rc=$?
check "readback needs --config" "2 parse_args" "$rc $(jq -r .step <<<"$out")"
out=$(intake readback --config "$PD/config.json" --items "$I" --decisions "$D"); rc=$?
check "and --me and --org" "2 parse_args" "$rc $(jq -r .step <<<"$out")"
out=$(intake readback --config "$PD/config.json" --me "Danny Gershman" --org "Acme" --items "$I" --decisions "$D"); rc=$?
check "readback as someone else lists nothing to act on" "1 identity null" "$rc $(jq -r .step <<<"$out") $(jq -c .to_act <<<"$out")"
out=$(intake readback --config "$TMP/noorg.json" "${ID[@]}" --items "$I" --decisions "$D"); rc=$?
check "readback with no org in the config is refused" "1 config" "$rc $(jq -r .step <<<"$out")"

out=$(intake readback "${OWN[@]}" --items "$I" --decisions "$D"); rc=$?
check "readback exits 0" "0" "$rc"
check "counts" '{"items":5,"file":1,"triage":1,"commitment":1,"drop":1,"undecided":1,"notes":1,"waiting_on_you":1,"waiting_on_claude":3,"done":1,"to_act":4,"redecided":1,"reopened":0,"pending":1,"orphans":1,"earlier":0}' \
  "$(jq -c .counts <<<"$out")"
check "to_act: commitments and drops first, then file, then triage" \
  "$ME_B $ME_WAIT $OTHER $ME_A" "$(jq -r '[.to_act[].id] | join(" ")' <<<"$out")"
check "a changed choice is a re-decision" "true" "$(jq -r ".to_act[] | select(.id == \"$ME_A\") | .redecided" <<<"$out")"
check "each card says who decided it" "u2" "$(jq -r ".to_act[] | select(.id == \"$ME_B\") | .by" <<<"$out")"
check "a Pending result stays on the list" "true" "$(jq -r ".to_act[] | select(.id == \"$ME_WAIT\") | .pending" <<<"$out")"
check "a UUID orphan is acted on, flagged" "true" "$(jq -r ".to_act[] | select(.id == \"$OTHER\") | .orphan" <<<"$out")"
check "waiting on you" "$ME_PAGE2" "$(jq -r '.waiting_on_you | join(" ")' <<<"$out")"
check "done" "$ME_DONE" "$(jq -r '.done[].id' <<<"$out")"
check "a non-UUID orphan is invalid, never acted on" "id" "$(jq -r '.invalid[] | select(.id == "not-a-uuid" and .field == "id") | .field' <<<"$out")"
check "its bad fields are reported" "status note ticket" "$(jq -r '[.invalid[] | select(.id == "not-a-uuid" and .field != "id") | .field] | join(" ")' <<<"$out")"
check "an unreadable doc is reported" "file is not valid JSON" "$(jq -r '.invalid[] | select(.id == "eeeeeeee-0000-4000-8000-000000000001") | .problem' <<<"$out")"
check "people" '["u1","u2"]' "$(jq -c .people <<<"$out")"
printf '%s' '{"status":"drop","note":"","by":"u1","at":"t","result":"Drop: checked it off."}' > "$D/ffffffff-0000-4000-8000-000000000001.json"
out=$(intake readback "${OWN[@]}" --items "$I" --decisions "$D")
check "a finished card that aged off the page is only counted" "1 1 4" "$(jq -r '"\(.counts.orphans) \(.counts.earlier) \(.to_act | length)"' <<<"$out")"

# A doc file that isn't exactly one JSON value is reported, and the rest still read.
D2="$TMP/dec2"; cp -R "$D" "$D2"
: > "$D2/eeeeeeee-0000-4000-8000-000000000002.json"
printf '%s\n%s\n' '{"status":"drop"}' '{"status":"file"}' > "$D2/eeeeeeee-0000-4000-8000-000000000003.json"
out=$(intake readback "${OWN[@]}" --items "$I" --decisions "$D2"); rc=$?
check "an empty doc file and a two-doc file don't fail readback" "0" "$rc"
check "both are reported as unreadable" '["file is not valid JSON"] 2' \
  "$(jq -c '[.invalid[] | select(.id | endswith("000000000002") or endswith("000000000003"))] | "\(map(.problem) | unique | tojson) \(length)"' -r <<<"$out")"

# The decisions collection keeps every doc a viewer ever wrote, so it outgrows
# a command line: 300 docs with 4000-character notes are 1.2 MB, past macOS's
# ARG_MAX (1 MB) and Linux's 128 KB limit for one argument.
BIG="$TMP/big"; mkdir -p "$BIG"
long=$(printf '%04000d' 0)
for (( i = 1; i <= 300; i++ )); do
  printf '{"status":"drop","note":"%s","by":"u1","at":"2026-01-01T00:00:00Z","result":"Drop: checked it off."}' "$long" \
    > "$BIG/$(printf 'dddddddd-0000-4000-8000-%012d' "$i").json"
done
printf '%s' '{"status":"commitment","note":"","by":"u1","at":"t"}' > "$BIG/$ME_B.json"
out=$(intake readback "${OWN[@]}" --items "$I" --decisions "$BIG"); rc=$?
check "a 1.2 MB decisions collection reads back" "0 ok" "$rc $(jq -r .status <<<"$out")"
check "every doc is joined" "300 1 $ME_B" "$(jq -r '"\(.counts.earlier) \(.counts.to_act) \(.to_act[0].id)"' <<<"$out")"
cp "$BIG"/dddddddd-*.json "$PD/run/raw/decisions/"
out=$(intake collect "${ID[@]}" --config "$PD/config.json" --decisions "$PD/run/raw/decisions" --out "$TMP/big-followups.json" --now "$NOW"); rc=$?
check "collect reads the same collection" "0 ok" "$rc $(jq -r .status <<<"$out")"
rm -f "$PD"/run/raw/decisions/dddddddd-*.json

# A card left open and then sent back stays on the page while it waits on
# Claude, whatever its age: ME_OLD is from before the window.
RD="$TMP/reopen"; mkdir -p "$RD/decisions" "$RD/seen"
printf '%s' '{"status":"triage","note":"It is in acme/api.","by":"u1","at":"2026-12-11T12:00:00.000Z","result":"Triage: needs info, left open."}' > "$RD/decisions/$ME_OLD.json"
printf '%s' '{"at":"2026-12-10T09:00:00.000Z"}' > "$RD/seen/$ME_OLD.json"
intake collect "${ID[@]}" --config "$PD/config.json" --decisions "$RD/decisions" --seen "$RD/seen" --out "$TMP/reopen.json" --now "$NOW" >/dev/null
check "a reopened card from before the window is kept, as waiting" "waiting" \
  "$(jq -r --arg id "$ME_OLD" '.followups[] | select(.id == $id) | .shown_because' "$TMP/reopen.json")"
printf '%s' '{"at":"2026-12-11T12:00:00.000Z"}' > "$RD/seen/$ME_OLD.json"
intake collect "${ID[@]}" --config "$PD/config.json" --decisions "$RD/decisions" --seen "$RD/seen" --out "$TMP/reopen.json" --now "$NOW" >/dev/null
check "once Claude has seen it, it ages off" "" \
  "$(jq -r --arg id "$ME_OLD" '.followups[] | select(.id == $id) | .shown_because' "$TMP/reopen.json")"

# The doc_state rules one at a time, through the inline list output shape.
state_of() { # state_of <doc-json> [seen-at] → the item's state
  printf '{"id":"%s","data":%s,"version":3}\n' "$ME_PAGE2" "$1" > "$TMP/one.jsonl"
  if [[ -n "${2:-}" ]]; then
    printf '{"id":"%s","data":{"at":"%s"},"version":7}\n' "$ME_PAGE2" "$2" > "$TMP/seen.jsonl"
  else
    : > "$TMP/seen.jsonl"
  fi
  intake readback "${OWN[@]}" --items "$I" --decisions "$TMP/one.jsonl" --seen "$TMP/seen.jsonl" \
    | jq -r ".items[] | select(.id == \"$ME_PAGE2\") | .state + \" \" + (.version | tostring)"
}
check "no status, no note: you" "you 3" "$(state_of '{"status":null,"note":"  "}')"
check "a status: claude" "claude 3" "$(state_of '{"status":"drop"}')"
check "a note alone: claude" "claude 3" "$(state_of '{"status":null,"note":"is this a dupe?"}')"
check "Note: answered, no status: done" "done 3" "$(state_of '{"status":null,"note":"dupe?","result":"Note: yes, of #12."}')"
check "Note: answered, then a choice: claude" "claude 3" "$(state_of '{"status":"drop","note":"dupe?","result":"Note: yes, of #12."}')"
# The `seen` collection holds {at} per card: the `at` Claude acted on, written
# with the result. The page writes `at` on every change, so a card whose `at`
# moved on was changed since.
check "Note: answered, unchanged since (at = seen): done" "done 3" \
  "$(state_of '{"status":null,"note":"dupe?","at":"2026-12-11T09:00:00.000Z","result":"Note: yes, of #12."}' 2026-12-11T09:00:00.000Z)"
check "Note: answered, the note written again: claude" "claude 3" \
  "$(state_of '{"status":null,"note":"and of #13?","at":"2026-12-11T09:05:00.000Z","result":"Note: yes, of #12."}' 2026-12-11T09:00:00.000Z)"
out=$(intake readback "${OWN[@]}" --items "$I" --decisions "$TMP/one.jsonl" --seen "$TMP/seen.jsonl")
check "it's on the list, marked reopened, with the at to write as seen and the seen doc's version" \
  "$ME_PAGE2 true 1 false 2026-12-11T09:05:00.000Z 2026-12-11T09:00:00.000Z 7" \
  "$(jq -r '.counts.reopened as $n | .to_act[0] | "\(.id) \(.reopened) \($n) \(.redecided) \(.at) \(.seen) \(.seen_version)"' <<<"$out")"
check "a seen field inside the decision doc is ignored: only the seen collection counts" "done 3" \
  "$(state_of '{"status":"triage","note":"x","at":"2026-12-11T12:00:00Z","seen":"2026-12-11T09:00:00Z","result":"Triage: needs info, left open."}')"
check "a note cleared since, no choice: done" "done 3" \
  "$(state_of '{"status":null,"note":" ","at":"2026-12-11T09:05:00Z","result":"Note: yes, of #12."}' 2026-12-11T09:00:00Z)"
check "a result with no seen: done" "done 3" "$(state_of '{"status":null,"note":"x","at":"2026-12-11T09:05:00Z","result":"Note: yes."}')"
# A card left open: a new note, or the same choice picked again, sends it back.
check "Triage left open, unchanged since: done" "done 3" \
  "$(state_of '{"status":"triage","note":"","at":"2026-12-11T09:00:00Z","result":"Triage: needs info, left open. Which repo?"}' 2026-12-11T09:00:00Z)"
check "Triage left open, then a note with the missing info: claude" "claude 3" \
  "$(state_of '{"status":"triage","note":"It is in acme/api","at":"2026-12-11T12:00:00.000Z","result":"Triage: needs info, left open. Which repo?"}' 2026-12-11T09:00:00Z)"
check "Triage declined, then Triage picked again: claude" "claude 3" \
  "$(state_of '{"status":"triage","note":"","at":"2026-12-11T12:00:00Z","result":"Triage: not filed, you declined the draft. Left open."}' 2026-12-11T09:00:00Z)"
check "a choice changed since is a re-decision, not reopened" "true false" \
  "$(state_of '{"status":"drop","note":"","at":"2026-12-11T12:00:00Z","result":"Triage: needs info, left open."}' 2026-12-11T09:00:00Z >/dev/null
     intake readback "${OWN[@]}" --items "$I" --decisions "$TMP/one.jsonl" --seen "$TMP/seen.jsonl" | jq -r '"\(.to_act[0].redecided) \(.to_act[0].reopened)"')"
check "a filed card changed since goes back too (the check re-reads it first and never files twice)" "claude 3" \
  "$(state_of '{"status":"file","note":"also X","at":"2026-12-11T12:00:00Z","result":"File: filed acme/api#3 and checked it off.","ticket":"https://github.com/acme/api/issues/3"}' 2026-12-11T09:00:00Z)"
check "the choice cleared since, no note: done" "done 3" \
  "$(state_of '{"status":null,"note":"","at":"2026-12-11T12:00:00Z","result":"Triage: needs info, left open."}' 2026-12-11T09:00:00Z)"
check "Drop: for drop: done" "done 3" "$(state_of '{"status":"drop","result":"Drop: checked it off."}')"
check "Commitment: then drop: claude" "claude 3" "$(state_of '{"status":"drop","result":"Commitment: checked it off."}')"
check "a result, then the choice cleared: done" "done 3" "$(state_of '{"status":null,"result":"File: filed acme/api#3 and checked it off."}')"
check "Closed: is final for any choice" "done 3" "$(state_of '{"status":"triage","result":"Closed: already checked off in Corveil."}')"
check "an invalid status reads undecided" "you 3" "$(state_of '{"status":"go"}')"

out=$(intake readback "${OWN[@]}" --items "$F" --decisions "$D"); rc=$?
check "readback refuses a file that isn't this page's items" "2" "$rc"
out=$(intake readback "${OWN[@]}" --items "$I"); rc=$?
check "readback needs --decisions" "2" "$rc"

echo "== state =="
SS="$TMP/state/my-follow-ups"
out=$(intake state pull --page-dir "$TMP/fresh" --state-dir "$SS")
check "pull with nothing saved copies nothing" "0" "$(jq '.files | length' <<<"$out")"
out=$(intake state push --page-dir "$PD" --state-dir "$SS")
check "push saves the config, the URL, the recs and the published cards" \
  '["config.json","artifact-url","recs.json","published/items.json"]' "$(jq -c .files <<<"$out")"
check "and nothing else" "artifact-url config.json published recs.json | items.json" "$(cd "$SS" && echo *) | $(cd "$SS/published" && echo *)"
out=$(intake state pull --page-dir "$TMP/other" --state-dir "$SS")
check "pull restores them on another machine" "https://claude.ai/artifact/Ex4mple" "$(cat "$TMP/other/artifact-url")"
check "with the cards as last published" "same" "$(cmp -s "$I" "$TMP/other/published/items.json" && echo same)"
# A machine claiming the shared job for the first time has never built the
# page: the check reads back against the pulled cards, as the local one does.
here=$(intake readback "${OWN[@]}" --items "$I" --decisions "$D" | jq -c '{counts, to_act: [.to_act[].id]}')
contains "the local readback has work to compare" "$here" "\"to_act\":[\""
out=$(intake readback --config "$TMP/other/config.json" "${ID[@]}" --items "$TMP/other/published/items.json" --decisions "$D"); rc=$?
check "so its readback acts on the same decisions" "0 $here" "$rc $(jq -c '{counts, to_act: [.to_act[].id]}' <<<"$out")"
mkdir -p "$TMP/wrong/published"
printf '%s' '{"contract":"decision-page/1","surface":"crow-triage","items":[]}' > "$TMP/wrong/published/items.json"
out=$(intake state push --page-dir "$TMP/wrong" --state-dir "$TMP/wrong-state"); rc=$?
check "another page's items are refused" "1" "$rc"
contains "and named" "$(jq -r '.errors | join(" ")' <<<"$out")" "published/items.json is not this page's items"
mkdir -p "$TMP/linked"; ln -s "$PD/published" "$TMP/linked/published"
out=$(intake state push --page-dir "$TMP/linked" --state-dir "$TMP/linked-state"); rc=$?
check "a symlinked published folder is refused" "1" "$rc"
ln -s "$PD/config.json" "$TMP/other/recs.json.link"; rm -f "$TMP/other/recs.json"; mv "$TMP/other/recs.json.link" "$TMP/other/recs.json"
out=$(intake state push --page-dir "$TMP/other" --state-dir "$SS"); rc=$?
check "a symlink is refused" "1" "$rc"
check "and the saved state is untouched" "true" "$(jq 'has("recs")' "$SS/recs.json")"
rm -f "$TMP/other/recs.json"; printf 'nope' > "$TMP/other/config.json"
out=$(intake state push --page-dir "$TMP/other" --state-dir "$SS"); rc=$?
check "invalid JSON is refused" "1" "$rc"
out=$(CROW_JOB_STATE_DIR="$TMP/gone" intake state push --page-dir "$PD" --state-dir "$TMP/gone/my-follow-ups"); rc=$?
check "a run that has ended can't save" "1" "$rc"
contains "and says so" "$out" "this shared job run has ended"
out=$(intake state sideways --page-dir "$PD" --state-dir "$SS"); rc=$?
check "state needs pull or push" "2" "$rc"

echo "== usage =="
out=$(intake bogus); rc=$?
check "unknown subcommand exits 2" "2" "$rc"
out=$(intake build --followups "$F" --nope); rc=$?
check "unknown flag exits 2" "2" "$rc"
out=$(intake build --followups "$F" --out "$TMP/x.html" --now "yesterday"); rc=$?
check "a bad --now exits 2" "2" "$rc"

echo
echo "intake_test: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
