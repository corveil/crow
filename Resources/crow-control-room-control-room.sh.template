#!/usr/bin/env bash
# crow-control-room helper (CROW-1712) — the deterministic half of
# /crow-control-room. The LLM half (publishing the page, reporting it) lives
# in SKILL.md.
#
#   build [--dir D] [--pages F] [--flags F] [--recorded F] [--template F] [--now T]
#         read the registered pages and the trial flags, and write D/page.html
#         (and D/pages.json, D/flags.json)
#
# --dir is the control room's folder (default .claude/control-room, run from
# the dev root). It holds page.html, the pages snapshot pages.json, and
# artifact-url once the page is published.
#
# --pages reads the pages from a file holding `crow page list` output.
# Without it, build runs `crow page list` itself ($CROW_BIN overrides the
# binary) and saves the output as D/pages.json.
#
# --flags reads the trial flags from a file holding `crow flag list` output
# (#1810). Without it, a build that runs `crow page list` also runs `crow flag
# list` and saves it as D/flags.json; a build from --pages reads no flags.
# A flag read that fails (an older crowd has no `crow flag`) never fails the
# build: it reports flags_problem and the page has no flags. Flags past their
# expiry with no verdict, or within 2 days of it, show on the page and count
# as waiting on a person. --recorded is the Corveil record step's mark file for
# trial-flag verdicts (default .claude/crow-flags/recorded.json): each verdict
# with no mark there, on a flag's current trial or in its earlier_verdicts (a
# trial a restart or `crow flag off` replaced), counts in flags_to_record, and
# so does one recorded with links still pending inside their 7-day retry
# window, the rule `record.sh flags-plan` applies, so Phase 4 retries them.
#
# The built page carries each page's url, surface, title, last run, run id,
# item and waiting counts, when the decisions were last read, its session's
# name, and any problem. Local paths (items, decisions, and any path in a
# problem) and session ids stay out of it. Pages are ordered most waiting first, then newest run first.
# Flags carry their key, summary, owner, metric, state, dates, verdict and
# issue link; never their per-session overrides.
#
# Prints one JSON object and exits 0 on success, 1 when the pages input isn't
# `crow page list` output, 2 on a usage or environment error. Requires jq 1.6
# or newer.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIR=".claude/control-room"
PAGES=""
FLAGS=""
RECORDED=".claude/crow-flags/recorded.json"
TEMPLATE="$SCRIPT_DIR/page.html"
NOW=""
CROW_BIN="${CROW_BIN:-crow}"

die() { # die <step> <message>
  jq -cn --arg step "$1" --arg msg "$2" '{status:"error", step:$step, message:$msg}'
  exit 2
}

usage() {
  sed -n '2,37p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 2
}

# Same floor as triage.sh: the filters below are written for jq 1.6.
require_jq_16() {
  command -v jq >/dev/null 2>&1 || { echo '{"status":"error","step":"preflight","message":"jq is required"}'; exit 2; }
  local v
  v=$(jq --version 2>/dev/null)
  if [[ "$v" =~ ^jq-([0-9]+)\.([0-9]+) ]]; then
    local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
    if (( major < 1 || (major == 1 && minor < 6) )); then
      die "preflight" "jq 1.6 or newer is required (found $v at $(command -v jq))"
    fi
  fi
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dir)      DIR="${2:-}"; shift 2 ;;
      --pages)    PAGES="${2:-}"; shift 2 ;;
      --flags)    FLAGS="${2:-}"; shift 2 ;;
      --recorded) RECORDED="${2:-}"; shift 2 ;;
      --template) TEMPLATE="${2:-}"; shift 2 ;;
      --now)      NOW="${2:-}"; shift 2 ;;
      --help|-h)  usage ;;
      *) die "parse_args" "unknown argument: $1" ;;
    esac
  done
  require_jq_16
  [[ -n "$DIR" ]] || die "parse_args" "--dir must not be empty"
  [[ -z "$NOW" || "$NOW" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || die "parse_args" "--now must be an ISO 8601 UTC time such as 2026-12-11T09:00:00Z (got $NOW)"
  [[ -z "$PAGES" || -f "$PAGES" ]] || die "parse_args" "pages file not found: $PAGES"
  [[ -z "$FLAGS" || -f "$FLAGS" ]] || die "parse_args" "flags file not found: $FLAGS"
}

# read_page_url <file>: the URL on the file's first line, "" when the file is
# missing or empty (before the first publish). Anything else is an error.
read_page_url() {
  [[ -f "$1" ]] || return 0
  local url
  url=$(head -n 1 "$1" | tr -d '[:space:]')
  [[ -z "$url" || "$url" =~ ^https?://[^[:space:]]+$ ]] || die "build" "the page URL file holds no http(s) URL on its first line: $1"
  printf '%s' "$url"
}

# Checks the `crow page list` output and turns it into the page's data:
# only the fields the page shows, ordered most waiting first (pages with no
# count last), then newest run first. jq's sort_by is stable.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
ROOM='
def str: if type == "string" then . else null end;
def count: if type == "number" and . >= 0 then floor else null end;
def url: if type == "string" and test("^https?://[^[:space:]]+$") then . else null end;
if type != "object" or (.pages | type) != "array" then
  error("not `crow page list` output: no pages array")
else . end
| [ .pages[]
    | select(type == "object")
    | { url: (.url | url),
        surface: (.surface | str),
        title: (.title | str),
        last_run: (.last_run | str),
        run_id: (.run_id | str),
        run_at: (.run_at | str),
        item_count: (.item_count | count),
        waiting: (.waiting | count),
        decisions_at: (.decisions_at | str),
        session_name: (.session_name | str),
        problem: (.problem | str | if . == null then null else gsub("/[^[:space:]]+"; "…") end) }
    | select(.url != null) ] as $pages
| ($pages | sort_by(.last_run // "") | reverse
    | sort_by(if .waiting == null then 1 else 0 - .waiting end)) as $sorted
| { generated_at: $now, page_url: (if $url == "" then null else $url end), pages: $sorted, flags: $flags }
'

# The trial flags (#1810), from `crow flag list` output: how many are
# registered, the ones waiting on a person (past expiry with no verdict, or
# within 2 days of it) with only the fields the page shows, needs a verdict
# first and then soonest to expire, and each verdict (current trial or
# earlier_verdicts) that the Corveil record step would record now, as
# <key>:<started_at>: no mark in $rec (its mark file), a mark for another
# verdict or with no id, or links still pending within 7 days of the mark's
# since (else recorded_at), as `record.sh flags-plan` decides at $now.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
FLAGS_ROOM='
def str: if type == "string" then . else null end;
def count: if type == "number" and . >= 0 then floor else null end;
def url: if type == "string" and test("^https?://[^[:space:]]+$") then . else null end;
def waiting_flag: .waiting == true or .state == "needs_verdict" or (.state == "on" and .expiring_soon == true);
# Seconds since 1970 for an ISO 8601 UTC time, else null: the same parser as
# record.sh, with no fromdateiso8601 (jq 1.6 reads that through local time).
def civil_days($y; $m; $d):
  (if $m <= 2 then $y - 1 else $y end) as $yy
  | ((if $yy >= 0 then $yy else $yy - 399 end) / 400 | floor) as $era
  | ($yy - $era * 400) as $yoe
  | (((153 * (if $m > 2 then $m - 3 else $m + 9 end) + 2) / 5 | floor) + $d - 1) as $doy
  | ($yoe * 365 + ($yoe / 4 | floor) - ($yoe / 100 | floor) + $doy) as $doe
  | $era * 146097 + $doe - 719468;
def epoch:
  if type != "string" then null
  else ([capture("^(?<y>[0-9]{4})-(?<mo>[0-9]{2})-(?<d>[0-9]{2})T(?<h>[0-9]{2}):(?<mi>[0-9]{2})(?::(?<s>[0-9]{2})(?:\\.[0-9]+)?)?Z$")] | .[0]) as $c
    | if $c == null then null
      else ($c.y | tonumber) as $y | ($c.mo | tonumber) as $m | ($c.d | tonumber) as $d
        | ($c.h | tonumber) as $h | ($c.mi | tonumber) as $mi | (($c.s // "0") | tonumber) as $s
        | if $m < 1 or $m > 12 or $d < 1 or $d > 31 or $h > 23 or $mi > 59 or $s > 60 then null
          else civil_days($y; $m; $d) * 86400 + $h * 3600 + $mi * 60 + $s end
      end
  end;
# A mark whose links are still pending, inside the 7 days from its since (else
# recorded_at) that record.sh flags-plan retries them for. The `as $s` sits in
# its own parentheses: jq versions bind `A and B as $s | C` in different
# ways (the jq on the Ubuntu 26.04 CI image reads it as `(A and B) as $s`).
# No apostrophes in these comments: the program is one single-quoted string.
def pending_retry($t):
  ((.pending | type) == "array" and (.pending | length) > 0)
  and ( ((.since | epoch) // (.recorded_at | epoch)) as $s
        | ($s != null and $t != null and $s <= $t and $s + 7 * 86400 > $t) );
($now | epoch) as $t
| [ .flags[] | select(type == "object" and (.key | type) == "string") ] as $all
| [ $all[] | select(waiting_flag)
    | { key, summary: (.summary | str), owner: (.owner | str), metric: (.metric | str),
        state: (.state | str), started_at: (.started_at | str), expires_at: (.expires_at | str),
        days_left: (.days_left | count), verdict: (.verdict | str), issue_url: (.issue_url | url) } ]
  | sort_by((if .state == "needs_verdict" then 0 else 1 end), (.expires_at // "")) as $shown
| ( [ $all[] | . as $f
    # Each verdict: the current trial and every earlier one that a new trial
    # or `crow flag off` replaced, which the Corveil record step records too.
    | ($f, ($f.earlier_verdicts | if type == "array" then .[] else empty end))
    | select(type == "object" and (.verdict == "keep" or .verdict == "kill") and (.started_at | type) == "string")
    | . as $v
    | ($rec["\($f.key):\($v.started_at)"] // null) as $m
    | select(($m | type) != "object" or $m.verdict != $v.verdict or $m.verdict_at != $v.verdict_at
             or ($m.id | type) != "string" or $m.id == "" or ($m | pending_retry($t)))
    | "\($f.key):\($v.started_at)" ] | unique ) as $to_record
| { count: ($all | length), shown: $shown, to_record: $to_record }
'

cmd_build() {
  [[ -f "$TEMPLATE" ]] || die "build" "page template not found: $TEMPLATE"
  local n
  n=$(grep -cxF -- "__CONTROL_ROOM_DATA__" "$TEMPLATE")
  [[ "$n" == "1" ]] || die "build" "template must have exactly one line \"__CONTROL_ROOM_DATA__\" (found $n): $TEMPLATE"

  mkdir -p "$DIR" || die "build" "cannot create $DIR"
  DIR=$(cd "$DIR" && pwd) || die "build" "cannot read $DIR"

  local listing tmp
  if [[ -n "$PAGES" ]]; then
    listing=$(cat "$PAGES") || die "build" "cannot read $PAGES"
  else
    command -v "$CROW_BIN" >/dev/null 2>&1 || die "pages" "the crow CLI is not on PATH ($CROW_BIN)"
    listing=$("$CROW_BIN" page list 2>&1) \
      || die "pages" "crow page list failed (is crowd running?): $(printf '%s' "$listing" | head -c 400)"
    tmp=$(mktemp "$DIR/.pages.XXXXXX") || die "build" "cannot write to $DIR"
    printf '%s\n' "$listing" > "$tmp" && mv -f "$tmp" "$DIR/pages.json" \
      || { rm -f "$tmp"; die "build" "could not save the pages to $DIR/pages.json"; }
  fi

  # The trial flags. A failed read (an older crowd has no `crow flag`) or
  # output that isn't `crow flag list` never fails the build.
  local flags_listing="" flags_problem="" flags_room recorded
  if [[ -n "$FLAGS" ]]; then
    flags_listing=$(cat "$FLAGS") || die "build" "cannot read $FLAGS"
  elif [[ -z "$PAGES" ]]; then
    if ! flags_listing=$("$CROW_BIN" flag list 2>&1); then
      flags_problem="crow flag list failed, so no trial flags are shown (an older crowd has no crow flag): $(printf '%s' "$flags_listing" | tr '\n' ' ' | head -c 300)"
      flags_listing=""
    fi
  fi
  if [[ -n "$flags_listing" ]] && ! jq -e 'type == "object" and (.flags | type) == "array"' >/dev/null 2>&1 <<<"$flags_listing"; then
    flags_problem="not crow flag list output (no flags array), so no trial flags are shown"
    flags_listing=""
  fi
  if [[ -z "$FLAGS" && -z "$PAGES" ]]; then
    # Saved only when it was read, so a later step never acts on a stale list.
    if [[ -n "$flags_listing" ]]; then
      tmp=$(mktemp "$DIR/.flags.XXXXXX") || die "build" "cannot write to $DIR"
      printf '%s\n' "$flags_listing" > "$tmp" && mv -f "$tmp" "$DIR/flags.json" \
        || { rm -f "$tmp"; die "build" "could not save the flags to $DIR/flags.json"; }
    else
      rm -f "$DIR/flags.json"
    fi
  fi
  # A missing or unreadable mark file means no verdict is recorded yet.
  recorded=$(jq -c 'if type == "object" then . else {} end' "$RECORDED" 2>/dev/null) || recorded='{}'
  [[ -n "$recorded" ]] || recorded='{}'
  local page_url now room
  now="${NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  if [[ -n "$flags_listing" ]]; then
    flags_room=$(jq -c --argjson rec "$recorded" --arg now "$now" "$FLAGS_ROOM" <<<"$flags_listing" 2>&1) || {
      flags_problem="could not read the trial flags: ${flags_room#jq: error*: }"
      flags_room='{"count":0,"shown":[],"to_record":[]}'
    }
  else
    flags_room='{"count":0,"shown":[],"to_record":[]}'
  fi

  page_url=$(read_page_url "$DIR/artifact-url") || { printf '%s\n' "$page_url"; exit 2; }
  room=$(jq -c --arg now "$now" --arg url "$page_url" --argjson flags "$(jq -c .shown <<<"$flags_room")" "$ROOM" <<<"$listing" 2>&1) || {
    jq -cn --arg msg "${room#jq: error*: }" '{status:"error", step:"pages", errors:[$msg]}'
    exit 1
  }

  # `<` is escaped inside the JSON so no page text can close the data
  # <script> block; JSON.parse turns < back into `<`.
  local data
  data=$(sed 's/</\\u003c/g' <<<"$room") || die "build" "could not serialize the pages"

  tmp=$(mktemp "$DIR/.control-room.XXXXXX") || die "build" "cannot write to $DIR"
  {
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        "__CONTROL_ROOM_DATA__") printf '%s\n' "$data" ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$TEMPLATE"
  } > "$tmp" || { rm -f "$tmp"; die "build" "could not write the page"; }
  mv -f "$tmp" "$DIR/page.html" || { rm -f "$tmp"; die "build" "could not move the page into place at $DIR/page.html"; }

  # The problems in full, paths and all, for the operator's report: the page
  # only shows them with the paths cut.
  local problems
  problems=$(jq -c '[.pages[] | select(type == "object" and (.problem | type) == "string")
                     | {url, surface, title, problem}]' <<<"$listing") || problems='[]'

  jq -c --arg out "$DIR/page.html" --argjson bytes "$(wc -c < "$DIR/page.html" | tr -d ' ')" \
    --argjson problems "$problems" --argjson fr "$flags_room" \
    --arg flags_problem "$flags_problem" '
    {status: "ok", out: $out, bytes: $bytes, page_url,
     pages: (.pages | length),
     waiting: (([.pages[] | .waiting // 0] | add // 0) + (.flags | length)),
     pages_waiting: ([.pages[] | select((.waiting // 0) > 0)] | length),
     not_counted: ([.pages[] | select(.waiting == null)] | length),
     problems: $problems,
     flags: $fr.count,
     flags_waiting: (.flags | length),
     waiting_flags: [.flags[] | {key, state, days_left, expires_at, owner}],
     flags_to_record: ($fr.to_record | length),
     flags_problem: (if $flags_problem == "" then null else $flags_problem end)}' <<<"$room"
}

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
  build) parse_args "$@"; cmd_build ;;
  --help|-h|"") usage ;;
  *) die "parse_args" "unknown subcommand: $sub (expected build)" ;;
esac
