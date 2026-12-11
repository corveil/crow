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
