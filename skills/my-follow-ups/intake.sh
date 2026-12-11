#!/usr/bin/env bash
# my-follow-ups intake helper (#1711) — the deterministic half of
# `/my-follow-ups page` and `/my-follow-ups page check`. The LLM half
# (a recommendation per follow-up, publishing the page, acting on the
# decisions) lives in SKILL.md.
#
#   collect  --config F --out F --me NAME --org ORG [--decisions PATH] [--seen PATH] [--now T]
#                 read every FollowUp from Corveil (each page, --no-capture), keep mine:
#                 open ones from the last `days` days, ones this page decided in that
#                 window, and any still waiting on Claude; then read their meetings.
#                 NAME and ORG are who the corveil CLI is signed in as: collect
#                 refuses (exit 1, step `identity`) when they aren't the config's,
#                 and (step `config`) when the config has no `me` or no `org`
#   build    --followups F --out F [--recs F] [--config F] [--template F] [--items-out F] [--url-file F] [--now T]
#                 validate, then write the page and its published items
#   readback --config F --me NAME --org ORG --items F --decisions PATH [--seen PATH]
#                 join the `decisions` docs to the published items (items.json),
#                 after the same owner check as collect: Claude acts on what it lists
#   state    pull|push --page-dir DIR --state-dir DIR
#                 a shared Crow job's run: copy config.json, artifact-url, recs.json and
#                 published/items.json from or to $CROW_JOB_STATE_DIR
#
# Each subcommand prints one JSON object. Exit 0 on success, 1 when the input
# fails validation (or Corveil has no FollowUps), 2 on a usage or environment
# error. Invalid decision docs never fail readback: viewers wrote them, so they
# are reported, not trusted.
#
# FollowUp and meeting text (titles, quotes, series names) is what anyone in a
# meeting said. It only ever passes through jq into JSON and the page's data
# block; nothing here puts it on a command line.
#
# collect runs $CORVEIL_BIN (default `corveil`) with --no-capture and
# CORVEIL_NO_CAPTURE=1, so the reads are never recorded as an AI chat.
# --decisions takes the directory `ArtifactData list` wrote with out_dir
# (<out_dir>/decisions/<doc_id>.json), or one JSON file: an array of docs, an
# {id: doc} map, or the inline list output (one {id, data, version} per line).
# --seen takes the page's `seen` collection the same ways (<out_dir>/seen/).
# Each `seen` doc is {at}, written only by Claude with a result: the `at` of
# the decision it acted on. A missing --seen reads as no docs.
# Requires jq 1.6 or newer.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG=""
OUT=""
FOLLOWUPS=""
RECS=""
ITEMS=""
TEMPLATE="$SCRIPT_DIR/page.html"
DECISIONS=""
SEEN=""
ITEMS_OUT=""
URL_FILE=""
NOW=""
PAGE_DIR=""
STATE_DIR=""
WHO_ME=""
WHO_ORG=""
CORVEIL_BIN="${CORVEIL_BIN:-corveil}"

die() { # die <step> <message>
  jq -cn --arg step "$1" --arg msg "$2" '{status:"error", step:$step, message:$msg}'
  exit 2
}

usage() {
  sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 2
}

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
      --config)    CONFIG="${2:-}"; shift 2 ;;
      --out)       OUT="${2:-}"; shift 2 ;;
      --followups) FOLLOWUPS="${2:-}"; shift 2 ;;
      --recs)      RECS="${2:-}"; shift 2 ;;
      --items)     ITEMS="${2:-}"; shift 2 ;;
      --template)  TEMPLATE="${2:-}"; shift 2 ;;
      --decisions) DECISIONS="${2:-}"; shift 2 ;;
      --seen)      SEEN="${2:-}"; shift 2 ;;
      --items-out) ITEMS_OUT="${2:-}"; shift 2 ;;
      --url-file)  URL_FILE="${2:-}"; shift 2 ;;
      --now)       NOW="${2:-}"; shift 2 ;;
      --page-dir)  PAGE_DIR="${2:-}"; shift 2 ;;
      --state-dir) STATE_DIR="${2:-}"; shift 2 ;;
      --me)        WHO_ME="${2:-}"; shift 2 ;;
      --org)       WHO_ORG="${2:-}"; shift 2 ;;
      --help|-h)   usage ;;
      *) die "parse_args" "unknown argument: $1" ;;
    esac
  done
  require_jq_16
  [[ -z "$NOW" || "$NOW" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || die "parse_args" "--now must be an ISO 8601 UTC time such as 2026-12-11T08:00:00Z (got $NOW)"
  NOW="${NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
}

need_json() { # need_json <flag> <path>
  [[ -n "$2" ]] || die "parse_args" "$1 is required"
  [[ -f "$2" ]] || die "parse_args" "file not found: $2"
  jq empty "$2" 2>/dev/null || die "parse_args" "not valid JSON: $2"
}

# Shared by collect, build and readback. A decision doc's state follows
# docs/decision-pages.md, with this surface's rule for `result`: Claude starts
# every result with the label of the choice it acted on (`File:`, `Triage:`,
# `Commitment:`, `Drop:`), or `Note:` for a note with no choice. A final result
# written for a different choice than the card's status now is a re-decision,
# so the card goes back on Claude's list. With every final result Claude also
# writes the card's doc in the `seen` collection: {at}, the `at` of the decision
# it acted on. The page writes `at` on every change, so a card whose `at` is no
# longer its seen `at` was changed after Claude acted (a new note, or a choice
# picked again) and goes back on the list too (`reopened`). The decision doc
# itself keeps the contract's shape.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
DEFS='
def CHOICES: ["file","triage","commitment","drop"];
def member($xs): . as $v | $xs | map(. == $v) | any;
def text: if type == "string" and length > 0 then . else null end;
def trimmed: if type == "string" then gsub("^\\s+|\\s+$"; "") else "" end;
def norm: tostring | ascii_downcase | gsub("^\\s+|\\s+$"; "");
def is_uuid: type == "string" and test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$");
def is_url: type == "string" and test("^https?://[^[:space:]]+$");
def body: if type == "object" and (.data | type) == "object" then .data else . end;
def version: if type == "object" and (.version | type) == "number" then .version else null end;
def result_choice:
  if startswith("File:") then "file"
  elif startswith("Triage:") then "triage"
  elif startswith("Commitment:") then "commitment"
  elif startswith("Drop:") then "drop"
  elif startswith("Note:") then ""
  else null end;
def clean_doc:
  { status: (if (.status | type) == "string" and (.status | member(CHOICES)) then .status else null end),
    note: (if (.note | type) == "string" then .note else "" end),
    by: (if (.by | type) == "string" then .by else null end),
    at: (if (.at | type) == "string" then .at else null end),
    ticket: (if (.ticket | is_url) then .ticket else null end),
    result: (if (.result | type) == "string" then .result else "" end) };
# Input: the `seen` docs, [{id, raw}]. Output: {<id>: {at, version}}.
def seen_map:
  [ .[] | select(.id != null) | (.raw | body) as $b
    | {key: .id, value: {at: (if ($b | type) == "object" and ($b.at | type) == "string" then $b.at else null end),
                         version: (.raw | version)}} ] | from_entries;
# Input: a clean doc. A final result written for a different choice than the
# one the card holds now.
def redecided:
  (.result | trimmed) as $r
  | $r != "" and ($r | startswith("Pending:") | not)
    and (($r | result_choice) as $c | $c != null and .status != null and .status != $c);
# Input: a clean doc plus `seen`, the seen `at` of the card. A final result for the
# decision the card still holds, but the card changed after Claude acted on it:
# its `at` is not the seen one. A card with no choice and no note asks nothing.
def reopened:
  (.result | trimmed) as $r
  | $r != "" and ($r | startswith("Pending:") | not) and (redecided | not)
    and (.seen | type) == "string" and .at != .seen
    and (.status != null or (.note | trimmed) != "");
# Input: a clean doc. "you": waiting on a person. "claude": waiting on Claude.
# "done": Claude wrote a final result for the decision it holds now.
def doc_state:
  (.result | trimmed) as $r
  | if ($r | startswith("Pending:")) then "claude"
    elif $r != "" then (if redecided or reopened then "claude" else "done" end)
    elif .status != null or (.note | trimmed) != "" then "claude"
    else "you" end;
'

# load_docs <path>: a collection's docs as [{id, raw}], from a directory of
# <id>.json files or from one JSON file (array of docs, an {id: doc} map, or
# JSON Lines). A file that isn't exactly one JSON value (empty, two docs, not
# JSON) is an unreadable doc, reported by readback.
load_docs() {
  local path="$1"
  if [[ -d "$path" ]]; then
    local f id first=1
    printf '['
    for f in "$path"/*.json; do
      [[ -e "$f" ]] || continue
      id=$(basename "$f" .json)
      [[ $first -eq 1 ]] || printf ','
      first=0
      jq -cs --arg id "$id" 'if length == 1 then {id: $id, raw: .[0]} else error("not one doc") end' "$f" 2>/dev/null \
        || jq -cn --arg id "$id" '{id: $id, raw: null, unreadable: true}'
    done
    printf ']'
  elif [[ -f "$path" ]]; then
    jq -cs '
      def doc: if type == "object" then {id: ((.id // .doc_id // .docId) | if type == "string" then . else null end), raw: .}
               else {id: null, raw: .} end;
      if length == 1 and (.[0] | type) == "array" then .[0] | map(doc)
      elif length == 1 and (.[0] | type) == "object" and ((.[0] | has("id") and has("data")) | not) then
        .[0] | to_entries | map({id: .key, raw: .value})
      else map(doc) end' "$path" 2>/dev/null \
      || die "decisions" "not JSON (an array, an {id: doc} map, or one doc per line): $path"
  else
    die "parse_args" "not found: $path"
  fi
}

# docs_to <path> <file> <step>: writes a collection's docs to <file> as one
# JSON array. jq reads them from there with --slurpfile: `decisions` keeps
# every doc a viewer ever wrote, so it can outgrow a command line (ARG_MAX).
docs_to() {
  ( load_docs "$1" ) > "$2" || { cat "$2"; exit 2; }
  jq -e 'type == "array"' "$2" >/dev/null 2>&1 || die "$3" "could not read the docs in $1"
}
# seen_to <file> <step>: the `seen` docs, or none when --seen is unset or isn't
# there yet (no result written so far).
seen_to() {
  if [[ -z "$SEEN" || ! -e "$SEEN" ]]; then printf '[]\n' > "$1"; return 0; fi
  docs_to "$SEEN" "$1" "$2"
}

# The config: whose follow-ups, which repo File files into, how many days
# the page covers, and its title. Printed with the defaults filled in.
# shellcheck disable=SC2016
CONFIG_CHECK='
def nonempty: type == "string" and length > 0;
if type != "object" then {errors: ["config must be a JSON object"]}
else
  { errors: (
      (if (.me // null) == null or (.me | nonempty) then [] else ["me must be your canonical Person name"] end)
      + (if (.org // null) == null or (.org | type) == "string" then [] else ["org must be a string"] end)
      + (if (.repo // null) == null or ((.repo | type) == "string" and (.repo | test("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$"))) then []
         else ["repo must be owner/repo: letters, digits, . _ - and exactly one /"] end)
      + (if (.days // null) == null or ((.days | type) == "number" and .days == (.days | floor) and .days >= 1 and .days <= 90) then []
         else ["days must be a whole number from 1 to 90"] end)
      + (if (.title // null) == null or ((.title | nonempty) and (.title | length) <= 80) then []
         else ["title must be 1-80 characters"] end) ),
    config: {me: (.me // null), org: (.org // null), repo: (.repo // null), days: (.days // 7),
             title: (.title // "Follow-up intake")} }
end
'

read_config() { # read_config <path> → prints the filled-in config, or exits 1
  local r
  r=$(jq -c "$CONFIG_CHECK" "$1" 2>&1) || die "config" "could not read the config: $r"
  if [[ "$(jq -r '.errors | length' <<<"$r")" != "0" ]]; then
    jq -c '{status:"error", step:"config", errors}' <<<"$r"
    exit 1
  fi
  jq -c .config <<<"$r"
}

# require_owner <config>: the page is one person's, in one org. --me and --org
# are who the corveil CLI is signed in as this run (SKILL.md step 1). A config
# with no `me` or no `org`, or one that names someone else, stops the run
# before collect reads Corveil and before readback hands Claude anything to act
# on: otherwise one person's (or one org's) follow-ups land on another's page.
require_owner() {
  local cfg="$1" missing who
  missing=$(jq -c '[ (if (.me // "") == "" then "me is required: your canonical Person name in Corveil" else empty end),
                     (if (.org // "") == "" then "org is required: the Corveil org this page belongs to (org_name from corveil whoami)" else empty end) ]' <<<"$cfg")
  if [[ "$missing" != "[]" ]]; then
    jq -cn --argjson errors "$missing" '{status: "error", step: "config", errors: $errors}'
    exit 1
  fi
  [[ -n "$WHO_ME" && -n "$WHO_ORG" ]] \
    || die "parse_args" "--me and --org are required: the canonical Person name and org that corveil is signed in as"
  who=$(jq -cn --argjson cfg "$cfg" --arg me "$WHO_ME" --arg org "$WHO_ORG" '
    def norm: ascii_downcase | gsub("^\\s+|\\s+$"; "");
    [ (if ($cfg.me | norm) != ($me | norm) then "me" else empty end),
      (if ($cfg.org | norm) != ($org | norm) then "org" else empty end) ]')
  if [[ "$who" != "[]" ]]; then
    jq -cn --argjson cfg "$cfg" --arg me "$WHO_ME" --arg org "$WHO_ORG" --argjson differs "$who" '
      {status: "error", step: "identity", differs: $differs,
       page: {me: $cfg.me, org: $cfg.org}, signed_in: {me: $me, org: $org},
       message: "This page is \($cfg.me) in \($cfg.org), but corveil is signed in as \($me) in \($org). It belongs to someone else: nothing was read or acted on."}'
    exit 1
  fi
}

# ─── collect ─────────────────────────────────────────────────────────────────

# Input: $pages (every `corveil entities` page), $docs (decision docs).
# Keeps my FollowUps that are open and from the window, decided on this page
# in the window (open or done, so the card shows what Claude did), or still
# waiting on Claude (any age). Counts the open ones it leaves off.
# shellcheck disable=SC2016
COLLECT="$DEFS"'
($cfg | .me | norm) as $me
| (($now | fromdateiso8601) - ($cfg.days * 86400) | strftime("%Y-%m-%d")) as $since
| ([ $pages[] | (.entities // []) | .[] | select(type == "object") ]) as $all
| ($seen_docs | seen_map) as $seen
| ([ $docs[] | select(.id != null) | (.raw | body) as $b
     | select($b | type == "object") | {key: .id, value: (($b | clean_doc) + {seen: ($seen[.id].at // null)})} ] | from_entries) as $dec
| [ $all[] | select((.properties.assignee // "") | norm == $me) ] as $mine
| [ $mine[] | (.properties // {}) as $p | ($dec[(.id | tostring)] // null) as $d
    | (($p.meeting_date // "") | tostring | .[0:10]) as $md
    | ($md | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) as $dated
    | ($dated and $md >= $since) as $recent
    | ($p.status == "open") as $open
    | ($d != null and (($d | .status != null) or ($d.note | trimmed) != "" or ($d.result | trimmed) != "")) as $decided
    | { e: ., open: $open, dated: $dated, md: $md, ok_id: (.id | is_uuid),
        why: (if ($open and $recent) then "window"
              elif $d != null and ($d | doc_state) == "claude" then "waiting"
              elif $decided and $recent then "decided"
              else null end) } ] as $rows
| [ $rows[] | select(.why != null and .ok_id) | .e as $e | ($e.properties // {}) as $p
    | { id: $e.id,
        title: (($e.canonical_name // "") | tostring | if length > 0 then . else "(untitled follow-up)" end),
        status: ($p.status | text),
        kind: ($p.kind | text),
        quote: ($p.quote | text),
        meeting_date: (if .dated then .md else null end),
        said_at: ($p.said_at | text),
        due: ($p.due | text),
        ticket_url: (if ($p.ticket_url | is_url) then $p.ticket_url else null end),
        assignee: ($p.assignee | text),
        source_meeting_id: (if ($p.source_meeting_id | is_uuid) then $p.source_meeting_id else null end),
        shown_because: .why } ] as $shown
| { me: $cfg.me, org: $cfg.org, days: $cfg.days, since: $since, collected_at: $now,
    total: ($pages[0].total // ($all | length)),
    read: ($all | length),
    counts: {
      mine_open: ([ $rows[] | select(.open) ] | length),
      shown: ($shown | length),
      window: ([ $shown[] | select(.shown_because == "window") ] | length),
      waiting: ([ $shown[] | select(.shown_because == "waiting") ] | length),
      decided: ([ $shown[] | select(.shown_because == "decided") ] | length),
      older: ([ $rows[] | select(.open and .why == null and .dated) ] | length),
      undated: ([ $rows[] | select(.open and .why == null and (.dated | not)) ] | length),
      bad_ids: ([ $rows[] | select(.why != null and (.ok_id | not)) ] | length)
    },
    meeting_ids: ([ $shown[] | .source_meeting_id | select(. != null) ] | unique),
    followups: ($shown | sort_by(.meeting_date // "", .said_at // "") | reverse) }
'

cmd_collect() {
  need_json "--config" "$CONFIG"
  [[ -n "$OUT" ]] || die "parse_args" "--out is required"
  local cfg
  cfg=$(read_config "$CONFIG") || { printf '%s\n' "$cfg"; exit 1; }
  require_owner "$cfg"
  command -v "$CORVEIL_BIN" >/dev/null 2>&1 \
    || die "preflight" "the corveil CLI was not found ($CORVEIL_BIN): the Follow-up Ledger isn't set up here"

  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/my-follow-ups-collect.XXXXXX") || die "collect" "cannot create a temporary folder"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  if [[ -n "$DECISIONS" ]]; then
    docs_to "$DECISIONS" "$tmp/docs.json" "decisions"
  else
    printf '[]\n' > "$tmp/docs.json"
  fi
  seen_to "$tmp/seen.json" "decisions"

  # Every page: 1000 is the server's maximum page size, and a larger --limit
  # silently returns 20 rows (corveil/corveil#5265).
  local offset=0 n total out pages=0
  while :; do
    out=$(CORVEIL_NO_CAPTURE=1 "$CORVEIL_BIN" entities --type FollowUp --limit 1000 --offset "$offset" --no-capture 2>&1 </dev/null) \
      || die "collect" "corveil entities --type FollowUp failed: $(head -c 300 <<<"$out")"
    jq -e '(.entities | type) == "array"' <<<"$out" >/dev/null 2>&1 \
      || die "collect" "corveil entities did not return {total, entities}: $(head -c 300 <<<"$out")"
    printf '%s\n' "$out" > "$tmp/page-$pages.json"
    pages=$((pages + 1))
    n=$(jq '.entities | length' <<<"$out")
    total=$(jq '.total // 0' <<<"$out")
    offset=$((offset + n))
    if (( n == 0 || offset >= total )); then break; fi
    (( pages < 100 )) || die "collect" "stopped after 100 pages of FollowUps"
  done
  if [[ "$(jq -s '[.[] | .entities | length] | add' "$tmp"/page-*.json)" == "0" ]]; then
    jq -cn '{status:"error", step:"ledger",
      message:"Corveil has no FollowUp entities in this org: the Follow-up Ledger isn'"'"'t set up for it."}'
    exit 1
  fi

  # One JSON document per page file, in page order, so $pages[0] is the first.
  local i
  : > "$tmp/pages.json"
  for (( i = 0; i < pages; i++ )); do cat "$tmp/page-$i.json" >> "$tmp/pages.json"; done
  local base
  base=$(jq -cn --argjson cfg "$cfg" --arg now "$NOW" --slurpfile docs "$tmp/docs.json" --slurpfile seen_docs "$tmp/seen.json" \
    --slurpfile pages "$tmp/pages.json" '$docs[0] as $docs | $seen_docs[0] as $seen_docs | '"$COLLECT" 2>&1) \
    || die "collect" "could not filter the FollowUps: $base"

  # Each meeting once, by its UUID (checked in the filter above). A meeting
  # that can't be read leaves its cards without a meeting name.
  local mid unread=0
  printf '{}' > "$tmp/meetings.json"
  while IFS= read -r mid; do
    [[ "$mid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || continue
    if CORVEIL_NO_CAPTURE=1 "$CORVEIL_BIN" entity "$mid" --no-capture > "$tmp/meeting.json" 2>/dev/null </dev/null \
       && jq -e 'type == "object"' "$tmp/meeting.json" >/dev/null 2>&1; then
      jq -c --arg id "$mid" --slurpfile m "$tmp/meeting.json" '
        def text: if type == "string" and length > 0 then .[0:200] else null end;
        $m[0] as $m
        | . + {($id): {id: $id, name: ($m.canonical_name | text), series: ($m.properties.series | text),
                       start: (($m.properties.start_time // $m.properties.meeting_date) | text)}}' \
        "$tmp/meetings.json" > "$tmp/m.json" && mv -f "$tmp/m.json" "$tmp/meetings.json"
    else
      unread=$((unread + 1))
    fi
  done < <(jq -r '.meeting_ids[]' <<<"$base")

  local result
  result=$(jq -c --slurpfile m "$tmp/meetings.json" --argjson unread "$unread" '
    .followups |= map(. + {meeting: (if .source_meeting_id then ($m[0][.source_meeting_id] // null) else null end)})
    | .meetings_unread = $unread | del(.meeting_ids)' <<<"$base") || die "collect" "could not attach the meetings"

  mkdir -p "$(dirname "$OUT")" || die "collect" "cannot create $(dirname "$OUT")"
  local t
  t=$(mktemp "$(dirname "$OUT")/.followups.XXXXXX") || die "collect" "cannot write beside $OUT"
  if ! { printf '%s\n' "$result" > "$t" && mv -f "$t" "$OUT"; }; then
    rm -f "$t"; die "collect" "could not write $OUT"
  fi
  jq -c --arg out "$OUT" '{status:"ok", out:$out, me, days, since, total, read} + .counts + {meetings_unread}' <<<"$result"
}

# ─── build ───────────────────────────────────────────────────────────────────

# shellcheck disable=SC2016
BUILD_CHECK="$DEFS"'
def nonempty: type == "string" and length > 0;
def strf($k): if (.[$k] // null) == null or (.[$k] | type) == "string" then [] else ["\($k) must be a string"] end;
def fu_errors:
  (if (.id | is_uuid) then [] else ["id must be a FollowUp UUID"] end)
  + (if (.title | nonempty) then [] else ["title is required"] end)
  + (. as $x | ["kind","quote","meeting_date","said_at","due","assignee"] | map(. as $k | $x | strf($k)) | add)
  + (if (.ticket_url // null) == null or (.ticket_url | is_url) then [] else ["ticket_url must be an http(s) URL"] end);
def rec_error:
  if (.value | type) != "object" then "rec \(.key): must be {choice, why}"
  elif (.value.choice | type) != "string" or (.value.choice | member(CHOICES) | not) then
    "rec \(.key): choice must be one of \(CHOICES | join(", "))"
  elif (.value.why // null) != null and ((.value.why | type) != "string" or (.value.why | length) > 400) then
    "rec \(.key): why must be a string of at most 400 characters"
  else empty end;
(if ($f | type) == "object" then $f.followups else null end) as $fu
| (if ($fu | type) == "array" then $fu else [] end) as $list
| (if ($rec | type) == "object" then ($rec.recs // {}) else {} end) as $recs
| (if ($recs | type) == "object" then $recs else {} end) as $recobj
| [ $list[] | select(type == "object") | .id | select(type == "string") ] as $ids
| { errors: (
      (if ($fu | type) == "array" then [] else ["followups must be an array (run collect)"] end)
      + [ $list | to_entries[] | .key as $i | .value
          | if type != "object" then "follow-up \($i + 1) must be an object"
            else fu_errors[] | "follow-up \($i + 1): \(.)" end ]
      + [ $ids | group_by(.) | .[] | select(length > 1) | "follow-up \(.[0]) is listed more than once" ]
      + (if ($rec | type) == "object" or $rec == null then [] else ["recs must be a JSON object"] end)
      + (if ($rec | type) == "object" and (($rec.lede // null) != null) and (($rec.lede | type) != "string" or ($rec.lede | length) > 600)
         then ["recs lede must be a string of at most 600 characters"] else [] end)
      + (if ($recs | type) != "object" then ["recs.recs must be an object keyed by FollowUp id"]
         else [ $recs | to_entries[] | rec_error ] end) ),
    warnings: (
      ([ $ids[] | select($recobj[.] == null) ] | length) as $n
      | ([ $recobj | keys[] | select(member($ids) | not) ] | length) as $u
      | (if $n > 0 then ["\($n) follow-up(s) have no recommendation; their cards show none"] else [] end)
        + (if $u > 0 then ["\($u) recommendation(s) are for follow-ups not on this page; ignored"] else [] end) ) }
'

# The page's own data and the published items (docs/decision-pages.md), from
# one input. Cards are grouped by meeting, newest meeting first, and run in
# the order things were said within it.
# shellcheck disable=SC2016
BUILD_DATA="$DEFS"'
def LABEL: {file: "File", triage: "Triage", commitment: "Commitment", drop: "Drop"};
def short_title: sub(" \\([0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9:]{5,8}\\)$"; "");
def hhmm: if type == "string" and test("^[0-9]{2}:[0-9]{2}") then .[0:5] else null end;
def start_hhmm: if type == "string" and test("T[0-9]{2}:[0-9]{2}") then (capture("T(?<t>[0-9]{2}:[0-9]{2})").t) else null end;
($rec // {}) as $r
| ($r.recs // {}) as $recs
| ($cfg.repo // null) as $repo
| [ {value: "file", label: "File",
     hint: (if $repo then "files the quote as an issue in \($repo), then checks it off" else "files the quote as an issue (Claude asks which repo), then checks it off" end)},
    {value: "triage", label: "Triage", hint: "diagnoses it with /crow-diagnose first, and asks you before anything is filed"},
    {value: "commitment", label: "Commitment", hint: "yours to keep, not a ticket: checks it off"},
    {value: "drop", label: "Drop", hint: "not needed: checks it off without a ticket"} ] as $choices
| [ $f.followups[]
    | . as $x
    | ($x.meeting // {}) as $m
    | (if $x.source_meeting_id then "m-\($x.source_meeting_id)" elif $x.meeting_date then "d-\($x.meeting_date)" else "undated" end) as $gid
    | ($m.series // $m.name // (if $x.meeting_date then "Meeting" else "No meeting date" end)) as $gtitle
    | ([ $x.meeting_date, (($m.start | start_hhmm) // null | if . then "\(.) UTC" else null end) ] | map(select(. != null)) | join(" · ")) as $gsub
    | ($recs[$x.id] // null) as $rc
    | { id: $x.id, title: ($x.title | short_title), kind: $x.kind, quote: $x.quote,
        meeting_date: $x.meeting_date, said_at: $x.said_at, due: $x.due,
        owner: $x.assignee, ticket_url: $x.ticket_url, status: $x.status,
        group: $gid, gtitle: $gtitle, gsub: $gsub, gsort: "\($x.meeting_date // "")|\($m.start // "")",
        rec: (if $rc then {choice: $rc.choice, why: ($rc.why | text)} else null end) } ] as $cards
| ($cards | group_by(.group) | map({id: .[0].group, title: .[0].gtitle, sub: .[0].gsub, sort: .[0].gsort})
   | sort_by(.sort) | reverse) as $groups
| [ $groups[] as $g | $cards | map(select(.group == $g.id)) | sort_by(.said_at // "") | .[] ] as $ordered
| { page: {
      title: $cfg.title,
      context: ([ "Corveil Follow-up Ledger", $f.me, $f.org, "last \($f.days) days" ] | map(select(type == "string" and length > 0)) | join(" · ")),
      lede: ($r.lede | text),
      me: $f.me, repo: $repo, days: $f.days, since: $f.since, generated_at: $now,
      older: ($f.counts.older // 0), undated: ($f.counts.undated // 0),
      choices: $choices,
      groups: [ $groups[] | {id, title, sub} ],
      items: [ $ordered[] | del(.gtitle, .gsub, .gsort) ] },
    envelope: {
      contract: "decision-page/1",
      surface: "my-follow-ups",
      title: $cfg.title,
      run_id: ($now | .[0:10]),
      run_at: $now,
      page_url: (if $url == "" then null else $url end),
      items: [ $ordered[]
        | { id, title,
            summary: .quote,
            recommend: (if .rec then {choice: .rec.choice, text: LABEL[.rec.choice], why: .rec.why} else null end),
            risk: null,
            choices: $choices,
            evidence: ([ (if .owner then "Owner: \(.owner)." else null end),
                         (if .meeting_date then "Said \(if .said_at then "at \(.said_at | hhmm // .) UTC " else "" end)on \(.meeting_date)\(if .gtitle != "Meeting" and .gtitle != "No meeting date" then " in \(.gtitle)" else "" end)." else null end),
                         (if .kind then "Kind: \(.kind)." else null end),
                         (if .due then "Due: \(.due)." else null end),
                         (if .status == "done" then "Checked off in Corveil." else null end) ] | map(select(. != null))),
            url: .ticket_url,
            group: (if .gsub != "" then "\(.gtitle) · \(.gsub)" else .gtitle end) } ] } }
'

abs_path() {
  local d
  d=$(cd "$(dirname "$1")" 2>/dev/null && pwd) || { printf '%s' "$1"; return; }
  printf '%s/%s' "$d" "$(basename "$1")"
}

read_page_url() {
  [[ -f "$1" ]] || return 0
  local url
  url=$(head -n 1 "$1" | tr -d '[:space:]')
  [[ -z "$url" || "$url" =~ ^https?://[^[:space:]]+$ ]] || die "build" "the page URL file holds no http(s) URL on its first line: $1"
  printf '%s' "$url"
}

cmd_build() {
  need_json "--followups" "$FOLLOWUPS"
  [[ -n "$OUT" ]] || die "parse_args" "--out is required"
  [[ -f "$TEMPLATE" ]] || die "build" "page template not found: $TEMPLATE"
  local n marker
  for marker in "__INTAKE_DATA__" "<title>__INTAKE_TITLE__</title>"; do
    n=$(grep -cxF -- "$marker" "$TEMPLATE")
    [[ "$n" == "1" ]] || die "build" "template must have exactly one line \"$marker\" (found $n): $TEMPLATE"
  done
  local cfg='{"me":null,"org":null,"repo":null,"days":7,"title":"Follow-up intake"}'
  if [[ -n "$CONFIG" ]]; then
    need_json "--config" "$CONFIG"
    cfg=$(read_config "$CONFIG") || { printf '%s\n' "$cfg"; exit 1; }
  fi
  # No recs file reads as null: an empty --slurpfile gives [], and [][0] is null.
  local rec_file=/dev/null
  if [[ -n "$RECS" ]]; then
    need_json "--recs" "$RECS"
    rec_file="$RECS"
  fi

  local check
  check=$(jq -cn --slurpfile f "$FOLLOWUPS" --slurpfile rec "$rec_file" \
    '$f[0] as $f | $rec[0] as $rec | '"$BUILD_CHECK" 2>&1) \
    || die "build" "validation filter failed: $check"
  if [[ "$(jq -r '.errors | length' <<<"$check")" != "0" ]]; then
    jq -c '{status:"error", step:"validate", errors, warnings}' <<<"$check"
    exit 1
  fi

  local out_dir
  out_dir=$(dirname "$OUT")
  mkdir -p "$out_dir" || die "build" "cannot create $out_dir"
  out_dir=$(cd "$out_dir" && pwd) || die "build" "cannot read $out_dir"
  [[ -n "$ITEMS_OUT" ]] || ITEMS_OUT="$out_dir/published/items.json"
  [[ -n "$URL_FILE" ]] || URL_FILE="$out_dir/artifact-url"
  local a
  a=$(abs_path "$ITEMS_OUT")
  if [[ "$a" == "$(abs_path "$FOLLOWUPS")" || "$a" == "$(abs_path "$OUT")" || ( -n "$RECS" && "$a" == "$(abs_path "$RECS")" ) ]]; then
    die "parse_args" "--items-out must not be an input or the page: $ITEMS_OUT"
  fi

  # Everything is computed before anything is written, so a failure leaves
  # the last good page and items in place.
  local page_url built
  page_url=$(read_page_url "$URL_FILE") || { printf '%s\n' "$page_url"; exit 2; }
  built=$(jq -cn --slurpfile f "$FOLLOWUPS" --slurpfile rec "$rec_file" --argjson cfg "$cfg" \
    --arg now "$NOW" --arg url "$page_url" '$f[0] as $f | $rec[0] as $rec | '"$BUILD_DATA" 2>&1) \
    || die "build" "could not build the page data: $built"

  # `<` is escaped inside the JSON so no quote can close the data <script>
  # block; JSON.parse turns < back into `<`.
  local data title
  data=$(jq -c .page <<<"$built" | sed 's/</\\u003c/g') || die "build" "could not serialize the page data"
  title=$(jq -r '.page.title | @html' <<<"$built") || die "build" "could not read the title"

  local tmp
  tmp=$(mktemp "$out_dir/.intake-page.XXXXXX") || die "build" "cannot write to $out_dir"
  {
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        "__INTAKE_DATA__") printf '%s\n' "$data" ;;
        "<title>__INTAKE_TITLE__</title>") printf '<title>%s</title>\n' "$title" ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$TEMPLATE"
  } > "$tmp" || { rm -f "$tmp"; die "build" "could not write the page"; }
  mv -f "$tmp" "$OUT" || { rm -f "$tmp"; die "build" "could not move the page into place at $OUT"; }

  local items_dir
  items_dir=$(dirname "$ITEMS_OUT")
  mkdir -p "$items_dir" || die "build" "cannot create $items_dir"
  tmp=$(mktemp "$items_dir/.intake-items.XXXXXX") || die "build" "cannot write to $items_dir"
  jq .envelope <<<"$built" > "$tmp" || { rm -f "$tmp"; die "build" "could not write the items"; }
  mv -f "$tmp" "$ITEMS_OUT" || { rm -f "$tmp"; die "build" "could not move the items into place at $ITEMS_OUT"; }

  jq -c --arg out "$OUT" --argjson bytes "$(wc -c < "$OUT" | tr -d ' ')" --arg items_out "$ITEMS_OUT" \
    --argjson check "$check" '
    {status:"ok", out:$out, bytes:$bytes, items_out:$items_out, page_url:.envelope.page_url,
     items: (.page.items | length), groups: (.page.groups | length),
     recommended: ([.page.items[] | .rec.choice // empty] | group_by(.) | map({key: .[0], value: length}) | from_entries),
     older: .page.older, undated: .page.undated, warnings: $check.warnings}' <<<"$built"
}

# ─── readback ────────────────────────────────────────────────────────────────

# Input: $env (the published items.json), $docs. Lists what Claude acts on
# next, in the order the skill acts: commitments and drops, notes, files, then
# triage, each in page order. Decisions on follow-ups no longer on the page
# (orphans) are acted on too, but only when their id is a FollowUp UUID. Ones
# that are finished are cards that aged off the page: counted as `earlier`.
# shellcheck disable=SC2016
READBACK="$DEFS"'
def ORDER: {commitment: 0, drop: 1, "": 2, file: 3, triage: 4};
($env.items | map(.id)) as $ids
| ($seen_docs | seen_map) as $seen
| [ $docs[] | select(.id != null) | . as $d | ($d.raw | body) as $b
    | { id: $d.id, version: ($d.raw | version), unreadable: ($d.unreadable // false),
        ok: ($b | type == "object"), raw: (if ($b | type) == "object" then $b else {} end) } ] as $docs_n
| ($docs_n | map(select(.ok))
   | map({key: .id, value: ((.raw | clean_doc) + {version, seen: ($seen[.id].at // null), seen_version: ($seen[.id].version // null)})})
   | from_entries) as $by_id
| [ $docs_n[]
    | (if .unreadable then {id, field: "doc", value: null, problem: "file is not valid JSON"}
       elif (.ok | not) then {id, field: "doc", value: null, problem: "doc is not an object"}
       else empty end),
      (select(.ok) | .raw as $b
       | (select($b.status != null and ($b.status | member(CHOICES) | not))
          | {id, field: "status", value: $b.status, problem: "not file, triage, commitment, drop or null; read as undecided"}),
         (select($b.note != null and ($b.note | type) != "string") | {id, field: "note", value: $b.note, problem: "not a string; ignored"}),
         (select($b.ticket != null and ($b.ticket | is_url | not)) | {id, field: "ticket", value: $b.ticket, problem: "not an http(s) URL; the page shows no link"}),
         (select($b.result != null and ($b.result | type) != "string") | {id, field: "result", value: $b.result, problem: "not a string; ignored"}),
         (select($b.by != null and ($b.by | type) != "string") | {id, field: "by", value: $b.by, problem: "not a user id string; ignored"})),
      (select(.ok and (.id | member($ids) | not) and (.id | is_uuid | not))
       | {id, field: "id", value: .id, problem: "not on the page and not a FollowUp id; never acted on"}) ] as $invalid
| def blank: {status: null, note: "", by: null, at: null, ticket: null, result: "", version: null, seen: null, seen_version: null};
  def row($d): $d + {state: ($d | doc_state), redecided: ($d | redecided), reopened: ($d | reopened),
                     pending: (($d.result | trimmed) | startswith("Pending:"))};
  [ $env.items[] | . as $it | row($by_id[$it.id] // blank)
    | {id: $it.id, title: $it.title, group: $it.group, recommend: ($it.recommend.choice // null), orphan: false} + . ] as $rows
| [ $docs_n[] | select(.ok and (.id | member($ids) | not) and (.id | is_uuid))
    | . as $d | row($by_id[$d.id]) | {id: $d.id, title: null, group: null, recommend: null, orphan: true} + . ] as $orphans
| ([ $rows[], $orphans[] ] | to_entries | map(select(.value.state == "claude"))
   | sort_by([ORDER[.value.status // ""], .key]) | map(.value
       | {id, title, status, note, by, at, ticket, result, version, seen, seen_version, pending, redecided, reopened, orphan})) as $to_act
| {
    status: "ok",
    title: $env.title,
    run_id: $env.run_id,
    page_url: $env.page_url,
    counts: {
      items: ($rows | length),
      file: ($rows | map(select(.status == "file")) | length),
      triage: ($rows | map(select(.status == "triage")) | length),
      commitment: ($rows | map(select(.status == "commitment")) | length),
      drop: ($rows | map(select(.status == "drop")) | length),
      undecided: ($rows | map(select(.status == null)) | length),
      notes: ($rows | map(select((.note | trimmed) != "")) | length),
      waiting_on_you: ($rows | map(select(.state == "you")) | length),
      waiting_on_claude: ($rows | map(select(.state == "claude")) | length),
      done: ($rows | map(select(.state == "done")) | length),
      to_act: ($to_act | length),
      redecided: ($to_act | map(select(.redecided)) | length),
      reopened: ($to_act | map(select(.reopened)) | length),
      pending: ($to_act | map(select(.pending)) | length),
      orphans: ($orphans | map(select(.state == "claude")) | length),
      earlier: ($orphans | map(select(.state != "claude")) | length)
    },
    to_act: $to_act,
    waiting_on_you: [ $rows[] | select(.state == "you") | .id ],
    done: [ $rows[] | select(.state == "done") | {id, status, result, ticket} ],
    notes: [ $rows[] | select((.note | trimmed) != "") | {id, status, note, by} ],
    orphans: [ $orphans[] | select(.state == "claude") | {id, status, note, ticket, result} ],
    invalid: $invalid,
    people: ([ $rows[], $orphans[] | .by | select(. != null) ] | unique),
    items: [ $rows[] | {id, title, group, recommend, status, note, by, at, ticket, result, state, version} ]
  }
'

cmd_readback() {
  need_json "--config" "$CONFIG"
  local cfg
  cfg=$(read_config "$CONFIG") || { printf '%s\n' "$cfg"; exit 1; }
  require_owner "$cfg"
  need_json "--items" "$ITEMS"
  [[ -n "$DECISIONS" ]] || die "parse_args" "--decisions is required"
  jq -e '.contract == "decision-page/1" and .surface == "my-follow-ups" and (.items | type) == "array"' "$ITEMS" >/dev/null 2>&1 \
    || die "readback" "not this page's items: --items must be the published items.json from intake.sh build ($ITEMS)"
  local tmp out
  tmp=$(mktemp "${TMPDIR:-/tmp}/my-follow-ups-docs.XXXXXX") || die "readback" "cannot create a temporary file"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp' '$tmp.seen'" EXIT
  docs_to "$DECISIONS" "$tmp" "readback"
  seen_to "$tmp.seen" "readback"
  out=$(jq -cn --slurpfile env "$ITEMS" --slurpfile docs "$tmp" --slurpfile seen_docs "$tmp.seen" \
    '$env[0] as $env | $docs[0] as $docs | $seen_docs[0] as $seen_docs | '"$READBACK" 2>&1) \
    || die "readback" "readback filter failed: $out"
  printf '%s\n' "$out"
}

# ─── state ───────────────────────────────────────────────────────────────────

# A shared Crow job's run (#1709) gets $CROW_JOB_STATE_DIR. Crow restores it
# before the run's first prompt and saves it once the run ends. These files
# carry the page from run to run, on whichever machine claims it: whose page
# it is and where File files (config.json), the page's URL (artifact-url),
# Claude's recommendations (recs.json), and the cards as last published
# (published/items.json), which a check reads the decisions back against
# before it builds anything. Everything else is rebuilt each run.
STATE_FILES="config.json artifact-url recs.json published/items.json"

cmd_state() {
  local action="$1"
  [[ "$action" == pull || "$action" == push ]] || die "parse_args" "state needs pull or push"
  [[ -n "$PAGE_DIR" ]] || die "parse_args" "--page-dir is required"
  [[ -n "$STATE_DIR" ]] || die "parse_args" "--state-dir is required"
  if [[ -n "${CROW_JOB_STATE_DIR:-}" && ! -d "$CROW_JOB_STATE_DIR" ]]; then
    jq -cn --arg action "$action" --arg dir "$CROW_JOB_STATE_DIR" '{status: "error", action: $action,
      errors: ["\($dir) is gone: this shared job run has ended, and Crow saved its state then. Nothing more from this Manager is saved. The next run, or `crow job run`, carries on from the save."]}'
    exit 1
  fi
  local from="$PAGE_DIR" to="$STATE_DIR"
  if [[ "$action" == pull ]]; then from="$STATE_DIR"; to="$PAGE_DIR"; fi
  local errors=() files=() f
  for f in $STATE_FILES; do
    if [[ "$f" == */* && -L "$from/${f%/*}" ]]; then errors+=("${f%/*} is a symlink: the job state keeps plain files only"); continue; fi
    [[ -e "$from/$f" || -L "$from/$f" ]] || continue
    if [[ -L "$from/$f" ]]; then errors+=("$f is a symlink: the job state keeps plain files only"); continue; fi
    if [[ ! -f "$from/$f" ]]; then errors+=("$f is not a file"); continue; fi
    if [[ "$f" == *.json ]] && ! jq empty "$from/$f" 2>/dev/null; then errors+=("$f is not valid JSON"); continue; fi
    if [[ "$f" == published/items.json ]] \
       && ! jq -e '.contract == "decision-page/1" and .surface == "my-follow-ups" and (.items | type) == "array"' "$from/$f" >/dev/null 2>&1; then
      errors+=("$f is not this page's items (decision-page/1, surface my-follow-ups)"); continue
    fi
    files+=("$f")
  done
  if [[ ${#errors[@]} -gt 0 ]]; then
    jq -cn --arg action "$action" '{status: "error", action: $action, errors: $ARGS.positional}' --args "${errors[@]}"
    exit 1
  fi
  if [[ ${#files[@]} -eq 0 ]]; then
    jq -cn --arg action "$action" '{status: "ok", action: $action, files: [],
      note: (if $action == "pull" then "Nothing saved yet: this run starts the page, and push saves it."
             else "Nothing to save yet." end)}'
    return 0
  fi
  if [[ "$action" == pull ]]; then
    mkdir -p "$to" || die "state" "cannot create $to"
    for f in "${files[@]}"; do
      mkdir -p "$(dirname "$to/$f")" || die "state" "cannot create $(dirname "$to/$f")"
      cp -f "$from/$f" "$to/$f" || die "state" "cannot write $to/$f"
    done
  else
    local tmp
    mkdir -p "$(dirname "$to")" || die "state" "cannot create $(dirname "$to")"
    tmp=$(mktemp -d "$(dirname "$to")/.intake-state.XXXXXX") || die "state" "cannot create a folder beside $to"
    for f in "${files[@]}"; do
      if ! { mkdir -p "$(dirname "$tmp/$f")" && cp "$from/$f" "$tmp/$f"; }; then
        rm -rf "$tmp"; die "state" "cannot copy $f"
      fi
    done
    { rm -rf "$to" && mv "$tmp" "$to"; } || { rm -rf "$tmp"; die "state" "cannot replace $to"; }
  fi
  jq -cn --arg action "$action" '{status: "ok", action: $action, files: $ARGS.positional}' --args "${files[@]}"
}

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
  collect)  parse_args "$@"; cmd_collect ;;
  build)    parse_args "$@"; cmd_build ;;
  readback) parse_args "$@"; cmd_readback ;;
  state)    action="${1:-}"; [[ $# -gt 0 ]] && shift; parse_args "$@"; cmd_state "$action" ;;
  --help|-h|"") usage ;;
  *) die "parse_args" "unknown subcommand: $sub (expected collect, build, readback or state)" ;;
esac
