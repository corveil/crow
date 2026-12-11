#!/usr/bin/env bash
# crow-record-decisions helper (#1713) — the deterministic half of recording a
# decision page's decisions in Corveil. The MCP calls and the write-back live
# in SKILL.md; /crow-backlog-brief, /crow-triage and /crow-release-review call
# the step after they act on a decision.
#
#   plan --items F [--items F ...] --decisions PATH --corveil yes|no
#        [--notes PATH] [--url-file F] [--profiles F] [--results F]
#        [--result TEXT] [--repo ID] [--now T]
#                         which decided items are acted on and not yet in
#                         Corveil, and the exact Decision write, links and
#                         page write-back for each
#
# Prints one JSON object. Exits 0 on success, 1 when the input can't be used
# (an `errors` list says why), 2 on a usage or environment error. Needs jq 1.6+.
#
# --items takes any of: a decision page's published/items.json (the envelope
# in docs/decision-pages.md), a /crow-backlog-brief round's brief.json (its
# cards and its `earlier` actions), or a /crow-release-review items.json. Pass
# it more than once to join several; the first file names the surface.
#
# --decisions takes the directory `ArtifactData list` wrote with out_dir
# (<out_dir>/decisions/<doc_id>.json), or one JSON file: an array of docs, an
# {id: doc} map, or the inline list output (one {id, data, version} per line).
# --notes is the same for a release review page's `notes` collection. Viewers
# wrote those docs, so bad fields are reported, never trusted.
#
# --profiles is what ArtifactData `profiles` returned for the deciders' user
# ids: an array of {id, name}, an {id: name} map, or one {id, name} per line.
# --results is an {item id: "one line"} map of what Claude did, for a surface
# whose docs carry no `result` (the release review). --result is the line for
# every other decided item, limited to --repo.

set -uo pipefail

ITEMS=()
DECISIONS=""
NOTES=""
URL_FILE=""
PAGE_URL=""
PROFILES=""
RESULTS=""
RESULT=""
REPO=""
CORVEIL=""
NOW=""

die() { # die <step> <message>
  jq -cn --arg step "$1" --arg msg "$2" '{status:"error", step:$step, message:$msg}'
  exit 2
}

usage() {
  sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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
      --items)     ITEMS+=("${2:-}"); shift 2 ;;
      --decisions) DECISIONS="${2:-}"; shift 2 ;;
      --notes)     NOTES="${2:-}"; shift 2 ;;
      --url-file)  URL_FILE="${2:-}"; shift 2 ;;
      --page-url)  PAGE_URL="${2:-}"; shift 2 ;;
      --profiles)  PROFILES="${2:-}"; shift 2 ;;
      --results)   RESULTS="${2:-}"; shift 2 ;;
      --result)    RESULT="${2:-}"; shift 2 ;;
      --repo)      REPO="${2:-}"; shift 2 ;;
      --corveil)   CORVEIL="${2:-}"; shift 2 ;;
      --now)       NOW="${2:-}"; shift 2 ;;
      --help|-h)   usage ;;
      *) die "parse_args" "unknown argument: $1" ;;
    esac
  done
  require_jq_16
  [[ -z "$NOW" || "$NOW" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || die "parse_args" "--now must be an ISO 8601 UTC time such as 2026-10-12T09:00:00Z (got $NOW)"
  [[ "$CORVEIL" == "yes" || "$CORVEIL" == "no" ]] \
    || die "parse_args" "--corveil must be yes (the Corveil MCP server's ontology tools are loaded) or no (got ${CORVEIL:-nothing})"
  (( ${#ITEMS[@]} > 0 )) || die "parse_args" "--items is required"
  local f
  for f in "${ITEMS[@]}"; do
    [[ -f "$f" ]] || die "parse_args" "items file not found: $f"
    jq empty "$f" 2>/dev/null || die "parse_args" "items file is not valid JSON: $f"
  done
  [[ -n "$DECISIONS" ]] || die "parse_args" "--decisions is required"
  [[ -z "$RESULTS" || -f "$RESULTS" ]] || die "parse_args" "results file not found: $RESULTS"
  [[ -z "$PROFILES" || -f "$PROFILES" ]] || die "parse_args" "profiles file not found: $PROFILES"
  if [[ -n "$URL_FILE" ]]; then
    [[ -f "$URL_FILE" ]] || die "parse_args" "URL file not found: $URL_FILE (record after the first publish)"
    PAGE_URL=$(head -n 1 "$URL_FILE" | tr -d '[:space:]')
  fi
  [[ -z "$PAGE_URL" || "$PAGE_URL" =~ ^https?://[^[:space:]]+$ ]] \
    || die "parse_args" "the page URL is not an http(s) URL: $PAGE_URL"
}

now_iso() { if [[ -n "$NOW" ]]; then printf '%s' "$NOW"; else date -u +%Y-%m-%dT%H:%M:%SZ; fi; }

# load_docs <path> <step>: [{id, raw, unreadable?}] from a directory of
# <id>.json files or one JSON file, as /crow-triage's readback reads them.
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
      jq -c --arg id "$id" '{id: $id, raw: .}' "$f" 2>/dev/null \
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
      || die "plan" "not JSON (an array, an {id: doc} map, or one doc per line): $path"
  else
    die "parse_args" "not found: $path"
  fi
}

# The plan. One Decision per decided item whose action is done, keyed by the
# page and the item's doc id, so recording it again merges into the same
# entity. `corveil` on the item's decision doc says what was recorded:
#   {id, of, at, since, pending}  recorded; `of` is the doc's `at` it recorded,
#                                 `since` when that version was first recorded,
#                                 and `pending` the links whose target wasn't
#                                 in the graph, retried for 7 days from `since`
#   {skipped, of, at}             not recorded, and why
# The page shows the marker; the plan reads it only to decide whether to write.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
PLAN='
def text: if type == "string" and (gsub("\\s"; "") | length) > 0 then . else null end;
def member($xs): . as $v | $xs | map(. == $v) | any;
def is_url: type == "string" and test("^https?://[^[:space:]]+$");
def is_final: (text != null) and (test("^\\s*Pending:") | not);
def body: if type == "object" and (.data | type) == "object" then .data else . end;
def version: if type == "object" and (.version | type) == "number" then .version else null end;
# Seconds since 1970 for a UTC time (YYYY-MM-DDTHH:MM[:SS[.fff]]Z), or null.
# Computed here, not with fromdateiso8601: jq 1.6 on macOS reads a DST date
# through local time and returns it an hour late (PR #1368 review).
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
# Page text is inline markup: `code`, **bold**, [text](url). Corveil gets plain text.
def plain: gsub("\\[(?<t>[^\\]]*)\\]\\([^)]*\\)"; "\(.t)") | gsub("`"; "") | gsub("\\*\\*"; "")
           | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
def clip($n): if length > $n then .[0:($n - 1)] + "…" else . end;
def sentence: if test("[.!?]$") then . else . + "." end;
def gh_ref: (capture("^https?://github\\.com/(?<o>[^/]+)/(?<r>[^/]+)/(?<k>issues|pull)/(?<n>[0-9]+)") // null)
            | if . == null then null
              else {type: (if .k == "pull" then "PullRequest" else "Issue" end), name: "\(.o)/\(.r)#\(.n)"} end;

def BRIEF_LABELS: {go: "Kick off now", later: "Deprioritize", drop: "Close ticket"};
def BRIEF_REC: {kickoff: "go", defer: "later", close: "drop"};
def RELEASE_CHOICES: [{value: "ship", "label": "OK to ship"}, {value: "question", "label": "Question"}, {value: "hold", "label": "Hold"}];

def brief_item($run):
  (if (.buttons | type) == "object" then .buttons else {} end) as $b
  | { id, title: (.title // .key // .id), url: (.url // null), repo: null, run_id: $run,
      rec: (BRIEF_REC[.rec | if type == "string" then . else "" end] // null),
      choices: [ ("go", "later", "drop") as $v
                 | {value: $v, "label": (($b[$v] | if type == "object" then ."label" else null end | text) // BRIEF_LABELS[$v])} ] };

# Each --items file as {surface, title, page_url, items: [{id, title, url, repo, run_id, rec, choices}]}.
def page_of($f):
  $f.doc as $d
  | if ($d | type) != "object" then {error: "\($f.path): not a JSON object"}
    elif ($d.contract | type) == "string" and ($d.contract | startswith("decision-page/")) then
      { surface: $d.surface, title: $d.title, page_url: $d.page_url,
        items: [ ($d.items // [])[] | select(type == "object")
                 | { id, title, url: (.url // null), repo: null, run_id: $d.run_id,
                     rec: ((.recommend // {}) | .choice? // null),
                     choices: [ (.choices // [])[] | {value, "label": (."label" // .value)} ] } ] }
    elif ($d.round_id | type) == "string" and ($d.cards | type) == "array" then
      { surface: "crow-backlog-brief", title: $d.title, page_url: null,
        items: ( [ $d.cards[] | select(type == "object") | brief_item($d.round_id) ]
               + [ ($d.earlier // [])[] | select(type == "object") | brief_item(.round) ] ) }
    elif ($d.repos | type) == "array" and ($d.items | type) == "array" then
      { surface: "crow-release-review", title: ($d.heading // $d.title), page_url: null,
        items: [ $d.items[] | select(type == "object")
                 | {id, title, url: (.url // null), repo: (.repo // null), run_id: $f.run, rec: null, choices: RELEASE_CHOICES} ] }
    else {error: "\($f.path): not a decision page items.json, a brief.json or a release review items.json"} end;

[ $files[] | page_of(.) ] as $pages
| [ $pages[] | .error // empty ] as $file_errors
| ($pages | map(select(has("error") | not))) as $ok_pages
| ($ok_pages[0] // {}) as $first
| ($first.surface // null) as $surface
| (if ($url | length) > 0 then $url else ($first.page_url // null) end) as $page_url
| ($page_url | if type == "string" then (capture("/artifacts?/(?<k>[A-Za-z0-9_-]+)") // {k: .}).k else null end) as $page_key
| ([ $ok_pages[] | select(.surface != $surface) | "items files name two surfaces: \($surface) and \(.surface)" ]) as $surface_errors
| (reduce ($ok_pages[] | .items[] | select((.id | type) == "string")) as $it ({}; if has($it.id) then . else .[$it.id] = $it end)) as $item_by
| (reduce ($ok_pages[] | .items[] | .id | select(type == "string")) as $i ([]; if index([$i]) != null then . else . + [$i] end)) as $order
| ($docs | map(select((.id | type) == "string" and ((.raw | body) | type) == "object")) | map({key: .id, value: ((.raw | body) + {_version: (.raw | version)})}) | from_entries) as $D
| ($notes | map(select((.id | type) == "string" and ((.raw | body) | type) == "object")) | map({key: .id, value: (.raw | body)}) | from_entries) as $N
| ($now | epoch) as $t
| [ $order[] | $item_by[.] | select(($repo | length) == 0 or .repo == $repo)
    | . as $it
    | ($D[$it.id] // null) as $d
    | ($N[$it.id] // null) as $n
    | [ $it.choices[] | .value ] as $vals
    | (if $d == null then null
       elif ($d.status | type) == "string" and ($d.status | member($vals)) then $d.status
       elif ($d.value | type) == "string" and ($d.value | member($vals)) then $d.value
       else null end) as $status
    | {
        it: $it, d: $d, status: $status,
        bad_status: (if $d == null then null
                     elif ($d.status != null and $d.status != "" and (($d.status | type) != "string" or ($d.status | member($vals) | not))) then $d.status
                     elif ($d.status == null and $d.value != null and $d.value != "" and (($d.value | type) != "string" or ($d.value | member($vals) | not))) then $d.value
                     else null end),
        clabel: (if $status == null then "Note" else ([ $it.choices[] | select(.value == $status) | ."label" ] | .[0]) end),
        note: (($d.note? | text) // ($n.text? | text)),
        by: ($d.by? | if type == "string" and length > 0 then . else null end),
        of: ([ $d.at?, $n.at? ] | map(select(type == "string")) | max),
        # On triage a ticket is the action of a Kick off only. A change by a
        # viewer merges over the doc and keeps it, so on Later or Drop it is the
        # ticket of an earlier version (triage.sh reports it as filed_not_go).
        ticket: ($d.ticket? | if is_url and ($surface != "crow-triage" or $status == "go") then . else null end),
        result: (($results[$it.id] | text)
                 // ($d.result? | if is_final then . else null end)
                 // (if ($default | length) > 0 and $status != null
                        and ($surface != "crow-release-review" or $status != "hold") then $default else null end)),
        marker: ($d.corveil? | if type == "object" then . else null end),
        version: ($d._version? // null)
      } ]
| map(select(.d != null)) as $rows0
# A changed choice whose ticket and result are still the ones recorded with the
# earlier choice: Claude acted on that one, not on this one, and the page keeps
# the fields Claude wrote when a viewer changes the decision. So it waits for an
# action of its own; recording it now would pair the new choice with the old
# action (PR #1728 review). Triage needs none: Later and Drop are acted on at
# once, and its ticket counts for Kick off only (above).
| [ $rows0[] | .marker as $m
    | . + {stale: ($surface != "crow-triage" and $m != null and ($m.acted | type) == "object"
                   and ($m.acted.choice // null) != .status
                   and ($m.acted.ticket // null) == .ticket and ($m.acted.result // null) == .result)} ] as $rows
| def decided: if $surface == "crow-backlog-brief" then .status != null or .note != null else .status != null end;
  def acted:
    if .stale then false
    elif $surface == "crow-triage" then .status == "later" or .status == "drop" or (.status == "go" and .ticket != null)
    elif $surface == "crow-backlog-brief" then (.status != null or .note != null) and .result != null
    elif $surface == "crow-release-review" then .status != null and .result != null
    else .status != null and (.result != null or .ticket != null) end;
  def waiting_why:
    if .stale then "the decision changed after Claude acted on it: waiting for an action on the new one"
    elif $surface == "crow-triage" then "Kick off with no ticket filed yet"
    elif $surface == "crow-release-review" then
      (if .status == "hold" then "a hold needs its own line in --results: what was agreed" else "no result yet: pass --results or --result" end)
    else "no final result yet" end;
  [ $rows[] | select(decided and (acted | not)) | {id: .it.id, status, why: waiting_why} ] as $waiting
| [ $rows[] | select(acted) ] as $done
| # The 7 days run from `since`, the first record of this version of the
  # decision. A retry carries `since` over, so the window never restarts; a
  # marker with no `since` (or one in the future) counts from `at`.
  def first_recorded($m): (($m.since | epoch) // ($m.at | epoch)) as $s | if $s != null and $s <= $t then $s else null end;
  def need:
    .marker as $m
    | if $m == null then "new"
      elif ($m.of // null) != .of then "changed"
      elif ($m.skipped | text) != null then "skipped"
      elif ($m.id | text) == null then "new"
      elif ($m.pending | type) == "array" and ($m.pending | length) > 0
           and (first_recorded($m) | . != null and . + 7 * 86400 > $t) then "pending"
      else null end;
  [ $done[] | . + {need: need} ] as $done
| ($profiles) as $P
| def decided_by: if .by == null then null else ($P[.by] // .by) end;
  def name_of:
    .it as $it
    | ($it.title | tostring | plain | clip(120)) as $title
    | ($it.run_id // "" | tostring) as $run
    | (if $run == "" or ($it.id | startswith("\($run)-")) then $it.id else "\($run) · \($it.id)" end) as $where
    | "\(.clabel): \($title) (\($where))";
  def links:
    ( (.it.url | if type == "string" then gh_ref else null end) as $about
      | if $about then [ {link_type: "REFERENCES", source: "decision", target_entity_type: $about.type, target_name: $about.name, retry: true,
                           key: "REFERENCES \($about.type) \($about.name)"} ] else [] end )
    + ( (.ticket | if type == "string" then gh_ref else null end) as $made
        | if $made then [ {link_type: "PRODUCED", source: "decision", target_entity_type: $made.type, target_name: $made.name, retry: true,
                            key: "PRODUCED \($made.type) \($made.name)"} ] else [] end )
    + ( (if .by != null then ($P[.by] // null) else null end) as $who
        | if $who then [ {link_type: "DECIDED_ON", source_entity_type: "Person", source_name: $who, target: "decision", retry: false,
                          key: "DECIDED_ON Person \($who)"} ] else [] end );
  # The fields that describe the decision itself. Corveil merges properties,
  # so one left out keeps what an earlier version of the decision set: each is
  # always sent, "" when empty, and a changed decision clears it (PR #1728).
  def CLEARABLE: ["choice", "against_recommendation", "note", "decided_by", "decided_by_id", "decided_at", "ticket_url", "result"];
  def entry:
    (.it.title | tostring | plain) as $title
    | decided_by as $who
    | {
        entity_type: "Decision",
        name: name_of,
        external_id: "crow:decision:\($page_key):\(.it.id)",
        properties: ({
          description: ("\(.clabel): \"\($title)\", decided on the decision page \"\($first.title // "" | tostring | plain)\" (\($surface), \(.it.run_id))"
                        + (if $who then " by \($who)" else "" end) + "."
                        + (if .note then " Note: \"\(.note | plain | clip(600))\"" else "" end)
                        + (if .result then " Result: \(.result | plain | sentence)" else "" end)
                        + (if .ticket then " Ticket: \(.ticket)" else "" end)),
          decision_page: ($first.title // null | if type == "string" then plain else null end),
          page_url: $page_url,
          surface: $surface,
          run_id: .it.run_id,
          item_id: .it.id,
          item_title: $title,
          item_url: .it.url,
          choice: .status,
          choice_label: .clabel,
          recommended: .it.rec,
          against_recommendation: (if .it.rec == null or .status == null then null else .status != .it.rec end),
          note: .note,
          decided_by: $who,
          decided_by_id: .by,
          decided_at: .of,
          ticket_url: .ticket,
          result: .result,
          recorded_by: "crow-record-decisions"
        } | with_entries(if .value != null then . elif (.key | member(CLEARABLE)) then .value = "" else empty end)),
        reason: "Records the decision a person made on the decision page \"\($first.title // "" | tostring | plain | clip(80))\" for item \(.it.id), after Crow acted on it."
      };
  def mark($data): {op: "update", collection: "decisions", doc_id: .it.id, data: {corveil: $data}, if_version: .version};
  # What was recorded as acted on, so a later change of choice can tell that
  # the ticket and result on the doc still belong to this one.
  def acted_rec: {choice: .status, ticket, result};
  # Viewers can write a decision doc, `corveil` included, so nothing read from
  # the marker is ever a write target: it only says whether to write. The
  # Decision is found by `external_id` (ontology_create_entity dedups on it),
  # and its id comes back from Corveil, never from the page (PR #1728 review).
  # `prune` names the edge types an earlier version may have left on that
  # Decision; any not in `links` comes off. Even a `new` record may follow an
  # earlier version (a mark lost to an edit by a viewer), so only a `pending`
  # retry, which re-sends the version already recorded, skips it.
  (if $corveil == "yes" then
     [ $done[] | select(.need != null)
       | (.marker // {}) as $m
       | links as $ls
       | { doc_id: .it.id, version, why: .need,
           create: entry,
           links: (if .need == "pending" then [ $ls[] | select(.key | member($m.pending // [])) ] else $ls end),
           prune: (if .need == "pending" then []
                   else [ {link_type: "PRODUCED", decision_end: "source"}, {link_type: "DECIDED_ON", decision_end: "target"} ] end),
           mark: mark({id: null, of, at: $now,
                       since: (if .need == "pending" then ($m.since | if epoch != null then . else $m.at end) else $now end),
                       pending: [], acted: acted_rec}) } ]
   else [] end) as $record
| (if $corveil == "no" then
     [ $done[] | select(.need == "new" or .need == "changed")
       | mark({skipped: "no Corveil MCP server", of, at: $now, acted: acted_rec}) ]
   else [] end) as $skip
| ($file_errors + $surface_errors
   + (if $page_url == null then ["no page URL: pass --url-file (artifact-url) once the page is published"] else [] end)) as $errors
| {
    status: (if ($errors | length) > 0 then "error" else "ok" end),
    errors: $errors,
    surface: $surface,
    title: ($first.title // null),
    page_url: $page_url,
    corveil: $corveil,
    counts: {
      items: ($order | length),
      decided: ([ $rows[] | select(decided) ] | length),
      acted: ($done | length),
      to_record: ($record | length),
      to_mark_skipped: ($skip | length),
      up_to_date: ([ $done[] | select(.need == null) ] | length),
      waiting: ($waiting | length)
    },
    record: $record,
    skip: $skip,
    up_to_date: [ $done[] | select(.need == null) | {id: .it.id} ],
    waiting: $waiting,
    invalid: [ $rows[] | select(.bad_status != null) | {id: .it.id, field: "status", value: .bad_status, problem: "not one of the item'"'"'s choices; read as undecided"} ]
  }
'

# Profiles as {user id: name}, from any of the shapes ArtifactData returns.
# shellcheck disable=SC2016
PROFILES_NORM='
def nm: if type == "string" then . elif type == "object" then (.name // .display_name // .displayName // .full_name // null) else null end;
def uid: .id // .user_id // .userId // .uid // null;
def rows: if type == "array" then .[] elif type == "object" and (.profiles | type) == "array" then .profiles[]
          elif type == "object" and (has("id") or has("user_id") or has("userId")) then .
          elif type == "object" then to_entries[] | {id: .key, name: (.value | nm)} else empty end;
[ .[] | rows | select(type == "object") | {key: (uid | if type == "string" then . else empty end), value: nm}
  | select((.value | type) == "string" and (.value | length) > 0) ] | from_entries
'

WORK=""
cmd_plan() {
  local files docs notes profiles results
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/crow-record.XXXXXX") || die "plan" "cannot make a temp directory"
  trap 'rm -rf "$WORK"' EXIT
  local f
  : > "$WORK/files.jsonl"
  for f in "${ITEMS[@]}"; do
    jq -c --arg path "$f" --arg run "$(basename "$(cd "$(dirname "$f")" && pwd)")" '{path: $path, run: $run, doc: .}' "$f" >> "$WORK/files.jsonl"
  done
  files="$WORK/files.jsonl"
  docs=$(load_docs "$DECISIONS") || { printf '%s\n' "$docs"; exit 2; }
  printf '%s' "$docs" > "$WORK/docs.json"
  if [[ -n "$NOTES" ]]; then
    notes=$(load_docs "$NOTES") || { printf '%s\n' "$notes"; exit 2; }
  else
    notes='[]'
  fi
  printf '%s' "$notes" > "$WORK/notes.json"
  if [[ -n "$PROFILES" ]]; then
    profiles=$(jq -cs "$PROFILES_NORM" "$PROFILES" 2>/dev/null) || die "plan" "profiles file is not JSON: $PROFILES"
  else
    profiles='{}'
  fi
  printf '%s' "$profiles" > "$WORK/profiles.json"
  if [[ -n "$RESULTS" ]]; then
    results=$(jq -c 'if type == "object" then with_entries(select(.value | type == "string")) else error("not an object") end' "$RESULTS" 2>/dev/null) \
      || die "plan" "results file must be one {item id: \"what Claude did\"} object: $RESULTS"
  else
    results='{}'
  fi
  printf '%s' "$results" > "$WORK/results.json"
  local out
  out=$(jq -cn --slurpfile files "$files" --slurpfile docsw "$WORK/docs.json" --slurpfile notesw "$WORK/notes.json" \
          --slurpfile profw "$WORK/profiles.json" --slurpfile resw "$WORK/results.json" \
          --arg url "$PAGE_URL" --arg default "$RESULT" --arg repo "$REPO" --arg corveil "$CORVEIL" --arg now "$(now_iso)" \
          '($files) as $files | ($docsw[0]) as $docs | ($notesw[0]) as $notes | ($profw[0]) as $profiles | ($resw[0]) as $results | '"$PLAN" 2>&1) \
    || die "plan" "plan filter failed: $out"
  printf '%s\n' "$out"
  [[ "$(jq -r .status <<<"$out")" == "ok" ]] || exit 1
}

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
  plan) parse_args "$@"; cmd_plan ;;
  --help|-h|"") usage ;;
  *) die "parse_args" "unknown subcommand: $sub (expected plan)" ;;
esac
