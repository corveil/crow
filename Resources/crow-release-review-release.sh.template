#!/usr/bin/env bash
# crow-release-review helper (CROW-1371) — the deterministic half of
# /crow-release-review. The LLM half (studying the PRs, writing the synthesis,
# publishing the page, running the verify loop) lives in SKILL.md.
#
#   scope    --repo OWNER/NAME --path DIR [--since REV] [--target REF] [--studied SHA] --out F
#                                    the release range: last v* tag → head, merged PRs, open PRs;
#                                    --studied marks what the page already studied
#   compare  --items F --scope F [--scope F ...] [--now T]
#                                    the daily check (#1710): what moved on main since the study
#   advance  --items F --scope F [--scope F ...] [--study F ...] [--now T]
#                                    apply it: add the new items, retire what shipped, stamp "as of"
#   retire   --items F --id ID [--id ID ...]
#                                    take shipped items or done runbook steps off the page, keeping their
#                                    docs as the release's record
#   extract  --transcript F --out F  the last ```json block in a subagent transcript
#   assemble --page F --study F [--study F ...] --out F [--force]
#                                    page.json + study arrays → items.json, with ids filled in
#   ids      --items F               fill missing item, step and runbook ids in place
#   check    --items F | --study F   validate items.json, or one study file
#   build    --items F --out F [--url URL | --url-file F] [--items-out F] [--now T] [--template F]
#                                    validate, then write the page and its items as data
#   readback --items F --data DIR [--repo ID]
#                                    join the decisions/checks/runbook (and legacy notes) docs to the page
#   report   --items F [--data DIR] [--out F]
#                                    the page as Markdown (the no-Artifact fallback)
#   state    pull|push --dir D --state-dir DIR
#                                    a shared job's run: keep items.json and artifact-url in the job state
#
# Each subcommand prints one JSON object (report prints Markdown) and exits 0
# on success, 1 when the items fail validation, 2 on a usage or environment
# error. Rows read back from the artifact never fail readback: viewers wrote
# them, so they are reported, not trusted. Requires jq 1.6 or newer; scope also
# needs git and gh (override gh with GH_BIN; the tests do).
#
# build also writes the page's items as data (docs/decision-pages.md), to
# --items-out (default: published/items.json next to the page), published next
# to the page as items.json. page_url is the --url or --url-file URL, null
# before the first publish; run_id is the page's folder name (the slug).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ITEMS=""
STUDY_FILES=()
PAGE_FILE=""
OUT=""
TEMPLATE="$SCRIPT_DIR/page.html"
DATA_DIR=""
FILTER_REPO=""
URL=""
URL_FILE=""
FORCE=0
REPO=""
REPO_PATH=""
SINCE=""
TARGET=""
TRANSCRIPT=""
STUDIED=""
SCOPE_FILES=()
NOW=""
ITEMS_OUT=""
REVIEW_DIR=""
STATE_DIR=""
IDS=()
GH_BIN="${GH_BIN:-gh}"
MERGED_LIMIT=1000   # scope: gh pr list --limit for merged PRs
LOOKUP_CAP=200      # scope: at most this many per-commit PR lookups

die() { # die <step> <message>
  jq -cn --arg step "$1" --arg msg "$2" '{status:"error", step:$step, message:$msg}'
  exit 2
}

usage() {
  sed -n '2,39p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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
      --items)      ITEMS="${2:-}"; shift 2 ;;
      --study)      STUDY_FILES+=("${2:-}"); shift 2 ;;
      --page)       PAGE_FILE="${2:-}"; shift 2 ;;
      --out)        OUT="${2:-}"; shift 2 ;;
      --template)   TEMPLATE="${2:-}"; shift 2 ;;
      --data)       DATA_DIR="${2:-}"; shift 2 ;;
      --repo)       REPO="${2:-}"; FILTER_REPO="${2:-}"; shift 2 ;;
      --url)        URL="${2:-}"; shift 2 ;;
      --url-file)   URL_FILE="${2:-}"; shift 2 ;;
      --force)      FORCE=1; shift ;;
      --path)       REPO_PATH="${2:-}"; shift 2 ;;
      --since)      SINCE="${2:-}"; shift 2 ;;
      --target)     TARGET="${2:-}"; shift 2 ;;
      --transcript) TRANSCRIPT="${2:-}"; shift 2 ;;
      --studied)    STUDIED="${2:-}"; shift 2 ;;
      --scope)      SCOPE_FILES+=("${2:-}"); shift 2 ;;
      --now)        NOW="${2:-}"; shift 2 ;;
      --items-out)  ITEMS_OUT="${2:-}"; shift 2 ;;
      --dir)        REVIEW_DIR="${2:-}"; shift 2 ;;
      --state-dir)  STATE_DIR="${2:-}"; shift 2 ;;
      --id)         IDS+=("${2:-}"); shift 2 ;;
      --help|-h)    usage ;;
      *) die "parse_args" "unknown argument: $1" ;;
    esac
  done
  require_jq_16
}

require_items() {
  [[ -n "$ITEMS" ]] || die "parse_args" "--items is required"
  [[ -f "$ITEMS" ]] || die "parse_args" "items file not found: $ITEMS"
  jq empty "$ITEMS" 2>/dev/null || die "parse_args" "items file is not valid JSON: $ITEMS"
}

# Writes stdin to $1 through a temp file in the same directory, so a failed
# write never leaves a half-written file behind.
write_atomic() {
  local dest="$1" dir tmp
  dir=$(dirname "$dest")
  mkdir -p "$dir" || return 1
  tmp=$(mktemp "$dir/.release-review.XXXXXX") || return 1
  if cat > "$tmp" && mv -f "$tmp" "$dest"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# ---------------------------------------------------------------------------
# Validation. Ids must satisfy the artifact db's doc-id grammar, because item
# ids key `notes` and `decisions`, step ids key `checks`, and runbook ids key
# `runbook`. Keyword field names (label) are quoted for jq 1.6.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
COMMON='
def RISKS: ["high","medium","low"];
def NEEDS: ["agent","agent+aws","agent+staff","human"];
def PROGRESS: ["done","running","waiting","held"];
def nonempty: type == "string" and length > 0;
def member($xs): . as $v | $xs | map(. == $v) | any;
def is_url: type == "string" and test("^https?://[^[:space:]]+$");
def bad_id: (type != "string") or (test("^[A-Za-z0-9_.~:@+-]{1,200}$") | not) or . == "." or . == "..";
def id_msg: "id \(tojson) may use only letters, digits and _ - . ~ : @ + (1-200 characters)";
def strfield($k):
  if (.[$k] // null) == null or (.[$k] | type) == "string" then [] else ["\($k) must be a string"] end;
def strfields($ks): . as $o | [$ks[] | . as $k | $o | strfield($k)[]];
def strlist($k):
  if (.[$k] // null) == null then []
  elif (.[$k] | type) == "array" and (.[$k] | all(type == "string")) then []
  else ["\($k) must be an array of strings"] end;
def strlists($ks): . as $o | [$ks[] | . as $k | $o | strlist($k)[]];
def reqstr($k; $why): if (.[$k] | nonempty) then [] else ["\($k) is required\($why)"] end;
def reqlist($k; $why):
  if (.[$k] | type) == "array" and (.[$k] | length) > 0 and (.[$k] | all(nonempty)) then []
  else ["\($k) is required: \($why)"] end;
def urlfield($k): if (.[$k] // null) == null or (.[$k] | is_url) then [] else ["\($k) must be an http(s) URL"] end;
def boolfield($k): if (.[$k] | type) == "null" or (.[$k] | type) == "boolean" then [] else ["\($k) must be true or false"] end;
def is_date: type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$");
def is_iso: type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}([.][0-9]+)?)?(Z|[+-][0-9]{2}:?[0-9]{2})$");
def is_sha: type == "string" and test("^[0-9a-fA-F]{7,40}$");
def isofield($k): if (.[$k] // null) == null or (.[$k] | is_iso) then [] else ["\($k) must be an ISO 8601 time, such as 2026-12-11T08:30:00Z"] end;
def where_($what; $i): "\($what) \($i + 1)" + (if (.id | type) == "string" then " (\(.id))" else "" end);
def list_of($k): if (.[$k] | type) == "array" then .[$k] else [] end;
'

# shellcheck disable=SC2016
ITEM_DEFS='
def step_errors($iid; $strict):
  (if (.id // null) == null then (if $strict then ["id is missing; run release.sh ids to fill it"] else [] end)
   elif (.id | bad_id) then [.id | id_msg]
   elif ($iid | type) == "string" and ((.id | startswith($iid + "-")) | not) then
     ["id \(.id | tojson) must start with \(($iid + "-") | tojson): step ids are {item id}-{n}"]
   else [] end)
  + reqstr("step"; ": a short name for the check")
  + reqstr("how"; ": the exact command or action")
  + reqstr("expect"; ": what passing looks like")
  + (if (.needs | type) == "string" and (.needs | member(NEEDS)) then []
     else ["needs must be one of \(NEEDS | join(", "))"] end)
  + strfields(["baseline", "when"])
  + boolfield("optional");

def item_errors($rids; $strict):
  (if (.id // null) == null then (if $strict then ["id is missing; run release.sh ids to fill it (needs a pr)"] else [] end)
   elif (.id | bad_id) then [.id | id_msg]
   else [] end)
  + (if $strict then
       (if (.repo | type) == "string" and (.repo | member($rids)) then []
        else ["repo must be one of \($rids | join(", ")) (a repos[].id)"] end)
     else reqstr("repo"; ": the repos[].id of the tab it goes on") end)
  + (if (."label" // null) == null then []
     elif (."label" | bad_id) then ["label \(."label" | tojson) may use only letters, digits and _ - . ~ : @ +"]
     else [] end)
  + (if (.pr // null) == null or ((.pr | type) == "number" and .pr >= 1 and (.pr | floor) == .pr) then []
     else ["pr must be a positive whole number"] end)
  + reqstr("title"; "")
  + reqstr("audience"; ": who notices the change")
  + reqstr("category"; ": a short tag such as security, billing, infra, docs")
  + reqstr("before"; ": what users see today, in plain language")
  + reqstr("after"; ": what they see after the release")
  + reqstr("fixes"; ": what it fixes, in plain language")
  + reqlist("pros"; "at least one")
  + reqlist("cons"; "at least one (\"None found\" is an answer)")
  + (if (.risk_level | type) == "string" and (.risk_level | member(RISKS)) then []
     else ["risk_level must be one of \(RISKS | join(", "))"] end)
  + reqstr("risk"; ": the deploy risk, technical and in plain language")
  + strfields(["blocker"])
  + strlists(["deploy_prereqs", "questions"])
  + urlfield("url")
  + boolfield("not_merged")
  + (if (.added // null) == null or (.added | is_date) then [] else ["added must be a date, YYYY-MM-DD"] end)
  + (if (.shipped_in // null) == null or (.shipped_in | type) == "string" and (.shipped_in | length) > 0 then []
     else ["shipped_in must be the release it shipped in, such as v2.4.0"] end)
  + (if (.shipped_at // null) == null or (.shipped_at | is_date) then [] else ["shipped_at must be a date, YYYY-MM-DD"] end)
  + (if (.sha // null) == null or (.sha | is_sha) then [] else ["sha must be a commit hash, 7 to 40 hex digits"] end)
  + (.id as $iid
     | if (.test_steps // null) == null then []
       elif (.test_steps | type) != "array" then ["test_steps must be an array"]
       else [.test_steps | to_entries[] | .key as $j | .value
             | if type != "object" then "step \($j + 1) must be an object"
               else where_("step"; $j) as $w | step_errors($iid; $strict)[] | "\($w): \(.)" end]
       end);

def items_errors($items; $rids; $strict):
  [$items | to_entries[] | .key as $i | .value
   | if type != "object" then "item \($i + 1) must be an object"
     else where_("item"; $i) as $w | item_errors($rids; $strict)[] | "\($w): \(.)" end]
  + [$items | map(select(type == "object") | .id | select(type == "string")) | group_by(.) | .[] | select(length > 1)
     | "item id \(.[0] | tojson) is used more than once; each id keys one note and one decision"]
  + [[$items[] | select(type == "object") | list_of("test_steps")[] | select(type == "object") | .id | select(type == "string")]
     | group_by(.) | .[] | select(length > 1)
     | "step id \(.[0] | tojson) is used more than once; each id keys one check"];
'

# shellcheck disable=SC2016
VALIDATE="$COMMON$ITEM_DEFS"'
def entry_errors($what; $req; $opt):
  [to_entries[] | .key as $i | .value
   | if type != "object" then "\($what) \($i + 1) must be an object"
     else . as $e | ([$req[] | . as $k | $e | reqstr($k; "")[]] + ($e | strfields($opt)) + ($e | urlfield("url")))[]
          | "\($what) \($i + 1): \(.)" end];

def page_errors:
  . as $doc
  | (if (.repos | type) == "array" then .repos else [] end) as $repos
  | [$repos[] | select(type == "object") | .id | select(type == "string")] as $rids
  | (if (.items | type) == "array" then .items else [] end) as $items
  # Bound here, not mid-chain: jq 1.8 parses `a + b as $x | c` differently
  # from 1.6 and 1.7, so every binding sits before the first `+`.
  | ([(.retired // []) | if type == "array" then .[] else empty end | select(type == "string") | {key: ., value: true}] | from_entries) as $retired
  | reqstr("title"; ": the page name, 2-6 words (\"Acme Release Review\")")
  + strfields(["heading", "context", "slug", "check_note"])
  + (if (.generated // null) == null or ((.generated | type) == "string" and (.generated | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}"))) then []
     else ["generated must be a date, YYYY-MM-DD"] end)
  + isofield("checked_at")
  + isofield("studied_at")
  + (if (.runbook_seq // null) == null or ((.runbook_seq | type) == "number" and .runbook_seq >= 0 and (.runbook_seq | floor) == .runbook_seq) then []
     else ["runbook_seq must be a whole number: the highest runbook number ever used"] end)
  + (if (.retired // null) == null then []
     elif (.retired | type) == "array" and (.retired | all(bad_id | not)) then []
     else ["retired must be an array of item and runbook ids"] end)
  + [$items[] | select(type == "object") | .id | select(type == "string") | select($retired[.] == true)
     | "item id \(tojson) was retired when it shipped, and its old decision and checks are still in the db: give this change a new id"]
  + urlfield("url")
  + strlists(["top_risks", "user_visible", "cleared", "deploy_order", "ordering_risks", "runbook_intro", "agent_notes", "method"])
  + (if (.repos | type) == "array" and (.repos | length) > 0 then [] else ["repos must be a non-empty array: one entry per repo in the release"] end)
  + [$repos | to_entries[] | .key as $i | .value
     | if type != "object" then "repo \($i + 1) must be an object"
       else where_("repo"; $i) as $w
            | ((if (.id // null) == null then ["id is required: a short label such as api, the tab and id prefix"]
                elif (.id | bad_id) then [.id | id_msg] else [] end)
               + reqstr("name"; ": the tab name")
               + reqstr("from"; ": the last release, such as v1.4.0")
               + reqstr("to"; ": what this release ships, such as v1.5.0")
               + strfields(["repo", "head", "count_label", "live", "since", "since_sha"])
               + (if (.to_guessed // null) == null or (.to_guessed | type) == "boolean" then [] else ["to_guessed must be true or false"] end)
               + strlists(["how"]))[]
            | "\($w): \(.)" end]
  + [$rids | group_by(.) | .[] | select(length > 1) | "repo id \(.[0] | tojson) is used more than once"]
  + (if (.verdict | type) != "object" then ["verdict is required: {level, headline, paragraphs}"]
     else [.verdict
           | (if (.level | type) == "string" and (.level | member(RISKS)) then [] else ["level must be one of \(RISKS | join(", "))"] end)
             + reqstr("headline"; ": one line, what to ship and what to hold")
             + reqlist("paragraphs"; "the reasoning, one string per paragraph")
           | .[] | "verdict: \(.)"] end)
  + (if (.blockers // null) == null then [] elif (.blockers | type) != "array" then ["blockers must be an array"]
     else (.blockers | entry_errors("blocker"; ["title", "why"]; ["action"]))
          + [.blockers[] | select(type == "object") | boolfield("soft")[] | "blocker: \(.)"] end)
  + (if (.findings // null) == null then [] elif (.findings | type) != "array" then ["findings must be an array"]
     else (.findings | entry_errors("finding"; ["title", "why"]; ["tag", "action"])) end)
  + (if (.progress // null) == null then [] elif (.progress | type) != "array" then ["progress must be an array"]
     else (.progress | entry_errors("progress"; ["label"]; ["text"]))
          + [.progress | to_entries[] | select(.value | type == "object") | .key as $i | .value
             | select((.state | type) != "string" or (.state | member(PROGRESS) | not))
             | "progress \($i + 1): state must be one of \(PROGRESS | join(", "))"] end)
  + (if (.rollback // null) == null then [] elif (.rollback | type) != "array" then ["rollback must be an array"]
     else (.rollback | entry_errors("rollback"; ["text"]; ["repo", "cmd"])) end)
  + (if (.runbook // null) == null then [] elif (.runbook | type) != "array" then ["runbook must be an array"]
     else (.runbook | entry_errors("runbook step"; ["phase", "action"]; ["why", "cmd"]))
          + [.runbook | to_entries[] | select(.value | type == "object") | .key as $i | .value
             | if (.id // null) == null then "runbook step \($i + 1): id is missing; run release.sh ids to fill it"
               elif (.id | type) != "string" or (.id | test("^rb-[0-9]{2,}$") | not) then
                 "runbook step \($i + 1): id \(.id | tojson) must look like rb-01 (rb- and at least two digits)"
               else empty end]
          + [[.runbook[] | select(type == "object") | .id | select(type == "string")] | group_by(.) | .[] | select(length > 1)
             | "runbook id \(.[0] | tojson) is used more than once; each id keys one tick"]
          + [.runbook[] | select(type == "object") | .id | select(type == "string") | select($retired[.] == true)
             | "runbook id \(tojson) was retired, and its old tick is still in the db: remove the id and run release.sh ids for a new one"] end)
  # A dossier whose changes have all shipped has none left; a first build has some.
  + (if (.items | type) == "array" and ((.items | length) > 0 or ($retired | length) > 0) then [] else ["items must be a non-empty array"] end)
  + items_errors($items; $rids; true);

def summary:
  (if (.items | type) == "array" then [.items[] | select(type == "object")] else [] end) as $items
  | [$items[] | list_of("test_steps")[] | select(type == "object")] as $steps
  | { title: .title,
      repos: [(.repos // [])[] | select(type == "object") | .id as $r
              | {id: $r, items: ([$items[] | select(.repo == $r)] | length),
                 steps: ([$items[] | select(.repo == $r) | list_of("test_steps")[]] | length)}],
      items: ($items | length),
      steps: ($steps | length),
      risk: (reduce RISKS[] as $l ({}; .[$l] = ([$items[] | select(.risk_level == $l)] | length))),
      needs: (reduce NEEDS[] as $n ({}; .[$n] = ([$steps[] | select(.needs == $n)] | length))),
      runbook: (list_of("runbook") | length) };

def warnings:
  (if (.items | type) == "array" then [.items[] | select(type == "object")] else [] end) as $items
  | [(.repos // [])[] | select(type == "object") | .id as $r
     | select(([$items[] | select(.repo == $r)] | length) == 0)
     | "repo \($r | tojson) has no changes and its tab will be empty"]
  + (if (list_of("runbook") | length) == 0 then ["the page has no runbook"] else [] end)
  + [$items[] | select(.risk_level == "high" and (list_of("test_steps") | length) == 0)
     | "item \(.id // .title | tojson) is high risk but has no test steps"]
  # A label that names no tab keys nothing: without its PR url the daily check
  # cannot tell which repo the PR is in.
  + ([(.repos // [])[] | select(type == "object") | .id] as $tabs
     | [$items[] | select((."label" | type) == "string" and (."label" | length) > 0)
        | select(."label" as $l | $tabs | index([$l]) | not)
        | select((.url | type) != "string" or (.url | test("/pull/[0-9]+") | not))
        | "item \(.id // .title | tojson) has label \(."label" | tojson), which names no repo tab, and no PR url: give it its url, or the daily check cannot match it to its PR"]);

if type != "object" then {errors: ["items file must be a JSON object"], warnings: [], summary: {}}
else {errors: page_errors, warnings: warnings, summary: summary} end
'

# shellcheck disable=SC2016
VALIDATE_STUDY="$COMMON$ITEM_DEFS"'
(if type == "array" then . elif type == "object" and (.items | type) == "array" then .items else null end) as $items
| if $items == null then {errors: ["a study file is an array of items, or {\"items\": [...]}"], summary: {}}
  else {errors: items_errors($items; []; false),
        summary: {items: ($items | length),
                  steps: ([$items[] | select(type == "object") | list_of("test_steps")[]] | length)}} end
'

CHECK_RESULT=""

# Large JSON goes to jq through files, not --argjson: a big release's docs or
# PR lists could pass the argument-length limit.
WORK=""
work_dir() {
  if [[ -z "$WORK" ]]; then
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/release-review.XXXXXX") || die "preflight" "cannot create a temp directory"
    trap 'rm -rf "$WORK"' EXIT
  fi
}

# Prints the errors as JSON and returns 1 when the items fail validation;
# leaves the result in CHECK_RESULT otherwise.
validate() { # validate <file>
  local result
  result=$(jq -c "$VALIDATE" "$1" 2>&1) || die "validate" "validation filter failed: $result"
  if [[ "$(jq -r '.errors | length' <<<"$result")" != "0" ]]; then
    jq -c '{status:"error", step:"validate", errors, warnings}' <<<"$result"
    return 1
  fi
  CHECK_RESULT="$result"
  return 0
}

cmd_check() {
  if [[ ${#STUDY_FILES[@]} -gt 0 ]]; then
    [[ -z "$ITEMS" ]] || die "parse_args" "pass --items or --study, not both"
    local f="${STUDY_FILES[0]}" result
    [[ ${#STUDY_FILES[@]} -eq 1 ]] || die "parse_args" "check takes one --study file at a time"
    [[ -f "$f" ]] || die "parse_args" "study file not found: $f"
    jq empty "$f" 2>/dev/null || die "parse_args" "study file is not valid JSON: $f"
    result=$(jq -c "$VALIDATE_STUDY" "$f" 2>&1) || die "validate" "validation filter failed: $result"
    if [[ "$(jq -r '.errors | length' <<<"$result")" != "0" ]]; then
      jq -c '{status:"error", step:"validate", errors}' <<<"$result"
      exit 1
    fi
    jq -c '{status:"ok"} + .summary' <<<"$result"
    return
  fi
  require_items
  validate "$ITEMS" || exit 1
  jq -c '{status:"ok"} + .summary + {warnings}' <<<"$CHECK_RESULT"
}

# ---------------------------------------------------------------------------
# Id filling. An item gets {label or repo}-{pr}; a step gets {item id}-{n}, n
# one past the highest number already used in that item; a runbook entry gets
# rb-NN, one past the highest ever used (runbook_seq remembers it, so a step
# removed after its release never hands its id, and its old tick, to a new
# one). An id that is already there is never changed, so ids stay stable
# across republishes.
# shellcheck disable=SC2016
FILL_IDS='
def num_after($prefix):
  if type == "string" and startswith($prefix) and (ltrimstr($prefix) | test("^[0-9]+$"))
  then ltrimstr($prefix) | tonumber else 0 end;
def pad2: if . < 10 then "0\(.)" else tostring end;
def missing: (.id // null) == null;
def fill_steps:
  .id as $iid
  | if (.test_steps | type) != "array" then .
    else (reduce .test_steps[] as $s (0; [., ($s | if type == "object" then .id | num_after($iid + "-") else 0 end)] | max)) as $top
         | .test_steps |= (reduce .[] as $s ({n: $top, out: []};
             if ($s | type) == "object" and ($s | missing)
             then .n += 1 | .n as $n | .out += [{id: "\($iid)-\($n)"} + ($s | del(.id))]
             else .out += [$s] end) | .out)
    end;
def fill_item:
  if type != "object" then .
  else (if missing and (.pr | type) == "number" and ((."label" // .repo) | type) == "string"
        then ({id: "\(."label" // .repo)-\(.pr)"} + del(.id)) else . end)
       | if (.id | type) == "string" then fill_steps else . end
  end;
def count_missing:
  { items: ([(.items // [])[] | select(type == "object") | select(missing)] | length),
    steps: ([(.items // [])[] | select(type == "object") | (.test_steps // [])[] | select(type == "object") | select(missing)] | length),
    runbook: ([(.runbook // [])[] | select(type == "object") | select(missing)] | length) };
def fill:
  (if (.items | type) == "array" then .items |= map(fill_item) else . end)
  | if (.runbook | type) == "array" then
      ([(.runbook_seq | if type == "number" then floor else 0 end),
        (.runbook[] | if type == "object" then .id | num_after("rb-") else 0 end)] | max) as $top
      | .runbook |= (reduce .[] as $r ({n: $top, out: []};
          if ($r | type) == "object" and ($r | missing)
          then .n += 1 | .n as $n | .out += [{id: "rb-\($n | pad2)"} + ($r | del(.id))]
          else .out += [$r] end) | .out)
      | ([$top, (.runbook[] | if type == "object" then .id | num_after("rb-") else 0 end)] | max) as $seq
      | if $seq > 0 then .runbook_seq = $seq else . end
    else . end;
count_missing as $before
| fill
| count_missing as $after
| {doc: ., assigned: {items: ($before.items - $after.items), steps: ($before.steps - $after.steps), runbook: ($before.runbook - $after.runbook)},
   unassigned: [(.items // [])[] | select(type == "object") | select(missing) | (.title // "an untitled item")]}
'

# Fills ids into $1, rewrites it, and prints the result. Exits 1 when the
# filled file still fails validation.
fill_and_report() { # fill_and_report <items-file> <step>
  local file="$1" step="$2" res
  res=$(jq -c "$FILL_IDS" "$file" 2>&1) || die "$step" "could not fill ids: $res"
  jq '.doc' <<<"$res" | write_atomic "$file" || die "$step" "could not write $file"
  local assigned unassigned
  assigned=$(jq -c '.assigned' <<<"$res")
  unassigned=$(jq -c '.unassigned' <<<"$res")
  if ! validate "$file" >/dev/null; then
    jq -c --argjson a "$assigned" --argjson u "$unassigned" --arg out "$file" '
      {status:"error", step:"validate", out:$out, assigned:$a,
       errors: (.errors + [$u[] | "item \(tojson) has no id and no pr: give it an id such as {repo}-{short-name}"])}' \
      <<<"$(jq -c "$VALIDATE" "$file")"
    exit 1
  fi
  jq -c --argjson a "$assigned" --arg out "$file" '{status:"ok", out:$out, assigned:$a} + .summary + {warnings}' <<<"$CHECK_RESULT"
}

cmd_ids() {
  require_items
  fill_and_report "$ITEMS" "ids"
}

cmd_assemble() {
  [[ -n "$PAGE_FILE" ]] || die "parse_args" "--page is required: the synthesis (everything but the items)"
  [[ -f "$PAGE_FILE" ]] || die "parse_args" "page file not found: $PAGE_FILE"
  [[ ${#STUDY_FILES[@]} -gt 0 ]] || die "parse_args" "at least one --study file is required"
  [[ -n "$OUT" ]] || die "parse_args" "--out is required"
  if [[ -e "$OUT" && $FORCE -ne 1 ]]; then
    die "assemble" "$OUT already exists. Its ids are the page's db keys: edit it and run ids instead, or pass --force before the first publish"
  fi
  jq -e 'type == "object" and ((has("items") | not) or (.items == []))' "$PAGE_FILE" >/dev/null 2>&1 \
    || die "assemble" "page file must be a JSON object without items: $PAGE_FILE"
  local f
  for f in "${STUDY_FILES[@]}"; do
    [[ -f "$f" ]] || die "parse_args" "study file not found: $f"
    jq -e 'type == "array" or (type == "object" and (.items | type) == "array")' "$f" >/dev/null 2>&1 \
      || die "assemble" "study file must be an array of items, or {\"items\": [...]}: $f"
  done
  jq -s '.[0] + {items: ([.[1:][] | if type == "array" then . else .items end] | add // [])}' \
    "$PAGE_FILE" "${STUDY_FILES[@]}" | write_atomic "$OUT" || die "assemble" "could not write $OUT"
  fill_and_report "$OUT" "assemble"
}

# ---------------------------------------------------------------------------
# The page's items as data: the envelope in docs/decision-pages.md. Items go in
# page order (repo tab by tab), one per change, with the three decision
# buttons as choices. A change with a blocker recommends Hold until it's
# resolved; the others carry no recommendation: the verdict speaks for the
# release as a whole. Results, ticks and decisions never go in here.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
ENVELOPE='
def text: if type == "string" and length > 0 then . else null end;
def CHOICES: [ {value: "ship", "label": "OK to ship", hint: null},
               {value: "question", "label": "Question", hint: null},
               {value: "hold", "label": "Hold", hint: null} ];
.items as $all
| {
    contract: "decision-page/1",
    surface: "crow-release-review",
    title: .title,
    run_id: $run_id,
    run_at: $run_at,
    page_url: (if $url == "" then null else $url end),
    items: [ .repos[] | .id as $r | $all[] | select(.repo == $r) | select((.shipped_in // null) == null)
      | { id, title,
          summary: (.fixes | text),
          recommend: (if (.blocker | text) != null then {choice: "hold", text: "Hold", why: .blocker} else null end),
          risk: {level: .risk_level, text: (.risk | text)},
          choices: CHOICES,
          evidence: [],
          url: (.url | text),
          group: $r } ]
  }
'

# abs_path <path>: the path made absolute when its folder exists, else as given.
abs_path() {
  local d
  d=$(cd "$(dirname "$1")" 2>/dev/null && pwd) || { printf '%s' "$1"; return; }
  printf '%s/%s' "$d" "$(basename "$1")"
}

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

check_now() {
  [[ -z "$NOW" || "$NOW" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|[+-][0-9]{2}:?[0-9]{2})$ ]] \
    || die "parse_args" "--now must be an ISO 8601 time, such as 2026-12-11T08:30:00Z: $NOW"
  [[ -n "$NOW" ]] || NOW=$(now_iso)
}

cmd_build() {
  require_items
  [[ -n "$OUT" ]] || die "parse_args" "--out is required"
  [[ -f "$TEMPLATE" ]] || die "build" "page template not found: $TEMPLATE"
  check_now
  local n marker
  for marker in "__RELEASE_DATA__" "<title>__RELEASE_TITLE__</title>"; do
    n=$(grep -cxF -- "$marker" "$TEMPLATE")
    [[ "$n" == "1" ]] || die "build" "template must have exactly one line \"$marker\" (found $n): $TEMPLATE"
  done
  if [[ -n "$URL_FILE" ]]; then
    [[ -z "$URL" ]] || die "parse_args" "pass --url or --url-file, not both"
    # A missing file is the first publish: there is no URL yet.
    if [[ -f "$URL_FILE" ]]; then URL=$(head -n 1 "$URL_FILE" | tr -d '[:space:]'); fi
  fi
  if [[ -n "$URL" && ! "$URL" =~ ^https?://[^[:space:]]+$ ]]; then
    die "parse_args" "--url must be an http(s) URL: $URL"
  fi
  validate "$ITEMS" || exit 1

  local out_dir
  out_dir=$(dirname "$OUT")
  mkdir -p "$out_dir" || die "build" "cannot create $out_dir"
  out_dir=$(cd "$out_dir" && pwd) || die "build" "cannot read $out_dir"
  [[ -n "$ITEMS_OUT" ]] || ITEMS_OUT="$out_dir/published/items.json"
  if [[ "$(abs_path "$ITEMS_OUT")" == "$(abs_path "$ITEMS")" || "$(abs_path "$ITEMS_OUT")" == "$(abs_path "$OUT")" ]]; then
    die "parse_args" "--items-out must not be the items file or the page: $ITEMS_OUT"
  fi

  # Everything is computed before anything is written, so a failure leaves
  # the last good page and items in place.
  # Every `<` in the JSON becomes <, so no text can close the data
  # <script> block (`</script>`) or open a comment (`<!--`); JSON.parse
  # turns it back into `<`.
  local data title envelope
  data=$(jq -c --arg url "$URL" 'if $url != "" then .url = $url else . end' "$ITEMS" | sed 's/</\\u003c/g') \
    || die "build" "could not serialize $ITEMS"
  title=$(jq -r '.title | @html' "$ITEMS") || die "build" "could not read the title"
  envelope=$(jq --arg run_id "$(basename "$out_dir")" --arg run_at "$NOW" --arg url "$URL" "$ENVELOPE" "$ITEMS" 2>&1) \
    || die "build" "could not write the items as data: $envelope"

  {
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        "__RELEASE_DATA__") printf '%s\n' "$data" ;;
        "<title>__RELEASE_TITLE__</title>") printf '<title>%s</title>\n' "$title" ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$TEMPLATE"
  } | write_atomic "$OUT" || die "build" "could not write the page to $OUT"
  printf '%s\n' "$envelope" | write_atomic "$ITEMS_OUT" || die "build" "could not write the items as data to $ITEMS_OUT"

  jq -c --arg out "$OUT" --arg url "$URL" --arg items_out "$ITEMS_OUT" --argjson bytes "$(wc -c < "$OUT" | tr -d ' ')" \
    '{status:"ok", out:$out, url:(if $url == "" then null else $url end), items_out:$items_out, bytes:$bytes} + .summary + {warnings}' <<<"$CHECK_RESULT"
}

# ---------------------------------------------------------------------------
# Read-back. The collections arrive as `ArtifactData list` wrote them with
# out_dir (<dir>/<collection>/<doc_id>.json, bare bodies), or as one JSON file
# per collection (an array of docs, an {id: doc} map, or the inline list
# output: one {id, data, version} per line).
#
# A decision doc has the decision-page shape {status, note, by, at, ticket,
# result} (docs/decision-pages.md). The `seen` collection, written only by
# Claude with each result, holds {at}: the decision's `at` it acted on, as
# /my-follow-ups does. A page published before #1710 wrote
# {value, at} there and kept the note in a `notes` collection as {text, at};
# both still read back. A doc's `status` wins over its `value`, and its `note`
# over a `notes` doc, as soon as the key is there (a viewer who cleared one
# wrote null or "").

load_docs() { # load_docs <path> → [{id, raw, unreadable?}]
  local path="$1"
  if [[ -z "$path" || ! -e "$path" ]]; then
    printf '[]'
  elif [[ -d "$path" ]]; then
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
  else
    jq -cs '
      def doc: if type == "object" then {id: ((.id // .doc_id // .docId) | if type == "string" then . else null end), raw: .}
               else {id: null, raw: .} end;
      if length == 1 and (.[0] | type) == "array" then .[0] | map(doc)
      elif length == 1 and (.[0] | type) == "object" and ((.[0] | has("id") and has("data")) | not) then
        .[0] | to_entries | map({id: .key, raw: .value})
      else map(doc) end' "$path" 2>/dev/null \
      || die "readback" "not JSON (an array, an {id: doc} map, or one doc per line): $path"
  fi
}

# shellcheck disable=SC2016
READBACK="$COMMON"'
def CHECK_STATUSES: ["pass","fail",""];
def DECISION_STATUSES: ["ship","question","hold"];
def LEGACY_VALUES: ["ship","question","hold",""];
def body: if type == "object" and (.data | type) == "object" then .data else . end;
def version: if type == "object" and (.version | type) == "number" then .version else null end;
def str_or($d): if type == "string" then . else $d end;
def norm($c):
  [ $docs[$c][] | select(.id != null) | . as $d | ($d.raw | body) as $b
    | { id: $d.id, version: ($d.raw | version), unreadable: ($d.unreadable // false),
        ok: ($b | type == "object"), b: (if ($b | type) == "object" then $b else {} end) } ];
def bad($c; $f; $v; $p): {collection: $c, id, field: $f, value: $v, problem: $p};
def shape($c):
  if .unreadable then bad($c; "doc"; null; "file is not valid JSON")
  elif (.ok | not) then bad($c; "doc"; null; "doc is not an object")
  else empty end;
def by_id: reduce .[] as $d ({}; .[$d.id] = $d);
def owner: if (.by | type) != "string" or .by == "" then null
           elif (.by | ascii_downcase | startswith("agent")) then "agent" else "viewer" end;
def final_result: type == "string" and length > 0 and (startswith("Pending:") | not);

($items[0]) as $page
| [$page.repos[] | .id] as $repo_ids
| [ $page.items[] | . as $it | list_of("test_steps")[]
    | { id, item: $it.id, repo: $it.repo, step, how, expect, needs,
        when: (.when // null), baseline: (.baseline // null), optional: (.optional == true),
        shipped_in: ($it.shipped_in // null) } ] as $steps
| ($steps | map(.id)) as $sids
| ($page.items | map(.id)) as $iids
| ($page | list_of("runbook") | map(.id)) as $rbids
| ([($page.retired // [])[] | select(type == "string") | {key: ., value: true}] | from_entries) as $retired
| (norm("checks")) as $chk
| (norm("decisions")) as $dec
| (norm("notes")) as $nts
| (norm("runbook")) as $rbk
| (norm("seen")) as $sen
| def clean_check:
    { status: (.b.status | if type == "string" and member(CHECK_STATUSES) then . else "" end),
      note: (.b.note | str_or("")), by: (.b.by | str_or(null)), at: (.b.at | str_or(null)), version };
  def clean_decision:
    (.b | has("status")) as $new
    | { status: ((if $new then .b.status else .b.value end) | if type == "string" and member(DECISION_STATUSES) then . else null end),
        has_note: (.b | has("note")),
        note: (.b.note | str_or("")),
        by: (.b.by | str_or(null)), at: (.b.at | str_or(null)),
        ticket: (.b.ticket | if is_url then . else null end),
        result: (.b.result | str_or(null)),
        legacy: ($new | not), version };
  def clean_note: { text: (.b.text | str_or("")), at: (.b.at | str_or(null)), version };
  def clean_runbook: { done: (.b.done == true), at: (.b.at | str_or(null)), by: (.b.by | str_or(null)), version };
  def clean_seen: { at: (.b.at | str_or(null)), version };
  # A doc on an id the page retired (advance, for a change that shipped;
  # retire, for one the operator says shipped or a runbook step that is done):
  # the record of that release, not an orphan. A step id is {item id}-{n}.
  # Anything else that left the page is an orphan, to be mentioned.
  def is_retired($c):
    if $c == "checks" then (sub("-[0-9]+$"; "") as $iid | $retired[$iid] == true)
    else $retired[.] == true end;
  ($chk | by_id) as $cmap
| ($dec | by_id) as $dmap
| ($nts | by_id) as $nmap
| ($rbk | by_id) as $rmap
| ($sen | by_id) as $smap
| [ ($chk[] | shape("checks")),
    ($chk[] | select(.ok) | select(.b.status != null and ((.b.status | type) != "string" or (.b.status | member(CHECK_STATUSES) | not)))
     | bad("checks"; "status"; .b.status; "not pass, fail or empty; read as not run")),
    ($chk[] | select(.ok) | select(.b.note != null and (.b.note | type) != "string") | bad("checks"; "note"; .b.note; "not a string; ignored")),
    ($chk[] | select(.ok) | select(.b.by != null and (.b.by | type) != "string") | bad("checks"; "by"; .b.by; "not a string; ignored")),
    ($dec[] | shape("decisions")),
    ($dec[] | select(.ok) | select(.b | has("status")) | select(.b.status != null and ((.b.status | type) != "string" or (.b.status | member(DECISION_STATUSES) | not)))
     | bad("decisions"; "status"; .b.status; "not ship, question, hold or null; read as no decision")),
    ($dec[] | select(.ok) | select(.b | has("status") | not) | select(.b.value != null and ((.b.value | type) != "string" or (.b.value | member(LEGACY_VALUES) | not)))
     | bad("decisions"; "value"; .b.value; "not ship, question, hold or empty; read as no decision")),
    ($dec[] | select(.ok) | select(.b.note != null and (.b.note | type) != "string") | bad("decisions"; "note"; .b.note; "not a string; ignored")),
    ($dec[] | select(.ok) | select(.b.ticket != null and (.b.ticket | is_url | not)) | bad("decisions"; "ticket"; .b.ticket; "not an http(s) URL; ignored")),
    ($dec[] | select(.ok) | select(.b.result != null and (.b.result | type) != "string") | bad("decisions"; "result"; .b.result; "not a string; ignored")),
    ($nts[] | shape("notes")),
    ($nts[] | select(.ok) | select(.b.text != null and (.b.text | type) != "string") | bad("notes"; "text"; .b.text; "not a string; ignored")),
    ($rbk[] | shape("runbook")),
    ($rbk[] | select(.ok) | select(.b.done != null and (.b.done | type) != "boolean") | bad("runbook"; "done"; .b.done; "not true or false; read as not done")),
    ($sen[] | shape("seen")),
    ($sen[] | select(.ok) | select(.b.at != null and (.b.at | type) != "string") | bad("seen"; "at"; .b.at; "not a string; ignored"))
  ] as $invalid
| [ $steps[] | . as $s
    | ($cmap[$s.id] // null) as $d
    | $s + (if $d != null and $d.ok then ($d | clean_check) + {exists: true}
            else {status: "", note: "", by: null, at: null, version: ($d.version // null), exists: ($d != null)} end)
    | . + {owner: owner}
    | . + {agent_may_write: ((.exists | not) or .owner == "agent" or (.status == "" and .note == ""))}
    # How Claude records a result here: set creates (no pin), update needs
    # if_version, leave means a person set it. out_dir files carry no version,
    # so an update with version null takes its pin from the list result.
    | . + {write: (if (.exists | not) then "set" elif .agent_may_write then "update" else "leave" end)} ] as $rows
| def in_repo: if $repo == "" then true else .repo == $repo end;
  def brief: {id, item, repo, step, needs, status, note, by, at, version, owner, write};
  [ $page.items[] | . as $it
    | ($dmap[$it.id] // null) as $d | ($nmap[$it.id] // null) as $n | ($smap[$it.id] // null) as $sn
    | (if $d != null and $d.ok then ($d | clean_decision) else null end) as $dc
    | (if $n != null and $n.ok then ($n | clean_note) else null end) as $nc
    | [$rows[] | select(.item == $it.id)] as $mine
    | { id: $it.id, repo: $it.repo, pr: ($it.pr // null), title: $it.title, risk_level: $it.risk_level,
        added: ($it.added // null), shipped_in: ($it.shipped_in // null),
        decision: ($dc.status // ""),
        decision_version: ($d.version // null),
        decision_exists: ($d != null),
        note: (if $dc != null and $dc.has_note then $dc.note elif $nc != null then $nc.text else "" end),
        note_at: (if $dc != null and $dc.has_note then $dc.at elif $nc != null then $nc.at else null end),
        by: ($dc.by // null), at: ($dc.at // null),
        ticket: ($dc.ticket // null), result: ($dc.result // null),
        seen: (if $sn != null and $sn.ok then ($sn | clean_seen).at else null end),
        seen_exists: ($sn != null), seen_version: ($sn.version // null),
        legacy: (($dc != null and $dc.legacy) or ($nc != null and ($dc == null or ($dc.has_note | not)))),
        pass: ([$mine[] | select(.status == "pass")] | length),
        fail: ([$mine[] | select(.status == "fail")] | length),
        pending: ([$mine[] | select(.status == "")] | length) } ] as $irows
# Waiting on Claude: a Question, a Hold or a note, with no final result, or
# with one the operator has changed since (the page lives for days). The page
# writes a new `at` on every change, and Claude writes the `at` it acted on to
# the seen doc of the item with each result, so a decision whose `at` is no
# longer its seen `at` is a follow-up. No seen doc reads as nothing new. An
# OK to ship with no note needs nothing, and the decision on a shipped change
# is the record of its release. Claude writes only ticket and result on the
# decision doc: an update pinned to its version, or, for a note an older page
# kept in `notes` with no decision doc yet, a set that carries that note.
| [ $irows[] | select(.shipped_in == null) ] as $cur
| [ $cur[] | select(.decision == "question" or .decision == "hold" or .note != "")
    | (if .decision_exists then .at else .note_at end) as $acted
    | ((.result | final_result) and (.seen | type) == "string" and $acted != .seen) as $follow_up
    | select((.result | final_result | not) or $follow_up)
    | {id, repo, title, decision, note, ticket, result, at: $acted, follow_up: $follow_up, version: .decision_version,
       write: (if .decision_exists then "update" else "set" end),
       base: (if .decision_exists then null else {status: null, note: .note, by: null, at: .note_at} end),
       seen, seen_version, seen_write: (if .seen_exists then "update" else "set" end)} ] as $to_act
| [ $page | list_of("runbook")[] | . as $r | ($rmap[$r.id] // null) as $d
    | {id: $r.id, phase: $r.phase, action: $r.action}
      + (if $d != null and $d.ok then ($d | clean_runbook) else {done: false, at: null, by: null, version: ($d.version // null)} end)
      + {exists: ($d != null)}
    | . + {owner: owner}
    # The same write modes as a check. Claude may tick a step it ran: a new
    # doc, its own tick, or an empty doc. A tick or untick by a person is left.
    | . + {agent_may_write: ((.exists | not) or .owner == "agent" or (.done == false and .owner == null))}
    | . + {write: (if (.exists | not) then "set" elif .agent_may_write then "update" else "leave" end)} ] as $rb
| {
    status: "ok",
    title: $page.title,
    url: ($page.url // null),
    checked_at: ($page.checked_at // null),
    repo: (if $repo == "" then null else $repo end),
    counts: {
      items: ($cur | length),
      shipped: ([$irows[] | select(.shipped_in != null)] | length),
      steps: ($rows | length),
      pass: ([$rows[] | select(.status == "pass")] | length),
      fail: ([$rows[] | select(.status == "fail")] | length),
      pending: ([$rows[] | select(.status == "")] | length),
      noted: ([$rows[] | select(.status == "" and .note != "")] | length),
      set_by_people: ([$rows[] | select(.owner == "viewer" and .status != "")] | length),
      ship: ([$cur[] | select(.decision == "ship")] | length),
      question: ([$cur[] | select(.decision == "question")] | length),
      hold: ([$cur[] | select(.decision == "hold")] | length),
      undecided: ([$cur[] | select(.decision == "")] | length),
      notes: ([$cur[] | select(.note != "")] | length),
      to_act: ($to_act | length),
      runbook_done: ([$rb[] | select(.done)] | length),
      runbook_total: ($rb | length)
    },
    repos: [ $page.repos[] | .id as $r | [$rows[] | select(.repo == $r)] as $rs | [$cur[] | select(.repo == $r)] as $is
             | {id: $r, name, items: ($is | length), steps: ($rs | length),
                pass: ([$rs[] | select(.status == "pass")] | length),
                fail: ([$rs[] | select(.status == "fail")] | length),
                pending: ([$rs[] | select(.status == "")] | length),
                hold: ([$is[] | select(.decision == "hold")] | length)} ],
    failed: [ $rows[] | select(.status == "fail") | brief ],
    passed: [ $rows[] | select(.status == "pass") | brief ],
    to_run: [ $rows[] | select(in_repo) | select(.status == "" and (.needs == "agent" or .needs == "agent+aws") and (.optional | not))
              | {id, item, repo, step, how, expect, needs, when, baseline, note, shipped_in, exists, version, agent_may_write, write} ],
    to_act: $to_act,
    pins_needed: ([ $rows[] | select(in_repo) | select(.write == "update" and .version == null) | {collection: "checks", id} ]
                  + [ $rb[] | select(.write == "update" and .version == null) | {collection: "runbook", id} ]
                  + [ $to_act[] | select(.write == "update" and .version == null) | {collection: "decisions", id} ]
                  + [ $to_act[] | select(.seen_write == "update" and .seen_version == null) | {collection: "seen", id} ]),
    for_people: [ $rows[] | select(in_repo) | select(.status == "" and (.needs == "human" or .needs == "agent+staff")) | {id, item, repo, step, needs, when, shipped_in} ],
    baselines_needed: [ $rows[] | select(in_repo) | select(.shipped_in == null and .baseline != null and .status == "" and .note == "") | {id, item, repo, step, baseline, needs} ],
    time_gated: [ $rows[] | select(in_repo) | select(.when != null and .status == "") | {id, item, repo, step, when, needs, shipped_in} ],
    # A shipped change stays on the page while its tests run. Once every step
    # that is not optional has a result and none failed, it is verified:
    # retire it. A failed step keeps it on the page, listed apart, until the
    # operator decides: the worst outcome of a release must not retire quietly.
    verified: [ $irows[] | select(.shipped_in != null) | . as $i | select(in_repo)
                | [ $rows[] | select(.item == $i.id) ] as $mine
                | select(all($mine[]; .optional or .status != "") and all($mine[]; .status != "fail"))
                | {id, repo, shipped_in} ],
    failed_after_release: [ $irows[] | select(.shipped_in != null) | . as $i | select(in_repo)
                | [ $rows[] | select(.item == $i.id and .status == "fail") | .id ] as $f
                | select(($f | length) > 0) | {id, repo, shipped_in, failed: $f, ticket} ],
    decisions: {
      ship: [$cur[] | select(.decision == "ship") | .id],
      question: [$cur[] | select(.decision == "question") | .id],
      hold: [$cur[] | select(.decision == "hold") | .id],
      undecided: [$cur[] | select(.decision == "") | .id]
    },
    notes: [ $cur[] | select(.note != "") | {id, repo, title, decision, text: .note, at: .note_at, ticket, result} ],
    runbook: {
      done: ([$rb[] | select(.done)] | length),
      total: ($rb | length),
      next: ([$rb[] | select(.done | not) | {id, phase, action}] | first // null),
      steps: $rb
    },
    orphans: (
      [ $chk[] | select(.ok) | select(.id | member($sids) | not) | select(.id | is_retired("checks") | not) | {collection: "checks", id} + (clean_check | del(.version)) ]
      + [ $dec[] | select(.ok) | select(.id | member($iids) | not) | select(.id | is_retired("decisions") | not)
          | {collection: "decisions", id} + (clean_decision | del(.version, .has_note)) ]
      + [ $nts[] | select(.ok) | select(.id | member($iids) | not) | select(.id | is_retired("notes") | not) | {collection: "notes", id} + (clean_note | del(.version)) ]
      + [ $rbk[] | select(.ok) | select(.id | member($rbids) | not) | select(.id | is_retired("runbook") | not) | {collection: "runbook", id} + (clean_runbook | del(.version)) ]
      + [ $sen[] | select(.ok) | select(.id | member($iids) | not) | select(.id | is_retired("seen") | not) | {collection: "seen", id} + (clean_seen | del(.version)) ]
    ),
    retired: {
      checks: ([ $chk[] | select(.id | member($sids) | not) | select(.id | is_retired("checks")) ] | length),
      decisions: ([ $dec[] | select(.id | member($iids) | not) | select(.id | is_retired("decisions")) ] | length),
      notes: ([ $nts[] | select(.id | member($iids) | not) | select(.id | is_retired("notes")) ] | length),
      runbook: ([ $rbk[] | select(.id | member($rbids) | not) | select(.id | is_retired("runbook")) ] | length),
      seen: ([ $sen[] | select(.id | member($iids) | not) | select(.id | is_retired("seen")) ] | length)
    },
    legacy: ([ $irows[] | select(.legacy) ] | length),
    invalid: $invalid,
    items: $irows,
    steps: [ $rows[] | brief ]
  }
'

# Runs READBACK over $DATA_DIR (or an empty set) and prints the result.
readback_json() {
  local d chk dec nts rbk sen
  d="$DATA_DIR"
  chk=$(load_docs "${d:+$d/checks}") || { printf '%s\n' "$chk"; exit 2; }
  dec=$(load_docs "${d:+$d/decisions}") || { printf '%s\n' "$dec"; exit 2; }
  nts=$(load_docs "${d:+$d/notes}") || { printf '%s\n' "$nts"; exit 2; }
  rbk=$(load_docs "${d:+$d/runbook}") || { printf '%s\n' "$rbk"; exit 2; }
  sen=$(load_docs "${d:+$d/seen}") || { printf '%s\n' "$sen"; exit 2; }
  local out
  work_dir
  printf '%s\n' "$chk" > "$WORK/checks.json"
  printf '%s\n' "$dec" > "$WORK/decisions.json"
  printf '%s\n' "$nts" > "$WORK/notes.json"
  printf '%s\n' "$rbk" > "$WORK/runbook.json"
  printf '%s\n' "$sen" > "$WORK/seen.json"
  if ! jq -cn --slurpfile c "$WORK/checks.json" --slurpfile d "$WORK/decisions.json" \
         --slurpfile n "$WORK/notes.json" --slurpfile r "$WORK/runbook.json" --slurpfile s "$WORK/seen.json" \
         '{checks: $c[0], decisions: $d[0], notes: $n[0], runbook: $r[0], seen: $s[0]}' > "$WORK/docs.json" 2>/dev/null; then
    die "readback" "could not read the docs in $DATA_DIR"
  fi
  out=$(jq -cn --slurpfile items "$ITEMS" --slurpfile docs_ "$WORK/docs.json" --arg repo "$FILTER_REPO" \
          '$docs_[0] as $docs | '"$READBACK" 2>&1) \
    || die "readback" "readback filter failed: $out"
  printf '%s\n' "$out"
}

check_data_dir() {
  [[ -n "$DATA_DIR" ]] || return 0
  [[ -d "$DATA_DIR" ]] || die "parse_args" "data directory not found: $DATA_DIR"
  local c found=0
  for c in checks decisions notes runbook seen; do [[ -e "$DATA_DIR/$c" ]] && found=1; done
  # An empty directory is a fresh page with nothing saved yet; anything else
  # that has none of the collections is probably the wrong directory.
  if [[ $found -eq 0 && -n "$(ls -A "$DATA_DIR" 2>/dev/null)" ]]; then
    die "parse_args" "$DATA_DIR has none of checks/, decisions/, notes/ or runbook/: pass the out_dir you gave ArtifactData list"
  fi
}

cmd_readback() {
  require_items
  [[ -n "$DATA_DIR" ]] || die "parse_args" "--data is required: the out_dir ArtifactData list wrote to"
  check_data_dir
  validate "$ITEMS" >/dev/null || die "readback" "items file fails validation; run check and fix it before reading back"
  if [[ -n "$FILTER_REPO" ]]; then
    jq -e --arg r "$FILTER_REPO" '[.repos[].id | select(. == $r)] | length > 0' "$ITEMS" >/dev/null \
      || die "parse_args" "--repo $FILTER_REPO is not one of the page's repos[].id"
  fi
  readback_json
}

# ---------------------------------------------------------------------------
# The Markdown report: the same content as the page, for a Manager without
# the Artifact tool. With --data it carries the saved state too.
# shellcheck disable=SC2016
REPORT='
def RISK_WORD: {"high": "High", "medium": "Medium", "low": "Low"};
def STATE_WORD: {"done": "Done", "running": "In progress", "waiting": "Waiting", "held": "Held"};
def DECISION_WORD: {"ship": "OK to ship", "question": "Question", "hold": "Hold"};
def list_of($k): if (.[$k] | type) == "array" then .[$k] else [] end;
def oneline: tostring | gsub("[\r\n]+"; " ");
def bullets: map("- " + oneline);
def section($h; $lines): if ($lines | length) == 0 then [] else ["", "## " + $h, ""] + $lines end;
def link: if (.url // null) != null then " (" + .url + ")" else "" end;
def fence($ind; $s): (["```"] + ($s | split("\n")) + ["```"]) | map($ind + .);

($items[0]) as $p
| $state as $st
| (reduce $st.steps[] as $s ({}; .[$s.id] = $s)) as $sx
| (reduce $st.items[] as $i ({}; .[$i.id] = $i)) as $ix
| (reduce $st.runbook.steps[] as $r ({}; .[$r.id] = $r)) as $rx
| def ref: (if (."label" // null) != null then ."label" else .repo end) + (if (.pr // null) != null then " #\(.pr)" else "" end);
  def step_line:
    ($sx[.id] // {status: "", note: ""}) as $s
    | ["- [" + (if $s.status == "pass" then "x" else " " end) + "] **" + (.step | oneline) + "** (`" + .needs + "`, `" + .id + "`)"
        + (if $s.status == "fail" then " — **FAILED**" else "" end)
        + (if .optional == true then " — optional" else "" end),
       "  How: " + (.how | oneline),
       "  Expect: " + (.expect | oneline)]
    + (if (.baseline // null) != null then ["  Before the deploy, capture: " + (.baseline | oneline)] else [] end)
    + (if (.when // null) != null then ["  When: " + (.when | oneline)] else [] end)
    + (if $s.note != "" then ["  " + (if $s.status == "" then "Note" else "Evidence" end) + (if $s.by == "agent" then " (agent)" else "" end) + ": " + ($s.note | oneline)] else [] end);
  def item_md:
    ($ix[.id] // {decision: "", note: ""}) as $i
    | ["", "### " + ref + ": " + (.title | oneline),
       "",
       "**" + RISK_WORD[.risk_level] + " risk** · " + (.category | oneline)
         + (if .not_merged == true then " · not merged" else "" end)
         + (if (.blocker // null) != null then " · **blocker**" else "" end)
         + (if (.added // null) != null then " · added " + .added else "" end)
         + (if $i.decision != "" then " · decision: **" + DECISION_WORD[$i.decision] + "**" else "" end),
       "",
       "- **Who notices:** " + (.audience | oneline) + link,
       "- **Before:** " + (.before | oneline),
       "- **After:** " + (.after | oneline),
       "- **Fixes:** " + (.fixes | oneline),
       "- **Pros:** " + (.pros | map(oneline) | join("; ")),
       "- **Cons:** " + (.cons | map(oneline) | join("; ")),
       "- **Deploy risk:** " + (.risk | oneline)]
    + (if (.blocker // null) != null then ["- **Must resolve before release:** " + (.blocker | oneline)] else [] end)
    + (if (list_of("deploy_prereqs") | length) > 0 then ["- **Operator steps:** " + (.deploy_prereqs | map(oneline) | join("; "))] else [] end)
    + (if (list_of("questions") | length) > 0 then ["- **Open questions:** " + (.questions | map(oneline) | join("; "))] else [] end)
    + (if $i.note != "" then ["- **Note on the page:** " + ($i.note | oneline)] else [] end)
    + (if ($i.result // null) != null then ["- **Claude:** " + ($i.result | oneline)] else [] end)
    + (if ($i.ticket // null) != null then ["- **Ticket:** " + $i.ticket] else [] end)
    + (if (list_of("test_steps") | length) > 0 then ["", "Test steps:", ""] + [.test_steps[] | step_line[]]
       else ["", "_No production test needed for this change._"] end);
  def runbook_md:
    [ $p | list_of("runbook") | to_entries[] | .key as $k | .value
      | ($rx[.id] // {done: false}) as $r
      | ["\($k + 1). [" + (if $r.done then "x" else " " end) + "] **" + (.phase | oneline) + ": " + (.action | oneline) + "** (`" + .id + "`)"]
        + (if (.why // null) != null then ["   " + (.why | oneline)] else [] end)
        + (if (.cmd // null) != null then fence("   "; .cmd) else [] end) ]
    | add // [];

  (["# " + ($p.heading // $p.title | oneline), ""]
   + ["_Release review" + (if ($p.generated // null) != null then " · prepared " + $p.generated else "" end)
      + (if ($p.url // null) != null then " · " + $p.url else "" end) + "_", ""]
   + (if ($p.checked_at // null) != null then ["**As of " + $p.checked_at + ":** " + ($p.check_note // "checked." | oneline), ""] else [] end)
   + [$p.repos[] | "- **" + (.name | oneline) + "**: " + .from + " → " + .to + (if (.count_label // null) != null then " · " + (.count_label | oneline) else "" end)]
   + ["", "Steps: \($st.counts.pass) passed · \($st.counts.fail) failed · \($st.counts.pending) not run of \($st.counts.steps). Decisions: \($st.counts.ship + $st.counts.question + $st.counts.hold) of \($st.counts.items). Runbook: \($st.runbook.done) of \($st.runbook.total) done."]
   + ["", "## Verdict: " + RISK_WORD[$p.verdict.level] + " risk", "", "**" + ($p.verdict.headline | oneline) + "**", ""]
   + ($p.verdict.paragraphs | map(., "") | .[:-1])
   + section("Release progress"; [$p | list_of("progress")[] | "- **" + STATE_WORD[.state] + ":** " + (."label" | oneline) + (if (.text // null) != null then ". " + (.text | oneline) else "" end) + link])
   + section("Found during the release (not caused by it)"; [$p | list_of("findings")[] | "- **" + (if (.tag // null) != null then .tag + ": " else "" end) + (.title | oneline) + "** " + (.why | oneline) + (if (.action // null) != null then " **Action:** " + (.action | oneline) else "" end) + link])
   + section("Fix these before you tag"; (if ($p | list_of("blockers") | length) == 0 then ["No blockers found."]
       else [$p.blockers[] | "- **" + (if .soft == true then "Do first" else "Blocker" end) + ": " + (.title | oneline) + "** " + (.why | oneline) + (if (.action // null) != null then " **Action:** " + (.action | oneline) else "" end) + link] end))
   + section("Biggest risks"; $p | list_of("top_risks") | bullets)
   + section("What users will notice"; $p | list_of("user_visible") | bullets)
   + section("Checked and not blocking"; $p | list_of("cleared") | bullets)
   + ([ $p.repos[] | . as $r
        | ["", "## " + (.name | oneline) + ": " + .from + " → " + .to, ""]
          + (list_of("how") | map(., "") )
          + (if (.live // null) != null then ["What is live: `" + (.live | oneline) + "`"] else [] end)
          + ([$p.items[] | select(.repo == $r.id) | item_md[]]) ] | add // [])
   + section("Release runbook"; ($p | list_of("runbook_intro") | map(., "")) + runbook_md)
   + section("Deploy order"; $p | list_of("deploy_order") | bullets)
   + section("What goes wrong if the order slips"; $p | list_of("ordering_risks") | bullets)
   + section("Rollback"; [$p | list_of("rollback")[] | ["- " + (if (.repo // null) != null then "**" + .repo + ":** " else "" end) + (.text | oneline)] + (if (.cmd // null) != null then fence("  "; .cmd) else [] end)] | add // [])
   + section("Method"; $p | list_of("method") | bullets)
  ) | join("\n")
'

cmd_report() {
  require_items
  check_data_dir
  validate "$ITEMS" >/dev/null || die "report" "items file fails validation; run check and fix it first"
  local state out
  state=$(readback_json) || { printf '%s\n' "$state"; exit 2; }
  work_dir
  printf '%s\n' "$state" > "$WORK/state.json"
  out=$(jq -rn --slurpfile items "$ITEMS" --slurpfile state_ "$WORK/state.json" '$state_[0] as $state | '"$REPORT" 2>&1) \
    || die "report" "report filter failed: $out"
  if [[ -n "$OUT" ]]; then
    printf '%s\n' "$out" | write_atomic "$OUT" || die "report" "could not write $OUT"
    jq -cn --arg out "$OUT" --argjson lines "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" '{status:"ok", out:$out, lines:$lines}'
  else
    printf '%s\n' "$out"
  fi
}

# ---------------------------------------------------------------------------
# The daily check (#1710). One dossier per slug stays on one URL: each check
# scopes every repo again, with --studied = the head the page last studied,
# and compares. Nothing moved: advance only stamps checked_at and check_note,
# the page's "as of" line. Something moved: the new PRs and direct commits are
# studied, and advance adds their items, retires the items that shipped in a
# release (their ids go to `retired`, so their docs read back as the record of
# that release, never as orphans), and moves each repo to its new head.
#
# A PR is matched to an item by its URL, or by {the tab's repo}#{pr}. A PR is
# new when no item has it and the page hadn't studied it (scope --studied). An
# item is out of range when its PR is in neither the merged nor the open PRs
# of its repo's range any more; when that repo released (its range now starts
# at a different commit), its out-of-range items shipped.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
MOVED='
def lc: ascii_downcase;
def nonempty_str: type == "string" and length > 0;
def pr_url_key:
  if type == "string" then ((capture("^https?://github[.]com/(?<o>[^/]+)/(?<n>[^/]+)/pull/(?<p>[0-9]+)") | "\(.o)/\(.n)#\(.p)" | lc)? // null)
  else null end;
def plural($n; $w): "\($n) \($w)" + (if $n == 1 then "" else "s" end);
def next_version:
  if type == "string" and test("^v?[0-9]+[.][0-9]+[.][0-9]+$")
  then capture("^(?<p>v?)(?<a>[0-9]+)[.](?<b>[0-9]+)[.](?<c>[0-9]+)$") | "\(.p)\(.a).\(.b).\((.c | tonumber) + 1)"
  else null end;
def flagged: (.studied // false) == true;
def set_of: map({key: ., value: true}) | from_entries;
# A full commit sha (the input) is known when an item sha, which may be short,
# is a prefix of it.
def sha_known($prefixes): lc as $s | any($prefixes[]; . as $p | $s | startswith($p));
# An item sha (the input, 7 to 40 hex digits) is in a range when one of the
# full shas of the range starts with it.
def sha_in($fulls): lc as $p | any($fulls[]; startswith($p));

($items[0]) as $page
| ($now[0:10]) as $today
| ($page.repos | map({key: .id, value: .}) | from_entries) as $tabs
| def tab_repo($id): ($tabs[$id].repo // null) | if type == "string" then lc else null end;
  # A label names the tab of the repo the PR is in. One that names no tab keys
  # nothing (check warns): the PR is in a repo off the page, not the tab repo.
  def item_key:
    (.url | pr_url_key) // (if (.pr | type) == "number"
      then ((if (."label" | nonempty_str) then tab_repo(."label") else tab_repo(.repo) end) as $r
            | if $r == null then null else "\($r)#\(.pr)" end)
      else null end);
  def item_home: if ._key != null then (._key | split("#") | .[0]) elif (.sha | nonempty_str) then tab_repo(.repo) else null end;
  [ $scopes[] | (.repo | lc) as $r
    | . + { key: $r,
            prs_set: ([.prs[] | "\($r)#\(.pr)"] | set_of),
            open_set: ([.open_prs[] | "\($r)#\(.pr)"] | set_of),
            shas: [(.prs[], .direct_commits[]) | .sha | lc] } ] as $sc
| ($sc | map({key: .key, value: .}) | from_entries) as $scope_of
| [ $page.repos[] | (.repo // "") | lc ] as $page_repos
| [ $page.items[] | . + {_key: item_key} | . + {_home: item_home} ] as $all_its
# A shipped change still being verified is out of every range: leave it out.
| [ $all_its[] | select((.shipped_in // null) == null) ] as $its
| ($its | map(select(._key != null) | {key: ._key, value: .id}) | from_entries) as $covered
| [ $its[] | .sha | select(nonempty_str) | lc ] as $item_shas
| def scope_for: if (.repo | nonempty_str) then ($scope_of[.repo | lc] // null) else null end;
  ( [ $page.repos[] | select(.repo | nonempty_str | not) | "repo \(.id | tojson) has no repo (owner/name): the check scopes each repo by it" ]
  + [ $page.repos[] | select(.repo | nonempty_str) | select(scope_for == null)
      | "repo \(.id | tojson) (\(.repo)) has no --scope: run release.sh scope for it" ]
  + [ $sc[] | select(.key | member($page_repos) | not) | "the scope for \(.repo) is not one of the page'"'"'s repos" ]
  + ([ $sc[] | .key ] | group_by(.) | map(select(length > 1) | "\(.[0]) has more than one --scope"))
  + [ $page.repos[] | . as $t | scope_for as $s | select($s != null)
      | select((.since | nonempty_str) and $s.since != .since)
      | "repo \(.id | tojson) starts its range at \(.since): run scope with --since \(.since) (this scope starts at \($s.since))" ]
  + [ $page.repos[] | . as $t | scope_for as $s | select($s != null) | select(.head | nonempty_str)
      | select((($s.studied_ref == $t.head) or (($s.studied // "") | lc | startswith($t.head | lc))) | not)
      | "repo \(.id | tojson) was studied at \(.head): run scope with --studied \(.head), so what the page already studied is not studied again" ]
  ) as $errors
| [ $page.repos[] | . as $t | scope_for as $s | select($s != null)
    | $s.key as $r
    | ($t.head | if nonempty_str then lc else null end) as $h
    | [ $its[] | select(._home == $r) | select(.not_merged != true)
        | select(if ._key != null then ($s.prs_set[._key] != true and $s.open_set[._key] != true)
                 else (.sha | sha_in($s.shas) | not) end) | .id ] as $out
    | { id: $t.id, name: ($t.name // $t.id), repo: $t.repo,
        studied_head: ($t.head // null), head: $s.head, head_short: $s.head_short,
        head_moved: ($h == null or (($s.head | lc | startswith($h)) | not)),
        since: $s.since, since_sha: $s.since_sha, studied_since: ($t.since_sha // null),
        pinned: ($t.since | nonempty_str),
        # A page built before #1710 has no since_sha. A pinned range cannot move
        # unseen (since must match the page), and a from that is not a v* tag
        # cannot be compared with the tag scope found: neither reads as a
        # release, so what left the range is gone, for the operator to decide.
        released: (if ($t.since_sha | nonempty_str) then ($s.since_sha | lc) != ($t.since_sha | lc)
                   elif ($t.since | nonempty_str) then false
                   else (($t.from | type) == "string" and ($t.from | test("^v[0-9]"))
                         and $s.since != $t.from and ($out | length) > 0) end),
        out: $out,
        new_prs: [ $s.prs[] | select(flagged | not) | select($covered["\($r)#\(.pr)"] == null)
                   | {key: "\($r)#\(.pr)", pr, title, url, merged_at, author} ],
        new_direct_commits: [ $s.direct_commits[] | select(.covered != true) | select(flagged | not)
                   | select(.via_pr == null or $covered["\($r)#\(.via_pr)"] == null)
                   | select(.sha | sha_known($item_shas) | not)
                   | {sha, subject, date, pr_hint, via_pr} ],
        merged: [ $its[] | select(.not_merged == true and ._key != null and $s.prs_set[._key] == true) | .id ],
        # An open PR on the page that is neither open nor in the range: closed
        # unmerged, or (on a repo that released) merged before the release.
        left_open: [ $its[] | select(._home == $r and .not_merged == true and ._key != null)
                     | select($s.prs_set[._key] != true and $s.open_set[._key] != true) | .id ] }
    | . + { shipped: (if .released then .out else [] end),
            unstudied: (if .released then ($s.shipped_unstudied // []) else [] end),
            from: (if .released then .since else $t.from end),
            to: (if .released then ((.since | next_version) // "next") else $t.to end),
            to_guessed: .released } ] as $repos
| [ $repos[] | select(.released | not) | .left_open[] ] as $closed
| ([ $repos[] | select(.released) | .id ] | set_of) as $released_tabs
| ([ $its[] | select($released_tabs[.repo] == true)
     | select(if ._home == null then true else ($scope_of[._home] // null) == null end) | .id ]
   + [ $repos[] | select(.released) | .left_open[] ]) as $unknown
| ([ $repos[] | .shipped[] ] | set_of) as $shipped_set
| ([ $repos[] | .from as $f | .shipped[] | {key: ., value: $f} ] | from_entries) as $ship_from
| ([ $repos[] | select(.released) | .repo | lc ] | set_of) as $released_homes
# A shipped change with tests to run stays on the page, marked shipped_in,
# until readback lists it verified and it is retired. One still there when its
# repo releases again is overdue: listed, never retired here, because this
# offline check cannot see a failed step.
| def verify_steps: [ (.test_steps // [])[] | select(type == "object" and .optional != true) ] | length > 0;
  [ $its[] | select($shipped_set[.id] == true) | select(verify_steps) | .id ] as $verify
| [ $its[] | select($shipped_set[.id] == true) | select(verify_steps | not) | .id ] as $retire
| [ $all_its[] | select((.shipped_in // null) != null) | select($released_homes[._home // ""] == true) | {id, shipped_in} ] as $overdue
| def repo_line:
    ([ (if .released then "\(.since) shipped" + (if (.shipped | length) > 0 then " (\(plural(.shipped | length; "change")))" else "" end) else empty end),
       (if (.unstudied | length) > 0 then plural(.unstudied | length; "commit") + " shipped that the dossier never studied" else empty end),
       (((.new_prs | length) + (.new_direct_commits | length)) as $n | if $n > 0 then plural($n; "new change") else empty end),
       (if (.merged | length) > 0 then plural(.merged | length; "open PR") + " merged" else empty end),
       (if .released and (.left_open | length) > 0
        then plural(.left_open | length; "open PR") + " closed or merged before the release" else empty end) ]) as $parts
    | "\(.name): " + (if ($parts | length) > 0 then $parts | join(", ") else "main moved, nothing new to study" end);
  [ $repos[] | select(.head_moved or .released) ] as $moved
| { status: (if ($moved | length) > 0 then "moved" else "unchanged" end),
    now: $now,
    errors: $errors,
    repos: [ $repos[] | del(.out) ],
    to_study: { count: ([ $repos[] | (.new_prs | length) + (.new_direct_commits | length) ] | add // 0),
                prs: [ $repos[] | .new_prs[] | {key, pr, title, url} ],
                direct_commits: [ $repos[] | .repo as $rr | .new_direct_commits[] | {repo: $rr, sha, subject} ] },
    shipped: [ $repos[] | .shipped[] ],
    verify: $verify,
    retire: $retire,
    overdue: $overdue,
    shipped_unstudied: [ $repos[] | .id as $rid | .unstudied[] | {repo: $rid, sha, subject, pr_hint} ],
    gone: ([ $repos[] | select(.released | not) | .out[] ] + $closed),
    unknown: $unknown,
    check_note: (if ($moved | length) == 0
                 then "Nothing new on main since the last study" + (if ($page.studied_at | nonempty_str) then " (" + $page.studied_at[0:10] + ")" else "" end) + "."
                 else ([ $moved[] | repo_line ] | join("; ")) + "." end) } as $report
| if ($apply | not) then $report
  else
    [ $studies[] | if type == "array" then .[] elif type == "object" and (.items | type) == "array" then .items[] else empty end
      | if type == "object" and (.added // null) == null then . + {added: $today} else . end ] as $new
    | [ $new[] | select(type == "object") | . + {_key: item_key} ] as $newk
    | ($newk | map(select(._key != null) | ._key) | set_of) as $newcov
    | [ $newk[] | .sha | select(nonempty_str) | lc ] as $new_shas
    | ($report.verify | set_of) as $verify_set
    | ($report.retire | set_of) as $retire_set
    | ([ $report.repos[] | .merged[] ] | set_of) as $mergedset
    | ($report.repos | map({key: .id, value: .}) | from_entries) as $rep
    | { report: ($report + {
          blocked: ([ $report.to_study.prs[] | select($newcov[.key] != true)
                      | "\(.key) is new on main and has no item: study it (every new PR gets one)" ]
                    + (if $report.status == "unchanged" and ($new | length) > 0
                       then ["nothing moved on main, so there is nothing to add: edit items.json and run ids instead"] else [] end)),
          warnings: [ $report.to_study.direct_commits[] | select(.sha | sha_known($new_shas) | not)
                      | "direct commit \(.repo)@\(.sha[0:12]) has no item with its sha: if the study covered it, give that item its sha" ] }),
        doc: ($page
          | .items = ([ .items[]
                        | if $verify_set[.id] == true then . + {shipped_in: $ship_from[.id], shipped_at: $today}
                          elif $retire_set[.id] == true then empty
                          elif $mergedset[.id] == true then del(.not_merged) else . end ] + $new)
          | (if ($report.retire | length) > 0 then .retired = ((.retired // []) + $report.retire) else . end)
          | .repos = [ .repos[] | ($rep[.id] // null) as $x
              | if $x == null then .
                else .head = $x.head | .since_sha = $x.since_sha
                  | (if $x.released then .from = $x.from | .to = $x.to | .to_guessed = true else . end)
                  | (if $x.head_moved or $x.released then del(.count_label) else . end) end ]
          | .checked_at = $now
          | (if $report.status == "moved" then .studied_at = $now else . end)
          | .check_note = $report.check_note) }
  end
'

cmd_moved() { # cmd_moved compare|advance
  local mode="$1" f res apply=false
  [[ "$mode" == advance ]] && apply=true
  require_items
  [[ ${#SCOPE_FILES[@]} -gt 0 ]] || die "parse_args" "--scope is required: one per repo, written by release.sh scope --studied {the repo's head}"
  if [[ "$mode" == compare && ${#STUDY_FILES[@]} -gt 0 ]]; then
    die "parse_args" "compare takes no --study: pass the new study files to advance"
  fi
  check_now
  validate "$ITEMS" >/dev/null || die "$mode" "items file fails validation; run check and fix it first"
  for f in "${SCOPE_FILES[@]}"; do
    [[ -f "$f" ]] || die "parse_args" "scope file not found: $f"
    jq -e 'type == "object" and (.repo | type) == "string" and (.head | type) == "string" and (.since_sha | type) == "string"
           and (.prs | type) == "array" and (.direct_commits | type) == "array" and (.open_prs | type) == "array"' "$f" >/dev/null 2>&1 \
      || die "parse_args" "not a scope file (release.sh scope writes one): $f"
  done
  work_dir
  if [[ ${#STUDY_FILES[@]} -gt 0 ]]; then
    for f in "${STUDY_FILES[@]}"; do
      [[ -f "$f" ]] || die "parse_args" "study file not found: $f"
      jq empty "$f" 2>/dev/null || die "parse_args" "study file is not valid JSON: $f"
      res=$(jq -c "$VALIDATE_STUDY" "$f" 2>&1) || die "validate" "validation filter failed: $res"
      if [[ "$(jq -r '.errors | length' <<<"$res")" != "0" ]]; then
        jq -c --arg f "$f" '{status:"error", step:"validate", errors: [.errors[] | "\($f): \(.)"]}' <<<"$res"
        exit 1
      fi
    done
    jq -s . "${STUDY_FILES[@]}" > "$WORK/studies.json" || die "$mode" "could not read the study files"
  else
    echo '[]' > "$WORK/studies.json"
  fi
  jq -s . "${SCOPE_FILES[@]}" > "$WORK/scopes.json" || die "$mode" "could not read the scope files"
  res=$(jq -cn --slurpfile items "$ITEMS" --slurpfile sc_ "$WORK/scopes.json" --slurpfile st_ "$WORK/studies.json" \
          --arg now "$NOW" --argjson apply "$apply" \
          '$sc_[0] as $scopes | $st_[0] as $studies | '"$COMMON$MOVED" 2>&1) \
    || die "$mode" "compare filter failed: $res"

  local report
  if [[ "$mode" == compare ]]; then report="$res"; else report=$(jq -c '.report' <<<"$res"); fi
  if [[ "$(jq -r '.errors | length' <<<"$report")" != "0" ]]; then
    jq -c --arg step "$mode" '{status:"error", step:$step, errors}' <<<"$report"
    exit 2
  fi
  if [[ "$mode" == compare ]]; then
    printf '%s\n' "$report"
    return
  fi
  if [[ "$(jq -r '.blocked | length' <<<"$report")" != "0" ]]; then
    jq -c '{status:"error", step:"advance", errors: .blocked, to_study}' <<<"$report"
    exit 1
  fi

  # Fill and check the new items.json beside the old one; the old one is
  # replaced only when the new one is valid, so a bad study never breaks the page.
  local filled
  jq '.doc' <<<"$res" > "$WORK/advanced.json" || die "advance" "could not write the advanced items"
  filled=$(jq -c "$FILL_IDS" "$WORK/advanced.json" 2>&1) || die "advance" "could not fill ids: $filled"
  jq '.doc' <<<"$filled" > "$WORK/filled.json" || die "advance" "could not write the filled items"
  if ! validate "$WORK/filled.json" >/dev/null; then
    jq -c --argjson u "$(jq -c '.unassigned' <<<"$filled")" '
      {status:"error", step:"validate", message:"items.json is unchanged: fix the study files and run advance again",
       errors: (.errors + [$u[] | "item \(tojson) has no id and no pr: give it an id such as {repo}-{short-name}"])}' \
      <<<"$(jq -c "$VALIDATE" "$WORK/filled.json")"
    exit 1
  fi
  local added
  added=$(jq -cn --slurpfile a "$ITEMS" --slurpfile b "$WORK/filled.json" '[$b[0].items[].id] - [$a[0].items[].id]')
  write_atomic "$ITEMS" < "$WORK/filled.json" || die "advance" "could not write $ITEMS"
  jq -c --arg out "$ITEMS" --argjson added "$added" --argjson assigned "$(jq -c '.assigned' <<<"$filled")" --argjson r "$report" '
    {status: "ok", change: $r.status, out: $out, checked_at: $r.now, check_note: $r.check_note,
     added: $added, assigned: $assigned, shipped: $r.shipped, verifying: $r.verify, retired: $r.retire, overdue: $r.overdue,
     shipped_unstudied: $r.shipped_unstudied, gone: $r.gone, unknown: $r.unknown,
     repos: [$r.repos[] | {id, head_short, head_moved, released, pinned, from, to, to_guessed, merged}]}
    + .summary + {warnings: ($r.warnings + .warnings)}' <<<"$CHECK_RESULT"
}

# ---------------------------------------------------------------------------
# retire: take ids off the page and record them in `retired`, so their docs
# read back as a release's record instead of orphans. advance retires what a
# release shipped; this is for the rest: a runbook step that is done with its
# release, or an item the operator says shipped (compare's gone or unknown).
# shellcheck disable=SC2016
RETIRE='
. as $page
| [ $page.items[] | .id ] as $iids
| [ ($page.runbook // [])[] | .id ] as $rbids
| ($page.retired // []) as $was
| (reduce $want[] as $x ([]; if member_of($x) then . else . + [$x] end)) as $ids
| [ $ids[] | select(member($iids) or member($rbids)) ] as $take
| { errors: [ $ids[] | select((member($iids) or member($rbids) or member($was)) | not)
              | "\(tojson) is not an item or runbook id on the page" ],
    retired: $take,
    already: [ $ids[] | select(member($was)) | select((member($iids) or member($rbids)) | not) ],
    doc: ($page
      | .items = [ .items[] | select(.id | member($take) | not) ]
      | (if has("runbook") then .runbook = [ .runbook[] | select((.id // null) | member($take) | not) ] else . end)
      | .retired = ((.retired // []) + [ $take[] | select(member($was) | not) ])) }
'

cmd_retire() {
  require_items
  [[ ${#IDS[@]} -gt 0 ]] || die "parse_args" "--id is required: an item id or a runbook id (rb-01), once per id"
  validate "$ITEMS" >/dev/null || die "retire" "items file fails validation; run check and fix it first"
  work_dir
  local res
  res=$(jq -c --argjson want "$(jq -cn '$ARGS.positional' --args "${IDS[@]}")" \
          'def member_of($x): any(.[]; . == $x); '"$COMMON$RETIRE" "$ITEMS" 2>&1) \
    || die "retire" "retire filter failed: $res"
  if [[ "$(jq -r '.errors | length' <<<"$res")" != "0" ]]; then
    jq -c '{status:"error", step:"retire", message:"items.json is unchanged", errors}' <<<"$res"
    exit 1
  fi
  jq '.doc' <<<"$res" > "$WORK/retired.json" || die "retire" "could not write the new items"
  if ! validate "$WORK/retired.json" >/dev/null; then
    jq -c '{status:"error", step:"validate", message:"items.json is unchanged", errors}' <<<"$(jq -c "$VALIDATE" "$WORK/retired.json")"
    exit 1
  fi
  write_atomic "$ITEMS" < "$WORK/retired.json" || die "retire" "could not write $ITEMS"
  jq -c --arg out "$ITEMS" '{status:"ok", out:$out, retired, already}' <<<"$res"
}

# ---------------------------------------------------------------------------
# A shared Crow job's run (#1709) gets $CROW_JOB_STATE_DIR. Crow restores it
# from the shared jobs repo before the run's first prompt and saves it back
# once the run ends, so the next check, on whichever machine claims the day,
# reads the same dossier and republishes the same URL. Two files carry it:
# items.json (the page's only content source, whose ids key the db) and
# artifact-url. Scopes, study files, raw reads and the built page are rebuilt
# on each run.
STATE_FILES="items.json artifact-url"
STATE_MAX_BYTES=1048576   # the job state's cap for one file

# pull: the saved state wins; it copies over the review folder's copies and
# leaves everything else there alone. push: the state folder becomes exactly
# these files, swapped in whole.
cmd_state() {
  local action="$1"
  [[ "$action" == pull || "$action" == push ]] || die "parse_args" "state needs pull or push"
  [[ -n "$REVIEW_DIR" ]] || die "parse_args" "--dir is required: the review's folder, .claude/release-review/{slug}"
  [[ -n "$STATE_DIR" ]] || die "parse_args" "--state-dir is required: \$CROW_JOB_STATE_DIR/release-review/{slug}"
  # push replaces --state-dir whole, so it must be one dossier's own folder,
  # {job state}/release-review/{slug}: never the job state itself, or another
  # skill's. In a shared job's run it must sit under $CROW_JOB_STATE_DIR.
  local sd="${STATE_DIR%/}" slug parent
  slug=$(basename "$sd"); parent=$(dirname "$sd")
  if [[ "$(basename "$parent")" != release-review || ! "$slug" =~ ^[A-Za-z0-9._~:@+-]+$ || "$slug" == . || "$slug" == .. \
        || "/$sd/" == */../* || "/$sd/" == */./* ]]; then
    die "parse_args" "--state-dir must be {job state}/release-review/{slug}, such as \$CROW_JOB_STATE_DIR/release-review/acme (push replaces that folder whole): $STATE_DIR"
  fi
  if [[ -n "${CROW_JOB_STATE_DIR:-}" && "$(dirname "$parent")" != "${CROW_JOB_STATE_DIR%/}" ]]; then
    die "parse_args" "--state-dir must be \$CROW_JOB_STATE_DIR/release-review/{slug} in a shared job's run: $STATE_DIR is not under $CROW_JOB_STATE_DIR"
  fi
  # Crow saves the run's state once, when the run ends, and then removes
  # $CROW_JOB_STATE_DIR. A later check in the same Manager would write state
  # nobody saves, so it stops here instead of recreating the folder.
  if [[ -n "${CROW_JOB_STATE_DIR:-}" && ! -d "$CROW_JOB_STATE_DIR" ]]; then
    jq -cn --arg action "$action" --arg dir "$CROW_JOB_STATE_DIR" '{status: "error", action: $action,
      errors: ["\($dir) is gone: this shared job run has ended, and Crow saved its state then. Nothing more from this Manager is saved. The next run, or `crow job run`, carries on from the save."]}'
    exit 1
  fi
  local from="$REVIEW_DIR" to="$STATE_DIR"
  if [[ "$action" == pull ]]; then from="$STATE_DIR"; to="$REVIEW_DIR"; fi
  local errors=() files=() f size
  for f in $STATE_FILES; do
    [[ -e "$from/$f" || -L "$from/$f" ]] || continue
    if [[ -L "$from/$f" ]]; then errors+=("$f is a symlink: the job state keeps plain files only"); continue; fi
    if [[ ! -f "$from/$f" ]]; then errors+=("$f is not a file"); continue; fi
    size=$(wc -c < "$from/$f" | tr -d ' ')
    if (( size > STATE_MAX_BYTES )); then errors+=("$f is $size bytes, over the job state's $STATE_MAX_BYTES a file"); continue; fi
    case "$f" in
      items.json)
        jq -e 'type == "object"' "$from/$f" >/dev/null 2>&1 || { errors+=("$f is not a JSON object"); continue; } ;;
      artifact-url)
        [[ "$(head -n 1 "$from/$f" | tr -d '[:space:]')" =~ ^https?://[^[:space:]]+$ ]] \
          || { errors+=("$f holds no http(s) URL on its first line"); continue; } ;;
    esac
    files+=("$f")
  done
  if [[ ${#errors[@]} -gt 0 ]]; then
    jq -cn --arg action "$action" '{status: "error", action: $action, errors: $ARGS.positional}' --args "${errors[@]}"
    exit 1
  fi
  if [[ ${#files[@]} -eq 0 ]]; then
    jq -cn --arg action "$action" '{status: "ok", action: $action, files: [],
      note: (if $action == "pull" then "Nothing saved yet: this run starts the dossier, and push saves it."
             else "Nothing to save yet." end)}'
    return 0
  fi
  if [[ "$action" == pull ]]; then
    mkdir -p "$to" || die "state" "cannot create $to"
    for f in "${files[@]}"; do
      cp -f "$from/$f" "$to/$f" || die "state" "cannot write $to/$f"
    done
  else
    local tmp
    mkdir -p "$(dirname "$to")" || die "state" "cannot create $(dirname "$to")"
    tmp=$(mktemp -d "$(dirname "$to")/.release-state.XXXXXX") || die "state" "cannot create a folder beside $to"
    for f in "${files[@]}"; do
      cp "$from/$f" "$tmp/$f" || { rm -rf "$tmp"; die "state" "cannot copy $f"; }
    done
    { rm -rf "$to" && mv "$tmp" "$to"; } || { rm -rf "$tmp"; die "state" "cannot replace $to"; }
  fi
  jq -cn --arg action "$action" '{status: "ok", action: $action, files: $ARGS.positional}' --args "${files[@]}"
}

# ---------------------------------------------------------------------------
# Subagent hand-back. A study subagent's JSON can arrive as text or inside a
# tool_use input, so every string in every assistant message is searched.

# shellcheck disable=SC2016
EXTRACT_BLOCKS='def blocks: [match("```json[ \\t]*\\r?\\n?([\\s\\S]*?)```"; "g") | .captures[0].string];'

cmd_extract() {
  [[ -n "$TRANSCRIPT" ]] || die "parse_args" "--transcript is required: the subagent transcript (.jsonl) or its saved output"
  [[ -f "$TRANSCRIPT" ]] || die "parse_args" "transcript not found: $TRANSCRIPT"
  [[ -n "$OUT" ]] || die "parse_args" "--out is required"
  local block is_transcript
  is_transcript=$(jq -Rn '[inputs | (fromjson? // null) | select(type == "object" and (.message | type) == "object")] | length > 0' \
    "$TRANSCRIPT" 2>/dev/null)
  if [[ "$is_transcript" == "true" ]]; then
    # The last assistant string that holds a block, wherever it sits: a text
    # part, or a tool_use input the subagent handed back through.
    # shellcheck disable=SC2016
    block=$(jq -Rnr "$EXTRACT_BLOCKS"'
      [inputs | (fromjson? // null) | select(type == "object")
       | select((.message | type) == "object" and .message.role == "assistant")
       | .message.content | .. | strings | select(contains("```json"))]
      | if length > 0 then (last | blocks | last // empty) else empty end' "$TRANSCRIPT" 2>/dev/null)
  else
    # Saved output (Markdown or plain text): read the file as one string.
    # shellcheck disable=SC2016
    block=$(jq -Rsr "$EXTRACT_BLOCKS"' blocks | last // empty' "$TRANSCRIPT" 2>/dev/null)
  fi
  [[ -n "$block" ]] || die "extract" "no closed \`\`\`json block found in $TRANSCRIPT"
  jq . <<<"$block" >/dev/null 2>&1 || die "extract" "the last \`\`\`json block in $TRANSCRIPT is not valid JSON"
  jq . <<<"$block" | write_atomic "$OUT" || die "extract" "could not write $OUT"
  jq -c --arg out "$OUT" '{status:"ok", out:$out, type:type, length:(if type == "array" or type == "object" then length else null end)}' "$OUT"
}

# ---------------------------------------------------------------------------
# Scope: what is on the target since the last release.

cmd_scope() {
  [[ -n "$REPO" ]] || die "parse_args" "--repo is required: owner/name"
  [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "parse_args" "--repo must be owner/name: $REPO"
  [[ -n "$REPO_PATH" ]] || die "parse_args" "--path is required: a local clone of $REPO"
  [[ -n "$OUT" ]] || die "parse_args" "--out is required"
  command -v git >/dev/null 2>&1 || die "preflight" "git is required"
  command -v "$GH_BIN" >/dev/null 2>&1 || die "preflight" "gh is required"
  git -C "$REPO_PATH" rev-parse --git-dir >/dev/null 2>&1 || die "scope" "not a git checkout: $REPO_PATH"

  local err
  err=$(git -C "$REPO_PATH" fetch origin --tags --prune --quiet 2>&1) || die "scope" "git fetch failed in $REPO_PATH: $err"

  local target="$TARGET" t
  if [[ -z "$target" ]]; then
    target=$(git -C "$REPO_PATH" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || target=""
    if [[ -z "$target" ]]; then
      for t in origin/main origin/master; do
        if git -C "$REPO_PATH" rev-parse --verify --quiet "$t^{commit}" >/dev/null; then target="$t"; break; fi
      done
    fi
    [[ -n "$target" ]] || die "scope" "cannot find the default branch (no origin/HEAD, origin/main or origin/master); pass --target"
  fi
  local head
  head=$(git -C "$REPO_PATH" rev-parse --verify --quiet "$target^{commit}") || die "scope" "cannot resolve --target $target"

  local since="$SINCE"
  if [[ -z "$since" ]]; then
    since=$(git -C "$REPO_PATH" describe --tags --abbrev=0 --match 'v*' "$head" 2>/dev/null) \
      || die "scope" "no v* tag is reachable from $target; pass --since with the last release (a tag, a commit, or a deploy marker's commit)"
  fi
  local since_sha
  since_sha=$(git -C "$REPO_PATH" rev-parse --verify --quiet "$since^{commit}") || die "scope" "cannot resolve --since $since"
  git -C "$REPO_PATH" merge-base --is-ancestor "$since_sha" "$head" \
    || die "scope" "$since is not an ancestor of $target: the range would be wrong"

  local commits since_epoch search_from merged open
  commits=$(git -C "$REPO_PATH" log --first-parent --format='%H%x09%ct%x09%s' "$since_sha..$head" \
    | jq -Rc 'split("\t") | {sha: .[0], date: (.[1] | tonumber | todate), subject: (.[2:] | join("\t"))}' | jq -sc .) \
    || die "scope" "git log failed for $since..$target"
  work_dir

  # The daily check (#1710) passes the commit the page last studied. Every
  # commit in this range that it reaches was studied then; the rest are new.
  local studied_sha="" studied_warn=""
  : > "$WORK/studied.txt"
  if [[ -n "$STUDIED" ]]; then
    if studied_sha=$(git -C "$REPO_PATH" rev-parse --verify --quiet "$STUDIED^{commit}"); then
      git -C "$REPO_PATH" rev-list "$since_sha..$studied_sha" > "$WORK/studied.txt" 2>/dev/null \
        || die "scope" "git rev-list failed for $since..$STUDIED"
    else
      studied_sha=""
      studied_warn="the studied commit $STUDIED is not in this clone, so nothing in the range is marked studied: every PR without an item counts as new"
    fi
  fi
  jq -Rn '[inputs | select(length > 0)]' "$WORK/studied.txt" > "$WORK/studied.json" || die "scope" "could not read the studied commits"
  # A release can ship commits the page never studied: they merged after the
  # studied head, and the tag was cut on or after them before this check.
  # They are in neither range, so list them: on the release start's
  # first-parent history, not reachable from the studied commit.
  : > "$WORK/unstudied.txt"
  if [[ -n "$studied_sha" ]]; then
    git -C "$REPO_PATH" log --first-parent --format='%H%x09%s' "$studied_sha..$since_sha" > "$WORK/unstudied.txt" 2>/dev/null \
      || die "scope" "git log failed for $STUDIED..$since"
  fi
  jq -Rn '[inputs | select(length > 0) | split("\t") | {sha: .[0], subject: (.[1:] | join("\t"))}
           | . + {pr_hint: (.subject | (capture("\\(#(?<n>[0-9]+)\\)$") | .n | tonumber)? // null)}]' \
    "$WORK/unstudied.txt" > "$WORK/unstudied.json" || die "scope" "could not read the commits the release shipped"

  since_epoch=$(git -C "$REPO_PATH" log -1 --format=%ct "$since_sha") || die "scope" "git log failed for $since"
  # A day early, so a timezone can't push a PR merged right after the tag out of the search.
  search_from=$(jq -rn --argjson t "$since_epoch" '($t - 86400) | todate | .[0:10]')
  merged=$("$GH_BIN" pr list -R "$REPO" --state merged --search "merged:>=$search_from" --limit "$MERGED_LIMIT" \
    --json number,title,url,mergedAt,mergeCommit,author,labels,baseRefName 2>&1) \
    || die "scope" "gh pr list (merged) failed for $REPO: $merged"
  open=$("$GH_BIN" pr list -R "$REPO" --state open --limit 300 \
    --json number,title,url,isDraft,reviewDecision,mergeable,baseRefName,headRefName,labels,updatedAt 2>&1) \
    || die "scope" "gh pr list (open) failed for $REPO: $open"
  jq -e 'type == "array"' <<<"$merged" >/dev/null 2>&1 || die "scope" "gh returned something other than a list of merged PRs"
  jq -e 'type == "array"' <<<"$open" >/dev/null 2>&1 || die "scope" "gh returned something other than a list of open PRs"
  printf '%s\n' "$commits" > "$WORK/commits.json"
  printf '%s\n' "$merged" > "$WORK/merged.json"
  printf '%s\n' "$open" > "$WORK/open.json"

  # Ask GitHub which merged PR each unmatched commit belongs to. A
  # rebase-merged PR's earlier commits land here, because only its last
  # commit is the PR's merge commit, and a PR the search missed (its limit)
  # shows up here too. One API call per commit, up to LOOKUP_CAP.
  local direct sha pulls pr looked=0 failed=0 skipped=0
  # shellcheck disable=SC2016
  direct=$(jq -r --slurpfile m "$WORK/merged.json" '
      (reduce $m[0][] as $p ({}; if ($p.mergeCommit | type) == "object" then .[$p.mergeCommit.oid] = true else . end)) as $set
      | .[] | select($set[.sha] | not) | .sha' "$WORK/commits.json") || die "scope" "could not read the commit list"
  : > "$WORK/pulls.jsonl"
  while IFS= read -r sha; do
    [[ -n "$sha" ]] || continue
    if (( looked >= LOOKUP_CAP )); then skipped=$((skipped+1)); continue; fi
    looked=$((looked+1))
    if pulls=$("$GH_BIN" api "repos/$REPO/commits/$sha/pulls" 2>/dev/null) \
       && pr=$(jq -c '[.[] | select(.merged_at != null) | .number] | first // null' <<<"$pulls" 2>/dev/null); then
      jq -cn --arg sha "$sha" --argjson pr "$pr" '{sha: $sha, pr: $pr}' >> "$WORK/pulls.jsonl"
    else
      failed=$((failed+1))
    fi
  done <<<"$direct"

  # shellcheck disable=SC2016
  jq -n --arg repo "$REPO" --arg path "$REPO_PATH" --arg target "$target" --arg head "$head" \
    --arg since "$since" --arg since_sha "$since_sha" --argjson since_epoch "$since_epoch" \
    --argjson limit "$MERGED_LIMIT" --argjson cap "$LOOKUP_CAP" --argjson failed "$failed" --argjson skipped "$skipped" \
    --slurpfile c "$WORK/commits.json" --slurpfile m "$WORK/merged.json" --slurpfile o "$WORK/open.json" \
    --slurpfile l "$WORK/pulls.jsonl" --slurpfile st "$WORK/studied.json" --slurpfile un "$WORK/unstudied.json" \
    --arg studied_ref "$STUDIED" --arg studied "$studied_sha" --arg studied_warn "$studied_warn" '
    $c[0] as $commits | $m[0] as $merged | $o[0] as $open
    | ($st[0] | map({key: ., value: true}) | from_entries) as $sset
    # With --studied, each row says whether the page already studied it.
    | def mark: if $studied == "" then . else . + {studied: ($sset[.sha] == true)} end;
    def login: if (.author | type) == "object" then .author.login else null end;
    def names: [(.labels // [])[] | .name];
    (reduce $merged[] as $p ({}; if ($p.mergeCommit | type) == "object" then .[$p.mergeCommit.oid] = $p else . end)) as $by_oid
    | (reduce $l[] as $x ({}; .[$x.sha] = $x.pr)) as $via
    | [ $commits[] | . as $c | ($by_oid[$c.sha] // null) as $p
        | if $p == null then {sha: $c.sha, subject: $c.subject, date: $c.date,
                              pr_hint: ($c.subject | (capture("\\(#(?<n>[0-9]+)\\)$") | .n | tonumber)? // null),
                              via_pr: ($via[$c.sha] // null)}
          else {pr: $p.number, title: $p.title, url: $p.url, merged_at: $p.mergedAt, author: ($p | login),
                labels: ($p | names), sha: $c.sha} end ] as $rows0
    | [$rows0[] | select(.pr != null) | .pr] as $pr_nums
    | [ $rows0[] | if .pr == null then . + {covered: (.via_pr != null and (.via_pr as $n | $pr_nums | map(. == $n) | any))} else . end | mark ] as $rows
    | { status: "ok", repo: $repo, path: $path,
        target: $target, head: $head, head_short: $head[0:12],
        since: $since, since_sha: $since_sha, since_date: ($since_epoch | todate),
        studied_ref: (if $studied_ref == "" then null else $studied_ref end),
        studied: (if $studied == "" then null else $studied end),
        shipped_unstudied: (if $studied == "" then null else $un[0] end),
        counts: {commits: ($commits | length), prs: ($pr_nums | length),
                 direct_commits: ([$rows[] | select(.pr == null)] | length),
                 to_study: (($pr_nums | length) + ([$rows[] | select(.pr == null and (.covered | not))] | length)),
                 open_prs: ($open | length)},
        warnings: (
          (if ($merged | length) >= $limit then
             ["gh pr list returned \($limit) merged PRs, its limit, so some may be missing from prs: their commits are in direct_commits, with via_pr when the lookup found the PR"]
           else [] end)
          + (if $failed > 0 then ["could not look up the PR for \($failed) direct commits: check them by hand"] else [] end)
          + (if $skipped > 0 then ["looked up the PR for only the first \($cap) direct commits; \($skipped) were not looked up"] else [] end)
          + (if $studied_warn != "" then [$studied_warn] else [] end)),
        prs: ([$rows[] | select(.pr != null)] | reverse),
        direct_commits: ([$rows[] | select(.pr == null)] | reverse),
        open_prs: [ $open | sort_by(.number)[]
                    | {pr: .number, title, url, draft: .isDraft, review: .reviewDecision, mergeable,
                       base: .baseRefName, head: .headRefName, labels: names, updated_at: .updatedAt} ] }' \
    | write_atomic "$OUT" || die "scope" "could not write $OUT"
  jq -c --arg out "$OUT" '{status, out:$out, repo, since, head_short, studied, counts, warnings}' "$OUT"
}

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
  check)    parse_args "$@"; cmd_check ;;
  build)    parse_args "$@"; cmd_build ;;
  ids)      parse_args "$@"; cmd_ids ;;
  assemble) parse_args "$@"; cmd_assemble ;;
  readback) parse_args "$@"; cmd_readback ;;
  report)   parse_args "$@"; cmd_report ;;
  extract)  parse_args "$@"; cmd_extract ;;
  scope)    parse_args "$@"; cmd_scope ;;
  compare)  parse_args "$@"; cmd_moved compare ;;
  advance)  parse_args "$@"; cmd_moved advance ;;
  retire)   parse_args "$@"; cmd_retire ;;
  state)    action="${1:-}"; [[ $# -gt 0 ]] && shift; parse_args "$@"; cmd_state "$action" ;;
  --help|-h|"") usage ;;
  *) die "parse_args" "unknown subcommand: $sub (expected scope, compare, advance, retire, extract, assemble, ids, check, build, readback, report or state)" ;;
esac
