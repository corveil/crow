#!/usr/bin/env bash
# Unit tests for control-room.sh (CROW-1712): the page build from
# `crow page list` output (from a file and from the CLI), its order, what it
# leaves out, escaping, and the errors it reports.
#
# Pure file in, JSON out: nothing touches claude.ai or a running crowd. The
# CLI path runs against a fake `crow` ($CROW_BIN). When node is on PATH the
# built page's data block is parsed back and its inline script syntax-checked.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOM_SH="$SCRIPT_DIR/control-room.sh"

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1712-control-room-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

room() { bash "$ROOM_SH" "$@"; }

# `crow page list` output: a brief with cards waiting, a triage with nothing
# waiting, a release review with no items as data, a page whose items.json
# went missing, and one row that isn't a page.
PAGES="$TMP/pages.json"
cat > "$PAGES" <<'JSON'
{
  "registry": "/Users/op/Dev/.claude/pages.json",
  "pages": [
    {"url": "https://claude.ai/artifact/Tr1age", "surface": "crow-triage", "title": "CI Ticket Triage",
     "last_run": "2026-12-11T12:00:00Z", "registered_at": "2026-12-01T09:00:00Z",
     "session": "6F1D2C3B-0000-4000-8000-000000000001", "session_name": "ci triage",
     "items": "/Users/op/Dev/.claude/triage/ci/published/items.json",
     "decisions": "/Users/op/Dev/.claude/triage/ci/raw/decisions",
     "run_id": "ci", "run_at": "2026-12-11T11:59:00Z", "item_count": 4, "waiting": 0, "waiting_ids": [],
     "decisions_at": "2026-12-11T12:30:00Z", "problem": null},
    {"url": "https://claude.ai/artifact/Br1ef", "surface": "crow-backlog-brief", "title": "Backlog <Brief> & co",
     "last_run": "2026-12-11T08:00:00Z", "registered_at": "2026-12-01T09:00:00Z",
     "session": null, "session_name": null,
     "items": "/Users/op/Dev/.claude/backlog-brief/acme/published/items.json",
     "decisions": "/Users/op/Dev/.claude/backlog-brief/acme/rounds/r20261211/raw/decisions",
     "run_id": "r20261211", "run_at": "2026-12-11T08:00:00Z", "item_count": 9, "waiting": 6,
     "waiting_ids": ["a", "b", "c", "d", "e", "f"], "decisions_at": null, "problem": null},
    {"url": "https://claude.ai/artifact/Rel", "surface": "crow-release-review", "title": "Release v1.4",
     "last_run": "2026-12-10T08:00:00Z", "registered_at": "2026-12-10T08:00:00Z",
     "session": null, "session_name": null, "items": null, "decisions": null,
     "run_id": null, "run_at": null, "item_count": null, "waiting": null, "waiting_ids": [],
     "decisions_at": null, "problem": null},
    {"url": "https://claude.ai/artifact/Sm4ll", "surface": "crow-triage", "title": "Small triage",
     "last_run": "2026-12-11T13:00:00Z", "registered_at": "2026-12-11T13:00:00Z",
     "session": null, "session_name": null, "items": "/Users/op/Dev/.claude/triage/s/published/items.json",
     "decisions": null, "run_id": "s", "run_at": null, "item_count": 2, "waiting": 2,
     "waiting_ids": ["1", "2"], "decisions_at": null, "problem": null},
    {"url": "https://claude.ai/artifact/G0ne", "surface": "crow-triage", "title": "Gone",
     "last_run": "2026-12-09T08:00:00Z", "registered_at": "2026-12-09T08:00:00Z",
     "session": null, "session_name": null, "items": "/Users/op/Dev/.claude/triage/gone/published/items.json",
     "decisions": null, "run_id": null, "run_at": null, "item_count": null, "waiting": null, "waiting_ids": [],
     "decisions_at": null, "problem": "items file not found: /Users/op/Dev/.claude/triage/gone/published/items.json"},
    {"url": "javascript:alert(1)", "surface": "crow-triage", "title": "Not a page"}
  ]
}
JSON

DIR="$TMP/room"

echo "== build from a pages file =="
out=$(room build --dir "$DIR" --pages "$PAGES" --now 2026-12-11T14:00:00Z); rc=$?
check "build exits 0" "0" "$rc"
check "status ok" "ok" "$(jq -r .status <<<"$out")"
check "five pages (the javascript: row is dropped)" "5" "$(jq -r .pages <<<"$out")"
check "eight items wait in all" "8" "$(jq -r .waiting <<<"$out")"
check "two pages have items waiting" "2" "$(jq -r .pages_waiting <<<"$out")"
check "two pages are not counted" "2" "$(jq -r .not_counted <<<"$out")"
check "the missing items file is reported" "https://claude.ai/artifact/G0ne" "$(jq -r '.problems[0].url' <<<"$out")"
contains "with its path, for the report" "$(jq -r '.problems[0].problem' <<<"$out")" "/Users/op/Dev/.claude/triage/gone"
check "no page URL before the first publish" "null" "$(jq -r .page_url <<<"$out")"
check "--pages writes no snapshot" "no" "$([[ -f "$DIR/pages.json" ]] && echo yes || echo no)"

PAGE="$DIR/page.html"
html=$(cat "$PAGE")
data=$(awk '/id="room-data"/{getline; print; exit}' "$PAGE")
check "the data block is one line of JSON" "true" "$(jq -r 'has("pages")' <<<"$data" 2>/dev/null)"
check "generated_at is --now" "2026-12-11T14:00:00Z" "$(jq -r .generated_at <<<"$data")"
check "most waiting first, then nothing waiting, then not counted (newest run first)" \
  "Br1ef Sm4ll Tr1age Rel G0ne" \
  "$(jq -r '[.pages[].url | sub("https://claude.ai/artifact/"; "")] | join(" ")' <<<"$data")"
lacks "local paths stay out of the page" "$html" "/Users/op/Dev"
lacks "session ids stay out of the page" "$html" "6F1D2C3B"
lacks "the javascript: URL is not on the page" "$html" "javascript:alert"
contains "the session name is on the page" "$html" '"session_name":"ci triage"'
contains "a problem is on the page without its path" "$html" '"problem":"items file not found: …"'
# grep -F, not `contains`: bash 3.2 still reads a backslash in a quoted [[ == ]] pattern as an escape.
# `command` skips any shell function named grep, so the system grep reads -F literally.
check "a < in a title is escaped in the data" "1" "$(command grep -cF 'Backlog \u003cBrief> & co' "$PAGE")"
check "exactly one data block" "1" "$(grep -c 'id="room-data"' "$PAGE")"
check "the placeholder is gone" "0" "$(grep -c '__CONTROL_ROOM_DATA__' "$PAGE")"
contains "the page has its title" "$html" "<title>Control room</title>"

if command -v node >/dev/null 2>&1; then
  rt=$(node -e '
    const fs = require("fs");
    const html = fs.readFileSync(process.argv[1], "utf8");
    const m = html.match(/<script type="application\/json" id="room-data">\n([\s\S]*?)\n<\/script>/);
    const d = JSON.parse(m[1]);
    const code = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(x => x[1]);
    new Function(code[0]);
    console.log(d.pages.length + " " + d.pages[0].title + " " + code.length);
  ' "$PAGE" 2>&1)
  check "data parses and the page script parses (node)" "5 Backlog <Brief> & co 1" "$rt"
else
  echo "  skip: node not on PATH (data round-trip + script parse)"
fi

echo "== the page URL rides along once published =="
printf 'https://claude.ai/artifact/C0ntrol\n' > "$DIR/artifact-url"
out=$(room build --dir "$DIR" --pages "$PAGES" --now 2026-12-11T14:00:00Z)
check "page_url comes from artifact-url" "https://claude.ai/artifact/C0ntrol" "$(jq -r .page_url <<<"$out")"
printf 'not a url\n' > "$DIR/artifact-url"
out=$(room build --dir "$DIR" --pages "$PAGES"); rc=$?
check "a damaged artifact-url exits 2" "2" "$rc"
contains "and says so" "$out" "no http(s) URL"
rm -f "$DIR/artifact-url"

echo "== build from the CLI =="
FAKE="$TMP/bin"
mkdir -p "$FAKE"
cat > "$FAKE/crow" <<SH
#!/usr/bin/env bash
[[ "\$1 \$2" == "page list" ]] || { echo "unexpected: \$*" >&2; exit 64; }
cat "$PAGES"
SH
chmod +x "$FAKE/crow"
out=$(CROW_BIN="$FAKE/crow" room build --dir "$DIR" --now 2026-12-11T14:00:00Z); rc=$?
check "build without --pages runs crow page list" "0" "$rc"
check "and lists the same pages" "5" "$(jq -r .pages <<<"$out")"
check "and saves the listing as pages.json" "6" "$(jq -r '.pages | length' "$DIR/pages.json")"

cat > "$FAKE/down" <<'SH'
#!/usr/bin/env bash
echo '{"error":"crowd is not running"}' >&2
exit 1
SH
chmod +x "$FAKE/down"
out=$(CROW_BIN="$FAKE/down" room build --dir "$DIR"); rc=$?
check "a failing crow page list exits 2" "2" "$rc"
contains "and names the step" "$out" '"step":"pages"'
contains "and passes the CLI's error on" "$out" "crowd is not running"

echo "== trial flags (#1810) =="
# `crow flag list` output: one past expiry with no verdict, one within 2 days
# of it, one off, one kept and one killed.
FLAGS="$TMP/flags.json"
cat > "$FLAGS" <<'JSON'
{
  "now": "2026-12-11T14:00:00Z", "waiting": 2, "needs_verdict": 1,
  "flags": [
    {"key": "threads.lineage", "summary": "Show a thread's <lineage>", "owner": "dhilgaertner", "metric": "Threads reopened",
     "scope": "perSession", "issue": 1820, "issue_url": "https://github.com/corveil/crow/issues/1820",
     "state": "on", "enabled": true, "started_at": "2026-12-05T09:00:00Z", "expires_at": "2026-12-12T09:00:00Z",
     "days_left": 1, "expiring_soon": true, "waiting": true, "verdict": null, "verdict_at": null, "verdict_by": null, "note": null,
     "overrides": [{"session_id": "9A9A9A9A-0000-4000-8000-000000000009", "session_name": "probe", "on": true}]},
    {"key": "threads.idlePark", "summary": "Park idle threads", "owner": "dgershman", "metric": "Manager turns per merged PR",
     "scope": "global", "issue": 1818, "issue_url": "https://github.com/corveil/crow/issues/1818",
     "state": "needs_verdict", "enabled": true, "started_at": "2026-12-01T09:00:00Z", "expires_at": "2026-12-08T09:00:00Z",
     "days_left": 0, "expiring_soon": false, "waiting": true, "verdict": null, "verdict_at": null, "verdict_by": null, "note": null,
     "overrides": []},
    {"key": "session.autonomy", "summary": "Off", "owner": "dgershman", "metric": "m", "scope": "global", "issue": 1817,
     "issue_url": "https://github.com/corveil/crow/issues/1817", "state": "off", "enabled": false, "started_at": null,
     "expires_at": null, "days_left": null, "expiring_soon": false, "waiting": false, "verdict": null, "verdict_at": null,
     "verdict_by": null, "note": null, "overrides": []},
    {"key": "threads.inbox", "summary": "Kept", "owner": "dgershman", "metric": "m", "scope": "global", "issue": 1819,
     "issue_url": "https://github.com/corveil/crow/issues/1819", "state": "kept", "enabled": true,
     "started_at": "2026-11-20T09:00:00Z", "expires_at": "2026-11-27T09:00:00Z", "days_left": null, "expiring_soon": false,
     "waiting": false, "verdict": "keep", "verdict_at": "2026-11-28T10:00:00Z", "verdict_by": "Dana Smith", "note": "Ship it",
     "overrides": []},
    {"key": "machines.identity", "summary": "Killed", "owner": "dgershman", "metric": "m", "scope": "global", "issue": 1830,
     "issue_url": "https://github.com/corveil/crow/issues/1830", "state": "killed", "enabled": false,
     "started_at": "2026-11-10T09:00:00Z", "expires_at": "2026-11-17T09:00:00Z", "days_left": null, "expiring_soon": false,
     "waiting": false, "verdict": "kill", "verdict_at": "2026-11-18T10:00:00Z", "verdict_by": null, "note": null,
     "overrides": []}
  ]
}
JSON
REC="$TMP/recorded.json"
echo '{"machines.identity:2026-11-10T09:00:00Z": {"id": "e-9", "verdict": "kill", "verdict_at": "2026-11-18T10:00:00Z", "since": "2026-11-18T11:00:00Z", "recorded_at": "2026-11-18T11:00:00Z", "pending": []}}' > "$REC"
FDIR="$TMP/flag-room"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$REC" --now 2026-12-11T14:00:00Z); rc=$?
check "build with flags exits 0" "0" "$rc"
check "five flags registered" "5" "$(jq -r .flags <<<"$out")"
check "the expired and the expiring flag wait; the off, kept and killed don't" "2" "$(jq -r .flags_waiting <<<"$out")"
check "they count as waiting on a person (8 page items + 2 flags)" "10" "$(jq -r .waiting <<<"$out")"
check "needs a verdict first, then soonest to expire" '[["threads.idlePark","needs_verdict"],["threads.lineage","on"]]' \
  "$(jq -c '[.waiting_flags[] | [.key, .state]]' <<<"$out")"
check "only the kept verdict has no mark" "1" "$(jq -r .flags_to_record <<<"$out")"
check "no flags problem" "null" "$(jq -r .flags_problem <<<"$out")"
check "--flags writes no snapshot" "no" "$([[ -f "$FDIR/flags.json" ]] && echo yes || echo no)"
fhtml=$(cat "$FDIR/page.html")
fdata=$(awk '/id="room-data"/{getline; print; exit}' "$FDIR/page.html")
check "the page data holds the two waiting flags" '["threads.idlePark","threads.lineage"]' "$(jq -c '[.flags[].key]' <<<"$fdata")"
check "with the fields the page shows" '{"key":"threads.lineage","owner":"dhilgaertner","metric":"Threads reopened","state":"on","days_left":1,"expires_at":"2026-12-12T09:00:00Z","verdict":null,"issue_url":"https://github.com/corveil/crow/issues/1820"}' \
  "$(jq -c '.flags[1] | {key, owner, metric, state, days_left, expires_at, verdict, issue_url}' <<<"$fdata")"
lacks "a flag's session overrides stay out of the page" "$fhtml" "9A9A9A9A"
lacks "the off flag is not on the page" "$fhtml" "session.autonomy"
# They include flags only expiring soon, so the summary says waiting, not "need".
contains "the summary figure counts them as waiting on a verdict" "$fhtml" '"trial flags waiting on a verdict"'
lacks "and never says they all need one" "$fhtml" "trial flags need a verdict"
# The backslash is built here, so no tool that reads this file turns the escape into the character.
bs=$'\\'
check "a < in a flag summary is escaped in the data" "1" "$(command grep -cF "Show a thread's ${bs}u003clineage>" "$FDIR/page.html")"

echo '{"machines.identity:2026-11-10T09:00:00Z": {"id": "e-9", "verdict": "keep", "verdict_at": "2026-11-17T10:00:00Z"}}' > "$TMP/recorded-old.json"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/recorded-old.json")
check "a mark for an earlier verdict doesn't count as recorded" "2" "$(jq -r .flags_to_record <<<"$out")"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/no-such-file.json")
check "with no mark file, every verdict is to record" "2" "$(jq -r .flags_to_record <<<"$out")"
printf 'not json\n' > "$TMP/recorded-junk.json"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/recorded-junk.json"); rc=$?
check "a damaged mark file still builds, counting every verdict" "0:2" "$rc:$(jq -r .flags_to_record <<<"$out")"
# session.autonomy is off now, but two earlier trials had verdicts (a later
# `crow flag on` or `off` replaced them): the marked one is recorded, the
# other still counts, and a junk entry doesn't.
jq '(.flags[] | select(.key == "session.autonomy")).earlier_verdicts = [
      {"started_at": "2026-11-01T09:00:00Z", "verdict": "kill", "verdict_at": "2026-11-08T10:00:00Z"},
      {"started_at": "2026-11-12T09:00:00Z", "verdict": "keep", "verdict_at": "2026-11-19T10:00:00Z"},
      "junk", {"started_at": "2026-11-20T09:00:00Z", "verdict": "maybe"}]' "$FLAGS" > "$TMP/flags-earlier.json"
jq '. + {"session.autonomy:2026-11-01T09:00:00Z": {"id": "e-7", "verdict": "kill", "verdict_at": "2026-11-08T10:00:00Z"}}' "$REC" > "$TMP/recorded-earlier.json"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$TMP/flags-earlier.json" --recorded "$TMP/recorded-earlier.json"); rc=$?
check "an earlier verdict a later on or off replaced still counts until it is recorded" "0:2" "$rc:$(jq -r .flags_to_record <<<"$out")"
check "and an off flag with earlier verdicts doesn't wait on a person" "2" "$(jq -r .flags_waiting <<<"$out")"
# A verdict recorded with a link still pending (its issue wasn't in the graph
# yet) counts while /crow-record-decisions would retry it: 7 days from the
# mark's since, else its recorded_at. Otherwise Phase 4 never runs to retry it.
MK="machines.identity:2026-11-10T09:00:00Z"
jq --arg mk "$MK" '.[$mk] += {"pending": ["REFERENCES Issue corveil/crow#1830"], "since": "2026-12-10T12:00:00Z"}' "$REC" > "$TMP/recorded-pending.json"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/recorded-pending.json" --now 2026-12-11T14:00:00Z)
check "a verdict with a link pending inside 7 days counts, so Phase 4 retries it" "2" "$(jq -r .flags_to_record <<<"$out")"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/recorded-pending.json" --now 2026-12-17T11:59:59Z)
check "…up to the last second of the 7 days" "2" "$(jq -r .flags_to_record <<<"$out")"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/recorded-pending.json" --now 2026-12-17T12:00:00Z)
check "…and not once they are over" "1" "$(jq -r .flags_to_record <<<"$out")"
jq --arg mk "$MK" '.[$mk] |= (del(.since) + {"pending": ["REFERENCES Issue corveil/crow#1830"], "recorded_at": "2026-12-10T12:00:00Z"})' "$REC" > "$TMP/recorded-pending-old.json"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/recorded-pending-old.json" --now 2026-12-11T14:00:00Z)
check "a mark with no since starts the 7 days at recorded_at" "2" "$(jq -r .flags_to_record <<<"$out")"
jq --arg mk "$MK" '.[$mk] += {"pending": ["REFERENCES Issue corveil/crow#1830"], "since": "2026-12-12T12:00:00Z"}' "$REC" > "$TMP/recorded-pending-future.json"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/recorded-pending-future.json" --now 2026-12-11T14:00:00Z)
check "a since in the future doesn't count, as in record.sh" "1" "$(jq -r .flags_to_record <<<"$out")"
# The control room counts exactly what record.sh flags-plan would record.
RECORD_SH="$SCRIPT_DIR/../crow-record-decisions/record.sh"
if [[ -f "$RECORD_SH" ]]; then
  for t in 2026-12-11T14:00:00Z 2026-12-17T12:00:00Z; do
    room_n=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$FLAGS" --recorded "$TMP/recorded-pending.json" --now "$t" | jq -r .flags_to_record)
    plan_n=$(bash "$RECORD_SH" flags-plan --flags "$FLAGS" --recorded "$TMP/recorded-pending.json" --corveil yes --now "$t" | jq -r .counts.to_record)
    check "at $t the control room and flags-plan agree" "$plan_n" "$room_n"
  done
fi

if command -v node >/dev/null 2>&1; then
  rt=$(node -e '
    const fs = require("fs");
    const html = fs.readFileSync(process.argv[1], "utf8");
    const m = html.match(/<script type="application\/json" id="room-data">\n([\s\S]*?)\n<\/script>/);
    const d = JSON.parse(m[1]);
    const code = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(x => x[1]);
    new Function(code[0]);
    console.log(d.flags.length + " " + d.flags[1].summary);
  ' "$FDIR/page.html" 2>&1)
  check "flag data parses and the page script parses (node)" "2 Show a thread's <lineage>" "$rt"
fi

printf '{"hello": 1}\n' > "$TMP/flags-wrong.json"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$TMP/flags-wrong.json"); rc=$?
check "flags that aren't crow flag list output still build" "0" "$rc"
contains "and say so in flags_problem" "$(jq -r .flags_problem <<<"$out")" "no flags array"
check "with no flags counted" "0:0:8" "$(jq -r '"\(.flags):\(.flags_waiting):\(.waiting)"' <<<"$out")"
out=$(room build --dir "$FDIR" --pages "$PAGES" --flags "$TMP/no-flags-file.json"); rc=$?
check "a missing --flags file exits 2" "2" "$rc"
out=$(room build --dir "$FDIR" --pages "$PAGES")
check "a build from --pages alone reads no flags" "0:null" "$(jq -r '"\(.flags):\(.flags_problem)"' <<<"$out")"

echo "== trial flags from the CLI =="
cat > "$FAKE/crow-flags" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "page list") cat "$PAGES" ;;
  "flag list") cat "$FLAGS" ;;
  *) echo "unexpected: \$*" >&2; exit 64 ;;
esac
SH
chmod +x "$FAKE/crow-flags"
out=$(CROW_BIN="$FAKE/crow-flags" room build --dir "$FDIR" --recorded "$REC" --now 2026-12-11T14:00:00Z); rc=$?
check "build from the CLI runs crow flag list too" "0:5:2:1" "$rc:$(jq -r '"\(.flags):\(.flags_waiting):\(.flags_to_record)"' <<<"$out")"
check "and saves it as flags.json" "5" "$(jq -r '.flags | length' "$FDIR/flags.json")"
cat > "$FAKE/old-crowd" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "page list") cat "$PAGES" ;;
  *) echo '{"error":"unknown method: flag-list"}' >&2; exit 1 ;;
esac
SH
chmod +x "$FAKE/old-crowd"
out=$(CROW_BIN="$FAKE/old-crowd" room build --dir "$FDIR" --now 2026-12-11T14:00:00Z); rc=$?
check "a failing crow flag list still builds" "0" "$rc"
contains "with flags_problem saying why" "$(jq -r .flags_problem <<<"$out")" "crow flag list failed"
contains "and passing the CLI's error on" "$(jq -r .flags_problem <<<"$out")" "unknown method: flag-list"
check "the pages are all there, no flags counted" "5:0:8" "$(jq -r '"\(.pages):\(.flags):\(.waiting)"' <<<"$out")"
check "and a stale flags.json is removed" "no" "$([[ -f "$FDIR/flags.json" ]] && echo yes || echo no)"
lacks "the page has no flags" "$(awk '/id="room-data"/{getline; print; exit}' "$FDIR/page.html")" "threads."

echo "== no pages =="
printf '{"pages": [], "registry": "/x/.claude/pages.json"}\n' > "$TMP/empty.json"
out=$(room build --dir "$TMP/empty" --pages "$TMP/empty.json"); rc=$?
check "an empty registry still builds" "0" "$rc"
check "with no pages" "0" "$(jq -r .pages <<<"$out")"
check "and nothing waiting" "0" "$(jq -r .waiting <<<"$out")"

echo "== bad input =="
printf '{"sessions": []}\n' > "$TMP/wrong.json"
out=$(room build --dir "$DIR" --pages "$TMP/wrong.json"); rc=$?
check "output that isn't crow page list exits 1" "1" "$rc"
contains "and says why" "$out" "no pages array"
printf 'not json\n' > "$TMP/junk.json"
out=$(room build --dir "$DIR" --pages "$TMP/junk.json"); rc=$?
check "junk exits 1" "1" "$rc"

echo "== usage =="
out=$(room build --dir "$DIR" --pages "$TMP/missing.json"); rc=$?
check "a missing pages file exits 2" "2" "$rc"
out=$(room build --dir "$DIR" --pages "$PAGES" --now yesterday); rc=$?
check "a bad --now exits 2" "2" "$rc"
out=$(room bogus); rc=$?
check "unknown subcommand exits 2" "2" "$rc"
out=$(room build --nope); rc=$?
check "unknown flag exits 2" "2" "$rc"
printf 'no marker\n' > "$TMP/bad-template.html"
out=$(room build --dir "$DIR" --pages "$PAGES" --template "$TMP/bad-template.html"); rc=$?
check "a template without the data line exits 2" "2" "$rc"

echo
echo "control_room_test: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
