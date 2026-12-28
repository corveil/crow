#!/usr/bin/env bash
# crow-release, the record and the page (crow#2020). The other half, the tests
# and their results, is tests.sh. The judgment (what a change means, how risky it
# is, what to test) is the skill's: SKILL.md and references/.
#
#   current   --repo OWNER/NAME
#                     the repo's releases as Crow knows them: planned, under way
#                     and the last one done, each with its run folder, and a
#                     guess at the next version
#   facts     --dir RUN [--release ID | --repo R --version V [--since REV] [--commit REV]]
#                     ask Crow for the release and save it as RUN/record.json:
#                     what is in it, what waits, what is approved, how the
#                     deploy went, what is live. What the tag starts, in the
#                     recipe's words, goes to RUN/recipe.json. Prints the short form, and the
#                     changes the page has no write-up for (to_study). With
#                     --repo and --version: a release Crow has no record of
#   news      --dir RUN
#                     what merged since the plan, and whether the plan can move
#                     to it without ending an approval the operator gave
#   check     --dir RUN | --study F
#                     validate items.json, or one study file
#   add       --dir RUN --study F [--study F ...]
#                     add studied changes to items.json, with their ids. A
#                     change that is there already is replaced in place
#   build     --dir RUN [--out F] [--template F] [--now T]
#                     write RUN/page.html and RUN/published/items.json. Fails
#                     when a change has no write-up, or a PR has neither a case
#                     nor a reason it needs none once cases exist
#   read-back --dir RUN [--data DIR] [--apply]
#                     what the operator decided on the page (default RUN/dbdump)
#                     and what waits on Claude. With --apply, each Hold and
#                     Question goes on Crow's record, and one taken off the page
#                     ends there. A note alone ends none
#   report    --dir RUN [--out F]
#                     the page as Markdown, for a harness without Artifact
#   adopt     --from OLD --dir RUN [--repo-id ID] [--shipped VERSION] [--data DIR]
#                     take over a dossier the crow-release-review skill left:
#                     its write-ups, its test steps as cases, and its decisions
#   state     pull --root ROOT --state-dir S | push --dir RUN --state-dir S
#                     a shared job's saved copy of the run. pull merges it
#                     into the run folder: what changed here since the last
#                     sync stays, and the rest follows the copy. updated names
#                     what it took, kept what is newer here, and conflicts what
#                     changed in both: the text here stays, and both are in
#                     RUN/state/job/conflicts.json, until the entry is taken
#                     out (push lists it as unsettled). push refuses to replace a
#                     copy that this machine has not pulled
#
# RUN is {devRoot}/.claude/release/{name}-{version}: one release, one record in
# Crow, one page. Nothing here pushes a tag, approves anything or starts a
# deploy, and it works out none of what Crow already knows.
#
# Each subcommand prints one JSON object (report prints Markdown) and exits 0 on
# success, 1 with an `errors` list when something must be fixed first, 2 on a
# usage or environment error. Requires jq 1.6 or newer. current, facts, news and
# read-back --apply call crow (CROW_BIN; the tests use a fake one).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CROW_BIN="${CROW_BIN:-crow}"
RUN_DIR=""
RELEASE=""
REPO=""
VERSION=""
SINCE=""
COMMIT=""
STUDY_FILES=()
OUT=""
TEMPLATE="$SCRIPT_DIR/page.html"
NOW=""
DATA_DIR=""
APPLY=0
FROM_DIR=""
REPO_ID=""
SHIPPED=""
ROOT_DIR=""
STATE_DIR=""
STATE_FILES="slug items.json release.json cases.json artifact-url sync.json"
STATE_MAX_BYTES=1048576

die() { # die <step> <message>
  jq -cn --arg step "$1" --arg msg "$2" '{status:"error", step:$step, message:$msg}'
  exit 2
}

usage() {
  sed -n '2,56p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 2
}

# Same floor as the other bundled helpers: the filters below are written for jq 1.6.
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
      --dir)       RUN_DIR="${2:-}"; shift 2 ;;
      --release)   RELEASE="${2:-}"; shift 2 ;;
      --repo)      REPO="${2:-}"; shift 2 ;;
      --version)   VERSION="${2:-}"; shift 2 ;;
      --since)     SINCE="${2:-}"; shift 2 ;;
      --commit)    COMMIT="${2:-}"; shift 2 ;;
      --study)     STUDY_FILES+=("${2:-}"); shift 2 ;;
      --out)       OUT="${2:-}"; shift 2 ;;
      --template)  TEMPLATE="${2:-}"; shift 2 ;;
      --now)       NOW="${2:-}"; shift 2 ;;
      --data)      DATA_DIR="${2:-}"; shift 2 ;;
      --apply)     APPLY=1; shift ;;
      --from)      FROM_DIR="${2:-}"; shift 2 ;;
      --repo-id)   REPO_ID="${2:-}"; shift 2 ;;
      --shipped)   SHIPPED="${2:-}"; shift 2 ;;
      --root)      ROOT_DIR="${2:-}"; shift 2 ;;
      --state-dir) STATE_DIR="${2:-}"; shift 2 ;;
      --help|-h)   usage ;;
      *) die "parse_args" "unknown argument: $1" ;;
    esac
  done
  require_jq_16
  [[ -n "$NOW" ]] || NOW=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  [[ "$NOW" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || die "parse_args" "--now must be a UTC time, YYYY-MM-DDTHH:MM:SSZ: $NOW"
}

need_dir() {
  [[ -n "$RUN_DIR" ]] || die "parse_args" "--dir is required: the run folder, {devRoot}/.claude/release/{name}-{version}"
}

# Large JSON goes to jq through files, not --argjson: a big release could pass
# the argument-length limit.
WORK=""
work_dir() {
  if [[ -z "$WORK" ]]; then
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/crow-release.XXXXXX") || die "preflight" "cannot create a temp directory"
    trap 'rm -rf "$WORK"' EXIT
  fi
}

# Writes stdin to $1 through a temp file in the same directory, so a failed
# write never leaves a half-written file behind.
write_atomic() {
  local dest="$1" dir tmp
  dir=$(dirname "$dest")
  mkdir -p "$dir" || return 1
  tmp=$(mktemp "$dir/.crow-release.XXXXXX") || return 1
  if cat > "$tmp" && mv -f "$tmp" "$dest"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# crow_json <step> <file> <args...>: a crow verb's JSON into the file.
crow_json() {
  local step="$1" file="$2"; shift 2
  "$CROW_BIN" "$@" > "$file" 2>"$WORK/crow.err" \
    || die "$step" "crow $1 $2 failed: $(cat "$WORK/crow.err" "$file" 2>/dev/null | head -c 400)"
  jq -e 'type == "object"' "$file" >/dev/null 2>&1 || die "$step" "crow $1 $2 printed no JSON object"
}

# ---------------------------------------------------------------------------
# What Crow knows.

cmd_current() {
  [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "parse_args" "--repo is required: owner/name"
  # Crow names a repo in lower case, however it is typed, and so its folder.
  REPO=$(tr '[:upper:]' '[:lower:]' <<<"$REPO")
  work_dir
  crow_json current "$WORK/list.json" release list --repo "$REPO"
  # A repo Crow has no release of yet: its last tag, when crow can find one.
  local last=""
  if [[ "$(jq --arg repo "$REPO" '[.releases[] | select(.repo == $repo)] | length' "$WORK/list.json")" == "0" ]]; then
    last=$("$CROW_BIN" release changes --repo "$REPO" 2>/dev/null | jq -r '.since // ""' 2>/dev/null) || last=""
  fi
  # The next version is a guess from the newest one: the operator says what it is.
  # shellcheck disable=SC2016
  jq -c --arg repo "$REPO" --arg last "$last" '
    def brief: {id, version, state: (.state // "planned"), headline, waits_on_you, blockers: (.blockers | length), changes: .change_count,
                session, page, live_at, folder: "\($repo | split("/") | last)-\(.version)"};
    def planned: .state == null or .state == "planned" or .state == "tagged_elsewhere";
    def settled: .live_at != null or .state == "nothing_to_deploy";
    [.releases[] | select(.repo == $repo)] as $all
    | (($all[0].version // ($last | select(test("^[A-Za-z_-]*[0-9]+([.][0-9]+)+$"))) // null) | if type == "string" and test("[0-9]+$") then capture("^(?<h>.*?)(?<n>[0-9]+)$") | "\(.h)\((.n | tonumber) + 1)" else null end) as $guess
    | {status: "ok", repo: $repo,
       planned: [$all[] | select(planned) | brief],
       under_way: [$all[] | select((planned or settled) | not) | brief],
       last_done: ([$all[] | select(settled) | brief] | .[0] // null),
       next_version_guess: $guess,
       unreadable: (.unreadable // [])}' "$WORK/list.json" || die "current" "could not read the releases of $REPO"
}

# The short form of a record, for the session. $items is items.json or null.
# shellcheck disable=SC2016
DIGEST='
def text: if type == "string" and length > 0 then . else null end;
($items // {items: []} | .items // []) as $its
| ([$its[] | select((.not_merged == true) | not) | own_change($repo) | select(. != null)]) as $studied
| (.changes // []) as $changes
| [$changes[] | .id as $id | select($studied | index([$id]) == null)
    | {id: (if .pr != null then "pr-\(.pr)" else "c-\(.id)" end), change: .id, pr, title, url}] as $to_study
| [$its[] | select(.not_merged != true and (other_repo($repo) | not)) | own_change($repo) as $c | select($c == null or ([$changes[] | .id] | index([$c]) == null)) | .id] as $gone
| { status: "ok", release: (.id // null), repo, version, planned: (.planned != false),
    approvals: (if .planned == false then "no_card" elif .card.approvals == null then "off" else "on" end),
    headline: (.card.headline // null), state: (.watch.state // null), detail: (.watch.detail // null), reason: (.watch.reason // null),
    red_jobs: (.watch.red_jobs // []), live_at: (.live.at // null), stopped: (.stopped != null),
    closed: (.closed.reason // null), replaced_by: (.replaced.by // null),
    rollback: (.rollback // null | if . == null then null else {commands, note, approved: ((.approval // null) != null)} end),
    last_action: ([(.actions // [])[] | {kind, outcome}] | last),
    left_in_production: [(.objects // [])[] | select((.cleaned_at // null) == null) | {name, note}],
    commit, since, changes: ($changes | length), to_study: $to_study, gone: $gone,
    holds: [(.holds // [])[] | select(.cleared == null and (.moved_to // null) == null) | {id, change, reason}],
    questions: [(.questions // [])[] | select(.cleared == null and (.moved_to // null) == null) | {id, change, question}],
    after: (.after // []),
    recipe: (.recipe // null | if . == null then null else {version, status} end),
    checks: [(.notes // [])[] | select(.kind == "check") | {name, result, stale: (.commit != null and .commit != $commit)}],
    baselines: [(.notes // [])[] | select(.kind == "baseline") | {name, result}],
    risks: [(.notes // [])[] | select(.kind == "risk") | .name],
    reads: [(.reads // [])[] | {check, approved: (.approval != null)}],
    tests: ((.tests // []) | {total: length, open: ([.[] | select((.result // "open") == "open" and (.moved_to // null) == null)] | length), failed: [.[] | select(.result == "failed") | .title]}),
    offers: [(.card.approvals.offers // [])[] | {kind, title, locks}],
    session: (.session // null), page: (.page // null) }
'

cmd_facts() {
  need_dir
  work_dir
  local rec="$RUN_DIR/record.json" planned=true
  if [[ -z "$RELEASE" && -z "$REPO" && -f "$rec" ]]; then
    planned=$(jq -r 'if .planned == false then "false" else "true" end' "$rec")
    RELEASE=$(jq -r '.id // ""' "$rec"); REPO=$(jq -r '.repo // ""' "$rec"); VERSION=$(jq -r '.version // ""' "$rec")
    if [[ "$planned" == "false" ]]; then
      # What a tagged release holds doesn't change.
      cp "$rec" "$WORK/record.json"
    fi
  elif [[ -n "$REPO" ]]; then
    [[ -z "$RELEASE" ]] || die "parse_args" "pass --release, or --repo and --version, not both"
    [[ -n "$VERSION" ]] || die "parse_args" "--version is required with --repo: the tag of the release"
    planned=false
    crow_json facts "$WORK/changes.json" release changes --repo "$REPO" --commit "${COMMIT:-$VERSION}" ${SINCE:+--since "$SINCE"}
    # shellcheck disable=SC2016
    jq --arg v "$VERSION" '{planned: false, id: "\(.repo)@\($v)", version: $v} + del(.warnings)' "$WORK/changes.json" > "$WORK/record.json" \
      || die "facts" "could not read the changes of $REPO"
  fi
  if [[ "$planned" == "true" ]]; then
    [[ "$RELEASE" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+@[^[:space:]]+$ ]] || die "parse_args" "--release is required: owner/name@version, as crow release list shows it"
    crow_json facts "$WORK/show.json" release show --release "$RELEASE"
    jq -e '.release | type == "object"' "$WORK/show.json" >/dev/null 2>&1 || die "facts" "crow release show printed no release"
    jq '{planned: true} + .release' "$WORK/show.json" > "$WORK/record.json" || die "facts" "could not read the release"
  fi
  write_atomic "$rec" < "$WORK/record.json" || die "facts" "could not write $rec"
  # The record only names the recipe's version. The page also says what the tag
  # starts, in the recipe's own words. Without them it still has the write-up.
  local used
  used=$(jq -r '.recipe.version // "" | tostring' "$rec")
  if [[ -n "$used" ]] && "$CROW_BIN" release recipe show --repo "$(jq -r '.repo' "$rec")" --recipe-version "$used" > "$WORK/recipe.json" 2>/dev/null \
     && jq -e '(.recipe.tag_starts | type) == "array"' "$WORK/recipe.json" >/dev/null 2>&1; then
    jq '{version, tag_starts: .recipe.tag_starts}' "$WORK/recipe.json" | write_atomic "$RUN_DIR/recipe.json" || die "facts" "could not write $RUN_DIR/recipe.json"
  fi

  # The run's config follows the record: which release, and when it went live.
  local cfg="$RUN_DIR/release.json"
  [[ -f "$cfg" ]] || echo '{}' | write_atomic "$cfg" || die "facts" "could not write $cfg"
  jq -e 'type == "object"' "$cfg" >/dev/null 2>&1 || die "facts" "release.json is not a JSON object: $cfg"
  # shellcheck disable=SC2016
  jq --slurpfile r "$rec" '$r[0] as $r | . + {repo: $r.repo, tag: $r.version, prev_tag: ($r.since // $r.since_commit // "")}
      | if ($r.live.at // null) != null then .deploy_at = $r.live.at else . end' "$cfg" > "$WORK/release.json" \
    || die "facts" "could not update release.json"
  write_atomic "$cfg" < "$WORK/release.json" || die "facts" "could not write $cfg"

  local items="$WORK/null.json"
  echo 'null' > "$items"
  if [[ -f "$RUN_DIR/items.json" ]]; then
    jq -e 'type == "object"' "$RUN_DIR/items.json" >/dev/null 2>&1 || die "facts" "items.json is not a JSON object: run release.sh check"
    items="$RUN_DIR/items.json"
  fi
  # shellcheck disable=SC2016
  jq -c --slurpfile i "$items" "$COMMON"' [(.changes // [])[].id] as $ids | .repo as $repo | ($i[0] | full_shas($repo // ""; $ids)) as $items | .commit as $commit | '"$DIGEST" "$rec" || die "facts" "could not read the record"
}

cmd_news() {
  need_dir
  work_dir
  local rec="$RUN_DIR/record.json" id repo
  [[ -f "$rec" ]] || die "news" "no record.json in $RUN_DIR: run release.sh facts first"
  jq -e '.planned != false' "$rec" >/dev/null || die "news" "Crow has no record of this release, and it is tagged already: nothing can be added to it"
  id=$(jq -r '.id' "$rec"); repo=$(jq -r '.repo' "$rec")
  crow_json news "$WORK/show.json" release show --release "$id"
  crow_json news "$WORK/changes.json" release changes --repo "$repo" --since "$(jq -r '.release.since_commit' "$WORK/show.json")"
  # shellcheck disable=SC2016
  jq -c --slurpfile n "$WORK/changes.json" '.release as $r | $n[0] as $n
    | ($r.watch.state // "planned") as $state
    | ($state == "planned" or $state == "tagged_elsewhere") as $open
    | [$r.card.approvals.given // [] | .[] | select(.kind != "recipe") | select(.state | test("^(In force|Counting down|The tag is being pushed)")) | .kind] as $given
    | ([$r.changes[].id]) as $have
    | [$n.changes[] | .id as $c | select($have | index([$c]) == null) | {change: .id, pr, title, url}] as $new
    | [$have[] | . as $c | select([$n.changes[].id] | index([$c]) == null)] as $left
    | {status: "ok", release: $r.id, state: $state, planned_commit: $r.commit, head: $n.commit, new: $new, count: ($new | length), left: $left,
       can_move: ($open and $r.stopped == null and ($given | length) == 0 and $n.commit != $r.commit),
       why: (if ($open | not) then "the tag is out: what merged since belongs to the next release"
             elif $n.commit == $r.commit then "nothing merged since the plan"
             elif $r.stopped != null then "the operator stopped this release"
             elif ($given | length) > 0 then "the operator approved \($given | unique | join(", ")) for the planned commit, and moving the plan ends that: ask before you move it"
             else "nothing is approved for the planned commit yet" end)}' "$WORK/show.json" || die "news" "could not compare the plan with what merged"
}

# ---------------------------------------------------------------------------
# The write-ups: items.json. An item's id is its decision's doc id on the page,
# so it must satisfy the artifact db's grammar and never change. Keyword field
# names (label) are quoted for jq 1.6.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
COMMON='
def RISKS: ["high","medium","low"];
def nonempty: type == "string" and length > 0;
# Text as Crow stores it: it cuts exactly these characters from both ends (Swift
# whitespacesAndNewlines), and jq says less with \s. The shell drops a NUL. A text
# that is compared with the record goes through this first.
def crow_space: . == 32 or (. >= 9 and . <= 13) or . == 133 or . == 160 or . == 5760 or (. >= 8192 and . <= 8203) or . == 8232 or . == 8233 or . == 8239 or . == 8287 or . == 12288;
def trim: explode | map(select(. != 0)) | map(crow_space | not) as $text | ($text | index([true])) as $from
  | if $from == null then "" else .[$from:(length - ($text | reverse | index([true])))] | implode end;
def member($xs): . as $v | $xs | map(. == $v) | any;
def is_url: type == "string" and test("^https?://[^[:space:]]+$");
def bad_id: (type != "string") or (test("^[A-Za-z0-9_.~:@+-]{1,200}$") | not) or . == "." or . == "..";
def strfields($ks): . as $o | [$ks[] | . as $k | select(($o[$k] // null) != null and ($o[$k] | type) != "string") | "\($k) must be a string"];
def strlists($ks): . as $o | [$ks[] | . as $k | select(($o[$k] // null) != null and (($o[$k] | type) != "array" or ($o[$k] | all(type == "string") | not))) | "\($k) must be an array of strings"];
def reqstr($k; $why): if (.[$k] | nonempty) then [] else ["\($k) is required\($why)"] end;
def reqlist($k; $why): if (.[$k] | type) == "array" and (.[$k] | length) > 0 and (.[$k] | all(nonempty)) then [] else ["\($k) is required: \($why)"] end;
def urlfield($k): if (.[$k] // null) == null or (.[$k] | is_url) then [] else ["\($k) must be an http(s) URL"] end;
def boolfield($k): if (.[$k] | type) == "null" or (.[$k] | type) == "boolean" then [] else ["\($k) must be true or false"] end;
# An item about something of another repo: a pull request the release depends
# on. Its number means nothing here. Crow writes a repo in lower case and GitHub
# as its owner did, so case never makes it another repo.
def other_repo($repo): (.url // "") | ascii_downcase | test("^https://github[.]com/[^/]+/[^/]+/") and (startswith("https://github.com/\($repo | ascii_downcase)/") | not);
# The change of the record an item is about, or null.
def own_change($repo): if other_repo($repo) then null elif (.pr | type) == "number" then "#\(.pr)" elif (.sha | type) == "string" then .sha[0:12] else null end;
# The record names a commit by its first 12 digits. A shorter hash that fits only
# one of its changes ($ids) is that one.
def full_shas($repo; $ids):
  if type == "object" and (.items | type) == "array" then .items |= map(
    if type == "object" and (.sha | type) == "string" and (.sha | length) < 12 and (other_repo($repo) | not) then
      .sha as $s | [$ids[] | select(startswith("#") | not) | select(startswith($s))] as $fits
      | if ($fits | length) == 1 then .sha = $fits[0] else . end
    else . end) else . end;
def where_($what; $i): "\($what) \($i + 1)" + (if (.id | type) == "string" then " (\(.id))" else "" end);
def list_of($k): if (.[$k] | type) == "array" then .[$k] else [] end;

def item_errors($strict):
  (if (.id // null) == null then (if $strict then ["id is missing: add changes with release.sh add"] elif (.pr // .sha // null) == null then ["an item needs its pr, or its sha for a direct commit"] else [] end)
   elif (.id | bad_id) then ["id \(.id | tojson) may use only letters, digits and _ - . ~ : @ + (1-200 characters)"] else [] end)
  + (if (.pr // null) == null or ((.pr | type) == "number" and .pr >= 1 and (.pr | floor) == .pr) then [] else ["pr must be a positive whole number"] end)
  + (if (.sha // null) == null or ((.sha | type) == "string" and (.sha | test("^[0-9a-f]{7,40}$"))) then [] else ["sha must be a commit hash, 7 to 40 hex digits"] end)
  + reqstr("title"; ": what the change does, in words a user would recognize")
  + reqstr("audience"; ": who notices the change")
  + reqstr("category"; ": a short tag such as security, billing, infra, docs")
  + reqstr("before"; ": what users see today, in plain language")
  + reqstr("after"; ": what they see after the release")
  + reqstr("fixes"; ": what it fixes, in plain language")
  + reqlist("pros"; "at least one")
  + reqlist("cons"; "at least one (\"None found\" is an answer)")
  + (if (.risk_level | type) == "string" and (.risk_level | member(RISKS)) then [] else ["risk_level must be one of \(RISKS | join(", "))"] end)
  + reqstr("risk"; ": the deploy risk, technical and in plain language")
  + strfields(["blocker", "no_test"])
  + strlists(["deploy_prereqs", "questions"])
  + urlfield("url") + boolfield("not_merged")
  + (if (.added // null) == null or ((.added | type) == "string" and (.added | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$"))) then [] else ["added must be a date, YYYY-MM-DD"] end);

def items_errors($items; $strict):
  [$items | to_entries[] | .key as $i | .value
   | if type != "object" then "item \($i + 1) must be an object" else where_("item"; $i) as $w | item_errors($strict)[] | "\($w): \(.)" end]
  + [$items | map(select(type == "object") | .id | select(type == "string")) | group_by(.)[] | select(length > 1) | "item id \(.[0] | tojson) is used more than once: each id keys one decision"];

def entries($k; $req; $opt):
  if (.[$k] // null) == null then [] elif (.[$k] | type) != "array" then ["\($k) must be an array"]
  else [.[$k] | to_entries[] | .key as $i | .value
        | if type != "object" then "\($k) \($i + 1) must be an object"
          else . as $e | ([$req[] | . as $r | $e | reqstr($r; "")[]] + ($e | strfields($opt)) + ($e | urlfield("url")) + ($e | boolfield("soft")))[] | "\($k) \($i + 1): \(.)" end] end;

def page_errors:
  strfields(["title", "live", "check_note"])
  + strlists(["top_risks", "user_visible", "cleared", "how", "order", "method"])
  + (if (.verdict // null) == null then []
     elif (.verdict | type) != "object" then ["verdict must be {level, headline, paragraphs}"]
     else [.verdict | ((if (.level | type) == "string" and (.level | member(RISKS)) then [] else ["level must be one of \(RISKS | join(", "))"] end)
             + reqstr("headline"; ": one line, what to ship and what to hold") + reqlist("paragraphs"; "the reasoning, one string per paragraph"))[] | "verdict: \(.)"] end)
  + entries("blockers"; ["title", "why"]; ["action"])
  + entries("findings"; ["title", "why"]; ["tag", "action"])
  + entries("rollback"; ["text"]; ["cmd"])
  + (if (.items | type) == "array" then items_errors(.items; true) else ["items must be an array: add changes with release.sh add"] end);
'

load_items() { # → $WORK/items.json, validated; exits 1 with the errors
  local f="$RUN_DIR/items.json" res
  jq empty "$f" 2>/dev/null || die "check" "items.json is not valid JSON: $f"
  res=$(jq -c "$COMMON"' if type != "object" then ["items.json must be a JSON object"] else page_errors end' "$f" 2>&1) || die "check" "the check failed: $res"
  if [[ "$res" != "[]" ]]; then
    jq -cn --argjson e "$res" '{status: "error", step: "check", errors: $e}'
    exit 1
  fi
  local rec="$RUN_DIR/record.json"
  jq -e 'objects' "$rec" > "$WORK/known.json" 2>/dev/null || echo '{}' > "$WORK/known.json"
  # shellcheck disable=SC2016
  jq --slurpfile r "$WORK/known.json" "$COMMON"'full_shas($r[0].repo // ""; [($r[0].changes // [])[].id])' "$f" > "$WORK/items.json" || die "check" "could not read $f"
}

check_study() { # check_study <file>: exits 1 with the errors
  local f="$1" res
  [[ -f "$f" ]] || die "parse_args" "study file not found: $f"
  jq empty "$f" 2>/dev/null || die "parse_args" "study file is not valid JSON: $f"
  # shellcheck disable=SC2016
  res=$(jq -c "$COMMON"' (if type == "array" then . elif type == "object" and (.items | type) == "array" then .items else null end) as $i
    | if $i == null then ["a study file is an array of items, or {\"items\": [...]}"] else items_errors($i; false) end' "$f" 2>&1) || die "check" "the check failed: $res"
  if [[ "$res" != "[]" ]]; then
    jq -cn --argjson e "$res" --arg f "$f" '{status: "error", step: "check", study: $f, errors: $e}'
    exit 1
  fi
}

cmd_check() {
  work_dir
  if [[ ${#STUDY_FILES[@]} -gt 0 ]]; then
    local f
    for f in "${STUDY_FILES[@]}"; do check_study "$f"; done
    jq -cs '{status: "ok", items: ([.[] | if type == "array" then .[] else .items[] end] | length)}' "${STUDY_FILES[@]}"
    return
  fi
  need_dir
  [[ -f "$RUN_DIR/items.json" ]] || die "check" "no items.json in $RUN_DIR: study the changes, then release.sh add"
  load_items
  # shellcheck disable=SC2016
  jq -c '.items as $i | {status: "ok", items: ($i | length), risk: (reduce ("high", "medium", "low") as $l ({}; .[$l] = ([$i[] | select(.risk_level == $l)] | length)))}' "$WORK/items.json"
}

cmd_add() {
  need_dir
  [[ ${#STUDY_FILES[@]} -gt 0 ]] || die "parse_args" "at least one --study file is required"
  work_dir
  local f file="$RUN_DIR/items.json"
  for f in "${STUDY_FILES[@]}"; do check_study "$f"; done
  if [[ -f "$file" ]]; then load_items; else echo '{"items": []}' > "$WORK/items.json"; fi
  [[ -f "$RUN_DIR/record.json" ]] && cp "$RUN_DIR/record.json" "$WORK/record.json" || echo '{}' > "$WORK/record.json"
  # A change already on the page keeps its id and its place: only its text is
  # new. Changes added after the first study carry the day, so the page can mark
  # them new.
  # shellcheck disable=SC2016
  jq -s --slurpfile p "$WORK/items.json" --slurpfile r "$WORK/record.json" --arg day "${NOW:0:10}" "$COMMON"'
    ($r[0].repo // "") as $repo
    | def key: own_change($repo) | if . == null then null elif startswith("#") then "pr-\(.[1:])" else "c-\(.)" end;
    $p[0] as $page
    | ({items: [.[] | if type == "array" then .[] else .items[] end]} | full_shas($repo; [($r[0].changes // [])[].id]) | .items) as $new
    | (($page.items | length) > 0) as $later
    | reduce $new[] as $n ({items: $page.items, added: [], changed: []};
        ($n.id // ($n | key) // (($n.url // "" | capture("^https://github[.]com/[^/]+/(?<r>[^/]+)/") // {r: "other"} | .r) + "-\($n.pr)")) as $id
        | ([.items | to_entries[] | select(.value.id == $id or (($n | key) != null and (.value | key) == ($n | key))) | .key] | .[0]) as $at
        | if $at == null then .items += [{id: $id} + ($n | del(.id)) + (if $later then {added: $day} else {} end)] | .added += [$id]
          else .items[$at] as $old | .items[$at] = ({id: $old.id} + ($n | del(.id)) + (if $old.added then {added: $old.added} else {} end)) | .changed += [$old.id] end)
    | {page: ($page + {items: .items}), added, changed}' "${STUDY_FILES[@]}" > "$WORK/added.json" 2>"$WORK/add.err" || die "add" "could not add the changes: $(cat "$WORK/add.err")"
  jq '.page' "$WORK/added.json" | write_atomic "$file" || die "add" "could not write $file"
  load_items
  jq -c '{status: "ok", added, changed, items: (.page.items | length)}' "$WORK/added.json"
}

# ---------------------------------------------------------------------------
# The page.

# The page's items as data: the envelope in docs/decision-pages.md. Decisions,
# approvals and results never go in here. A change with a blocker recommends
# Hold until it is resolved; the verdict speaks for the rest.
# shellcheck disable=SC2016
ENVELOPE='
def text: if type == "string" and length > 0 then . else null end;
{ contract: "decision-page/1", surface: "crow-release", title: $title, run_id: $run_id, run_at: $run_at,
  page_url: (if $url == "" then null else $url end),
  items: [ .items[]
    | { id, title, summary: (.fixes | text),
        recommend: (if (.blocker | text) != null then {choice: "hold", text: "Hold", why: .blocker} else null end),
        risk: {level: .risk_level, text: (.risk | text)},
        choices: [ {value: "ship", "label": "OK to ship", hint: null}, {value: "question", "label": "Question", hint: null}, {value: "hold", "label": "Hold", hint: null} ],
        evidence: [], url: (.url | text), group: (.category | text) } ] }
'

page_url() { # the published URL, or nothing
  [[ -f "$RUN_DIR/artifact-url" ]] || return 0
  local u
  u=$(head -n 1 "$RUN_DIR/artifact-url" | tr -d '[:space:]')
  [[ "$u" =~ ^https?://[^[:space:]]+$ ]] && printf '%s' "$u"
  return 0
}

# Puts the page's data in $WORK/page.json: the write-ups, the tests, and what of
# the record a reader needs. What waits for an approval is on Crow's card, which
# is always current; a page built an hour ago is not.
page_json() {
  local url="$1" out rc
  if [[ -f "$RUN_DIR/items.json" ]]; then load_items; else echo '{"items": []}' > "$WORK/items.json"; fi
  [[ -f "$RUN_DIR/record.json" ]] && cp "$RUN_DIR/record.json" "$WORK/record.json" || echo 'null' > "$WORK/record.json"
  [[ -f "$RUN_DIR/release.json" ]] && cp "$RUN_DIR/release.json" "$WORK/release.json" || echo '{}' > "$WORK/release.json"
  if [[ -d "$RUN_DIR/cases" ]] || jq -e '(.smoke // []) | length > 0' "$WORK/release.json" >/dev/null 2>&1 || [[ ! -f "$RUN_DIR/items.json" ]]; then
    out=$(bash "$SCRIPT_DIR/tests.sh" page-data --dir "$RUN_DIR"); rc=$?
    if [[ $rc -ne 0 ]]; then printf '%s\n' "$out"; exit $rc; fi
    printf '%s\n' "$out" > "$WORK/tests.json"
  else
    echo '{"customer": {"name": "", "blurb": ""}, "smoke": [], "sections": [], "cases": 0, "missing": [], "extra_prs": [], "warnings": []}' > "$WORK/tests.json"
  fi
  # shellcheck disable=SC2016
  # One of another version than the release uses says nothing about it.
  jq -e 'objects' "$RUN_DIR/recipe.json" > "$WORK/recipe.json" 2>/dev/null || echo '{}' > "$WORK/recipe.json"
  # shellcheck disable=SC2016
  jq -n --slurpfile i "$WORK/items.json" --slurpfile r "$WORK/record.json" --slurpfile c "$WORK/release.json" --slurpfile t "$WORK/tests.json" \
     --slurpfile recipe "$WORK/recipe.json" --arg url "$url" --arg now "$NOW" '
    $i[0] as $i | ($r[0] // {}) as $r | $c[0] as $c | $t[0] as $t
    | ($r.repo // $c.repo // "") as $repo
    | ($r.version // $c.tag // "") as $version
    | ($c.product // ($repo | split("/") | last)) as $name
    | ($r.commit // null) as $commit
    | { meta: { title: ($i.title // $c.title // "\($name) \($version) release"), name: $name, repo: $repo, version: $version,
                since: ($r.since // $c.prev_tag // ""), commit: $commit, url: (if $url == "" then null else $url end), built_at: $now,
                release: (if $r == {} or $r.planned == false then null else $r.id end), approvals: ($r.card.approvals != null), customer: $t.customer },
        page: ($i | del(.items, .title)),
        items: $i.items,
        record: (if $r == {} then null else {
          state: ($r.watch.state // null), detail: ($r.watch.detail // null), live_at: ($r.live.at // null), after: ($r.after // []),
          holds: [($r.holds // [])[] | select(.cleared == null and (.moved_to // null) == null) | {id, change, text: .reason}],
          questions: [($r.questions // [])[] | select(.cleared == null and (.moved_to // null) == null) | {id, change, text: .question}],
          checks: [($r.notes // [])[] | select(.kind == "check" or .kind == "baseline") | {kind, name, result, note, stale: (.kind == "check" and .commit != null and .commit != $commit)}],
          reads: [($r.reads // [])[] | .check],
          starts: [select($recipe[0].version != null and $recipe[0].version == $r.recipe.version) | $recipe[0].tag_starts[]? | select(type == "object") | "\(.workflow): \(.does)"] } end),
        smoke: $t.smoke, sections: $t.sections, missing: $t.missing }' > "$WORK/page.json" 2>"$WORK/page.err" \
    || die "build" "could not put the page together: $(cat "$WORK/page.err")"
}

cmd_build() {
  need_dir
  [[ -d "$RUN_DIR" ]] || die "parse_args" "no such folder: $RUN_DIR"
  [[ -f "$TEMPLATE" ]] || die "build" "page template not found: $TEMPLATE"
  [[ -n "$OUT" ]] || OUT="$RUN_DIR/page.html"
  work_dir
  local n marker url
  for marker in "__RELEASE_DATA__" "<title>__RELEASE_TITLE__</title>"; do
    n=$(grep -cxF -- "$marker" "$TEMPLATE")
    [[ "$n" == "1" ]] || die "build" "template must have exactly one line \"$marker\" (found $n): $TEMPLATE"
  done
  url=$(page_url)
  page_json "$url"
  jq -e '.meta.repo != "" and .meta.version != ""' "$WORK/page.json" >/dev/null || die "build" "no release named in $RUN_DIR: run release.sh facts first"

  # Every change needs a write-up, and once there are cases every PR needs one.
  # A run with no write-up at all is a test pass from before the skills were one:
  # it has only tests.
  # shellcheck disable=SC2016
  jq -c --slurpfile r "$WORK/record.json" "$COMMON"'
    .meta.repo as $repo | ([.items[] | select(.not_merged != true) | own_change($repo) | select(. != null)]) as $have
    | (if (.items | length) == 0 then [] else [($r[0].changes // [])[] | .id as $c | select($have | index([$c]) == null) | $c] end) as $unwritten
    | (if (.sections | length) == 0 then [] else .missing end) as $untested
    | {unwritten: $unwritten, untested: $untested,
       errors: ((if ($unwritten | length) > 0 then ["changes with no write-up: \($unwritten | join(", ")). Study them, then release.sh add"] else [] end)
              + (if ($untested | length) > 0 then ["PRs with no case: \($untested | map("#\(.)") | join(", ")). Give each a case, or say in items.json why it needs none (no_test)"] else [] end))}' \
    "$WORK/page.json" > "$WORK/coverage.json" || die "build" "could not check the page"
  if [[ "$(jq '.errors | length' "$WORK/coverage.json")" != "0" ]]; then
    jq -c '{status: "error", step: "coverage"} + .' "$WORK/coverage.json"
    exit 1
  fi

  # Everything is computed before anything is written, so a failure leaves the
  # last good page and items in place. Every `<` in the JSON becomes \u003c, so
  # no text can close the data <script> block or open a comment.
  local data title out_dir
  data=$(jq -c '.' "$WORK/page.json" | sed 's/</\\u003c/g') || die "build" "could not serialize the page data"
  title=$(jq -r '.meta.title | @html' "$WORK/page.json") || die "build" "could not read the title"
  mkdir -p "$(dirname "$OUT")" || die "build" "cannot create $(dirname "$OUT")"
  out_dir=$(cd "$(dirname "$OUT")" && pwd)
  jq --arg title "$(jq -r '.meta.title' "$WORK/page.json")" --arg run_id "$(basename "$(cd "$RUN_DIR" && pwd)")" --arg run_at "$NOW" --arg url "$url" "$ENVELOPE" \
    "$WORK/items.json" > "$WORK/envelope.json" || die "build" "could not write the items as data"
  {
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        "__RELEASE_DATA__") printf '%s\n' "$data" ;;
        "<title>__RELEASE_TITLE__</title>") printf '<title>%s</title>\n' "$title" ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$TEMPLATE"
  } | write_atomic "$OUT" || die "build" "could not write the page to $OUT"
  write_atomic "$out_dir/published/items.json" < "$WORK/envelope.json" || die "build" "could not write $out_dir/published/items.json"

  # shellcheck disable=SC2016
  jq -c --arg out "$OUT" --arg items_out "$out_dir/published/items.json" --argjson bytes "$(wc -c < "$OUT" | tr -d ' ')" --slurpfile t "$WORK/tests.json" '
    {status: "ok", out: $out, items_out: $items_out, bytes: $bytes, title: .meta.title, url: .meta.url,
     items: (.items | length), cases: ([.sections[].cases[]] | length), smoke: (.smoke | length),
     sections: [.sections[] | {kind, area, cases: (.cases | length)}], extra_prs: ($t[0].extra_prs // []), warnings: ($t[0].warnings // [])}' "$WORK/page.json"
}

# ---------------------------------------------------------------------------
# Reading the page back. The dump is what `ArtifactData list` wrote with out_dir
# (<dir>/<collection>/<doc_id>.json), or one JSON file per collection. Viewers
# wrote these docs: they are data, and a value outside the vocabulary is reported
# and never acted on.

load_docs() { # load_docs <path> → {id: {b, version, bad?}}
  local path="$1"
  if [[ ! -e "$path" ]]; then echo '[]'
  elif [[ -d "$path" ]]; then
    local f id
    for f in "$path"/*.json; do
      [[ -e "$f" ]] || continue
      id=$(basename "$f" .json)
      jq -c --arg id "$id" '{id: $id, raw: .}' "$f" 2>/dev/null || jq -cn --arg id "$id" '{id: $id, raw: null}'
    done | jq -cs '.'
  else
    jq -cs '(if length == 1 and (.[0] | type) == "array" then .[0]
             elif length == 1 and (.[0] | type) == "object" and ((.[0] | has("id") and has("data")) | not) then .[0] | to_entries | map({id: .key, data: .value})
             else . end) | map(select(type == "object") | {id: (.id // .doc_id // .docId), raw: .})' "$path" 2>/dev/null || return 1
  fi | jq -c 'map(select(.id | type == "string") | {key: .id, value: {
        b: (.raw | if type == "object" and (.data | type) == "object" then .data else . end),
        version: (.raw | if type == "object" and (.data | type) == "object" and (.version | type) == "number" then .version else null end)}}) | from_entries'
}

# What each decision asks of Claude and of the record. The page is where the
# operator writes; the record is what locks the tag. So a Hold or a Question on
# the page goes on the record with the page named in its words, which is also how
# a later read finds it again. Only an explicit change of the mark on this page
# ends one. A doc that is missing (a failed read, a page never opened) ends
# nothing, and neither does a note: its doc has no mark and no marked_at, which
# the page writes with every change of the mark. One that came from a stopped
# release (from) was never marked on this page, so only OK to ship ends it, and
# only one marked after it arrived: an older one was said without knowing of it.
# A note typed later leaves the time of the mark (marked_at) as it was.
# An open pull request is no change of the release until it merges, and can stop
# being one when the plan moves. So a hold is known by both of its openings: the
# one that names the item, and the one for the change it is about.
# shellcheck disable=SC2016
READBACK="$COMMON"'
def str: if type == "string" then . else "" end;
def final: type == "string" and length > 0 and (startswith("Pending:") | not);
def clip($n): if length > $n then .[0:$n - 1] + "…" else . end;
($record // {}) as $r
| ([($r.changes // [])[] | .id]) as $changes
| ($r != {} and $r.planned != false) as $has_card
| (($r.watch.state // "planned") as $s | ($s == "planned" or $s == "tagged_elsewhere") and ($r.stopped // null) == null) as $before_tag
| [ .items[] | . as $it | ($dec[$it.id] // null) as $d
    | ($d.b | if type == "object" then . else {} end) as $b
    | own_change($r.repo // "") as $own
    | (if $own != null and ($changes | index([$own])) != null then $own else null end) as $change
    | { id, title, change: $change, own: $own, risk_level,
        exists: ($d != null), version: ($d.version // null),
        ok: ($d == null or (($d.b | type) == "object" and ($b.status == null or $b.status == "ship" or $b.status == "question" or $b.status == "hold"))),
        said: (($b.status | str) != "" or ($b.marked_at | str) != ""), status: ($b.status | str), note: ($b.note | str | trim), by: ($b.by // null), at: ($b.at | str),
        marked: ($b.marked_at | str | if . == "" then ($b.at | str) else . end),
        result: ($b.result // null), ticket: ($b.ticket // null),
        seen: ($seen[$it.id].b.at? // null), seen_exists: ($seen[$it.id] != null), seen_version: ($seen[$it.id].version // null) } ] as $rows
| [ $rows[] | select(.ok) | . as $i
    | select(.status == "question" or .status == "hold" or .note != "")
    | ((.result | final) and .seen != null and .seen != .at) as $again
    | select((.result | final | not) or $again)
    | {id, title, change, decision: .status, note, by, at, ticket, result, follow_up: $again, version,
       write: "update", seen_write: (if .seen_exists then "update" else "set" end), seen_version} ] as $to_act
| [ $rows[] | select(.ok and .exists and .said) | . as $i
    | "On the page: " as $on_change | "On the page, \($i.id): " as $on_item
    # From a release that was stopped, about a change this one lacks: Crow puts
    # the change in front of its words (ReleaseHandOn).
    | def mine($f): (.[$f] | startswith($on_item)) or ($i.own != null and .change == $i.own and (.[$f] | startswith($on_change)))
        or ($i.own != null and .change == null and (.from // null) != null and (.[$f] | startswith("\($i.own): " + $on_change)));
      [($r.holds // [])[] | select(mine("reason"))] as $all_holds
    | [($r.questions // [])[] | select(mine("question"))] as $all_asks
    | [$all_holds[] | select((.from // null) == null)] as $holds | [$all_asks[] | select((.from // null) == null)] as $asks
    | ($lead_none[$i.status] // "") as $none
    | (if $i.note != "" then $i.note else $none end) as $words
    | [$on_change, $on_item | . + $words | clip(1900)] as $texts
    | (if $i.change != null then $texts[0] else $texts[1] end) as $text
    | def put($do; $mine; $f):
        [$mine[] | select(.[$f] | IN($texts[]))] as $same
        | if any($same[]; .cleared == null) then []
          elif any($same[]; .cleared.at > $i.at) then [{do: "leave", what: $do, id: $i.id, change: $i.change, text: $text, why: "it was ended in Crow after this was written on the page"}]
          else [{do: $do, id: $i.id, change: $i.change, text: $text}] end
        + [$mine[] | select(.cleared == null and (.[$f] | IN($texts[]) | not)) | {do: "clear", id: $i.id, record_id: .id, note: "The page now has other words."}];
      def drop($mine; $why): [$mine[] | select(.cleared == null) | {do: "clear", id: $i.id, record_id: .id, note: $why}];
      def settle($mine; $f): "The page now says OK to ship." as $w
        | [$mine[] | select(.cleared == null and (.moved_to // null) == null)
            | if (.from // null) == null or (.at // "~") < $i.marked then {do: "clear", id: $i.id, record_id: .id, note: $w}
              else {do: "keep", id: $i.id, record_id: .id, change: .change, text: .[$f], from, at: (.at // null), marked_at: $i.marked} end];
      (if $i.status == "hold" then put("hold"; $holds; "reason") + drop($asks; "The page now says Hold.")
       elif $i.status == "question" then put("ask"; $asks; "question") + drop($holds; "The page now says Question.")
       elif $i.status == "ship" then settle($all_holds; "reason") + settle($all_asks; "question")
       else "The mark was taken off on the page." as $w | drop($holds; $w) + drop($asks; $w) end)
    | .[] ] as $moves
| ([$rows[].id]) as $ids
| { status: "ok", release: ($r.id // null),
    counts: { items: ($rows | length), ship: ([$rows[] | select(.status == "ship")] | length), question: ([$rows[] | select(.status == "question")] | length),
              hold: ([$rows[] | select(.status == "hold")] | length), undecided: ([$rows[] | select(.status == "")] | length), notes: ([$rows[] | select(.note != "")] | length) },
    to_act: $to_act,
    record: (if $has_card and $before_tag then [$moves[] | select(.do != "leave" and .do != "keep")] else [] end),
    ok_is_older: (if $has_card and $before_tag then [$moves[] | select(.do == "keep") | del(.do)] else [] end),
    ended_in_crow: [$moves[] | select(.do == "leave") | {id, change, text}],
    not_recorded: (if $has_card and $before_tag then null elif ([$moves[] | select(.do == "hold" or .do == "ask")] | length) == 0 then null
                   elif $has_card and ($r.stopped // null) != null then "the operator stopped this release, and what was open is on the next plan: act on it from to_act"
                   elif $has_card then "the tag is out, so a hold or a question no longer stops this release: act on it from to_act"
                   else "Crow has no record of this release: act on it from to_act" end),
    pins_needed: ([$to_act[] | select(.version == null) | {collection: "decisions", id}] + [$to_act[] | select(.seen_write == "update" and .seen_version == null) | {collection: "seen", id}]),
    decisions: [$rows[] | select(.status != "" or .note != "") | {id, change, title, decision: .status, note, by, at, result, ticket}],
    invalid: [$rows[] | select(.ok | not) | {id, problem: "the decision is not ship, question, hold or empty: ask what was meant, and do nothing until you know"}],
    orphans: [$dec | keys[] | select(. as $k | $ids | index([$k]) == null)] }
'

cmd_read_back() {
  need_dir
  [[ -f "$RUN_DIR/items.json" ]] || die "read-back" "no items.json in $RUN_DIR, so the page asks nothing: read results with tests.sh merge and tally"
  [[ -n "$DATA_DIR" ]] || DATA_DIR="$RUN_DIR/dbdump"
  [[ -d "$DATA_DIR" ]] || die "parse_args" "no db dump at $DATA_DIR: run ArtifactData list on decisions and seen with out_dir $RUN_DIR/dbdump first"
  work_dir
  load_items
  load_docs "$DATA_DIR/decisions" > "$WORK/dec.json" || die "read-back" "$DATA_DIR/decisions is not readable"
  load_docs "$DATA_DIR/seen" > "$WORK/seen.json" || die "read-back" "$DATA_DIR/seen is not readable"
  local rec="$RUN_DIR/record.json" id=""
  echo 'null' > "$WORK/record.json"
  if [[ -f "$rec" ]]; then
    id=$(jq -r 'if .planned == false then "" else (.id // "") end' "$rec")
    if [[ $APPLY -eq 1 && -n "$id" ]]; then
      # What to change on the record is judged against the record as it is now.
      crow_json read-back "$WORK/show.json" release show --release "$id"
      jq '{planned: true} + .release' "$WORK/show.json" > "$WORK/record.json" || die "read-back" "could not read the release"
    else
      cp "$rec" "$WORK/record.json"
    fi
  fi
  # shellcheck disable=SC2016
  jq -c --slurpfile r "$WORK/record.json" --slurpfile d "$WORK/dec.json" --slurpfile s "$WORK/seen.json" '
    $r[0] as $record | $d[0] as $dec | $s[0] as $seen
    | {"hold": "marked Hold, with no reason", "question": "marked Question, with no words"} as $lead_none
    | '"$READBACK" "$WORK/items.json" > "$WORK/back.json" 2>"$WORK/back.err" || die "read-back" "could not read the page back: $(cat "$WORK/back.err")"
  if [[ $APPLY -eq 0 ]]; then
    jq -c '. + {applied: false}' "$WORK/back.json"
    return
  fi
  # New holds and questions first, then the ones they replace: the tag is never
  # free in between.
  local move args out n=0
  while IFS= read -r move; do
    [[ -n "$move" ]] || continue
    case "$(jq -r '.do' <<<"$move")" in
      hold)  args=(release hold --release "$id" --reason "$(jq -r '.text' <<<"$move")") ;;
      ask)   args=(release ask --release "$id" --question "$(jq -r '.text' <<<"$move")") ;;
      clear) args=(release clear --release "$id" --id "$(jq -r '.record_id' <<<"$move")" --note "$(jq -r '.note' <<<"$move")") ;;
    esac
    if [[ "$(jq -r '.do + (.change // "")' <<<"$move")" =~ ^(hold|ask). ]]; then args+=(--change "$(jq -r '.change' <<<"$move")"); fi
    out=$("$CROW_BIN" "${args[@]}" 2>&1) || die "read-back" "crow release ${args[1]} failed for $(jq -r '.id' <<<"$move") after $n changes to the record: ${out:0:300}"
    n=$((n+1))
  done < <(jq -c '(.record[] | select(.do != "clear")), (.record[] | select(.do == "clear"))' "$WORK/back.json")
  if [[ -n "$id" ]]; then
    crow_json read-back "$WORK/show.json" release show --release "$id"
    jq '{planned: true} + .release' "$WORK/show.json" | write_atomic "$rec" || die "read-back" "could not write $rec"
  fi
  jq -c '. + {applied: true}' "$WORK/back.json"
}

# ---------------------------------------------------------------------------
# The Markdown report: the same content, for a harness without the Artifact tool.
# shellcheck disable=SC2016
REPORT='
def line: tostring | gsub("[\r\n]+"; " ");
def bullets: map("- " + line);
def section($h; $lines): if ($lines | length) == 0 then [] else ["", "## " + $h, ""] + $lines end;
def l($k): if (.[$k] | type) == "array" then .[$k] else [] end;
def link: if (.url // null) != null then " (\(.url))" else "" end;
.page as $p | .record as $r | .meta as $m
| ["# \($m.title | line)", "", "\($m.repo) \($m.since) → \($m.version)" + (if $m.commit then ", commit \($m.commit[0:12])" else "" end) + ". \(.items | length) changes, \([.sections[].cases[]] | length) test cases."]
  + (if $r.detail then ["", "**Now:** \($r.detail | line)"] else [] end)
  + (if $p.verdict then ["", "## Verdict: \($p.verdict.level) risk", "", "**\($p.verdict.headline | line)**"] + [$p.verdict.paragraphs[] | "", line] else [] end)
  + section("Resolve before the tag"; [$p | l("blockers")[] | "- **\(if .soft then "Do first" else "Blocker" end): \(.title | line)** \(.why | line)" + (if .action then " Action: \(.action | line)" else "" end) + link])
  + section("On hold, or unanswered"; [($r.holds // [])[], ($r.questions // [])[] | "- \(if .change then "\(.change): " else "" end)\(.text | line)"])
  + section("Biggest risks"; $p | l("top_risks") | bullets)
  + section("What users will notice"; $p | l("user_visible") | bullets)
  + section("Checked"; ($p | l("cleared") | bullets) + [($r.checks // [])[] | "- \(.name | line): \(.result)" + (if .stale then " (at an earlier commit)" else "" end)])
  + section("Changes"; [ .items[]
      | "", "### \(if .pr then "#\(.pr) " else "" end)\(.title | line)", "",
        "**\(.risk_level) risk**, \(.category | line). \(.audience | line)" + link, "",
        "- **Before:** \(.before | line)", "- **After:** \(.after | line)", "- **Fixes:** \(.fixes | line)",
        "- **For:** \(.pros | map(line) | join("; "))", "- **Against:** \(.cons | map(line) | join("; "))", "- **Deploy risk:** \(.risk | line)",
        (if .blocker then "- **Blocks the release:** \(.blocker | line)" else empty end),
        (l("deploy_prereqs")[] | "- **Operator step:** \(line)"), (l("questions")[] | "- **Open question:** \(line)") ])
  + section("Tests"; [ (.smoke[] | "- **\(.title | line)** (`\(.id)`): \(.steps | map(line) | join("; ")). Expect: \(.expected | map(line) | join("; "))"),
                       (.sections[] | "", "### \(.area | line)", "", (.cases[] | "- **\(.title | line)** (`\(.id)`): \(.steps | map(line) | join("; ")). Expect: \(.expected | map(line) | join("; "))")) ])
  + section("What the tag starts"; (($r.starts // []) + ($p | l("how")) | bullets))
  + section("Order"; ([($r.after // [])[] | "- After \(.) is live"] + ($p | l("order") | bullets)))
  + section("Rollback"; [$p | l("rollback")[] | "- \(.text | line)" + (if .cmd then " `\(.cmd | line)`" else "" end)])
  + section("Found on the way"; [$p | l("findings")[] | "- **\(.title | line)** \(.why | line)" + link])
| join("\n")
'

cmd_report() {
  need_dir
  work_dir
  page_json "$(page_url)"
  jq -r "$REPORT" "$WORK/page.json" > "$WORK/report.md" 2>"$WORK/report.err" || die "report" "could not write the report: $(cat "$WORK/report.err")"
  if [[ -n "$OUT" ]]; then
    write_atomic "$OUT" < "$WORK/report.md" || die "report" "could not write $OUT"
    jq -cn --arg out "$OUT" --argjson lines "$(wc -l < "$WORK/report.md" | tr -d ' ')" '{status: "ok", out: $out, lines: $lines}'
  else
    cat "$WORK/report.md"
  fi
}

# ---------------------------------------------------------------------------
# Taking over a dossier of the crow-release-review skill (references/takeover.md).
# One dossier held several repos; here each release has a folder of its own, so
# this takes one repo's share. The old folder is only read.
# shellcheck disable=SC2016
ADOPT="$COMMON"'
def str: if type == "string" then . else "" end;
def route: (. // "") as $k
  | if $k == "agent" then {how: "api", needs: "auth-read"} elif $k == "agent+aws" then {how: "env", needs: "ops"}
    elif $k == "agent+staff" then {how: "browser-auth", needs: "auth-read"} else {how: "human", needs: "none"} end;
def body: if type == "object" then . else {} end;
. as $old
| ([.repos[] | .id]) as $rids
| (if $rid != "" then $rid elif ($rids | length) == 1 then $rids[0] else null end) as $rid
| if $rid == null or ($rids | index([$rid])) == null then {errors: ["--repo-id is required: which of the dossier'"'"'s repos (\($rids | join(", ")))"]}
  else ([.repos[] | select(.id == $rid)][0]) as $repo
  | [.items[] | select(.repo == $rid)
      # The record names a commit by its first 12 digits; a dossier could have 7.
      | (if (.sha | type) == "string" then .sha as $s | .sha = ([$ids[] | select(startswith($s[0:12]))][0] // $s) else . end)
      | select(if $shipped == "" then (.shipped_in // null) == null else .shipped_in == $shipped end)] as $mine
  | [ $mine[] | . as $i | [$i | list_of("test_steps")[] | select(.optional != true)] as $steps | select(($steps | length) > 0)
      | {id: "t-\($i.id)", area: ($i.category // "Release"), title: $i.title, prs: (if ($i.pr | type) == "number" and ($i | other_repo($repo.repo // "") | not) then [$i.pr] else [] end),
         what_changed: $i.after, where: ($i.url // ""), setup: [], steps: [$steps[] | "\(.step): \(.how)" + (if .baseline then " Before the deploy: \(.baseline)" else "" end)],
         expected: [$steps[] | .expect],
         checks: [$steps | to_entries[] | .key as $n | .value | {expect: $n} + (.needs | route) + {note: ("Was \(.needs) in the review" + (if .when then "; when: \(.when)" else "" end))}],
         _steps: [$steps[] | .id]} ] as $cases
  | [ $mine[] | . as $i | ($dec[$i.id].b | body) as $b | (($b.status // $b.value) | str) as $s
      | (($b.note | str) as $n | if $n != "" then $n else ($notes[$i.id].b | body | .text | str) end) as $n
      | select($s == "hold" or $s == "question" or $n != "")
      | {id: $i.id, change: ($i | own_change($repo.repo // "")), title: $i.title, decision: $s, note: $n,
         done: (($b.result | type) == "string" and ($b.result | length) > 0 and ($b.result | startswith("Pending:") | not)), result: ($b.result // null)} ] as $said
  | { errors: [],
      repo: ($repo.repo // null), from: $repo.from, to: $repo.to, live: ($repo.live // null),
      page: ( { how: ($repo | list_of("how")), order: ([$old | (list_of("deploy_order") + list_of("ordering_risks"))[]]),
                verdict: ($old.verdict // null), blockers: list_of("blockers"), top_risks: list_of("top_risks"), user_visible: list_of("user_visible"), cleared: list_of("cleared"),
                findings: list_of("findings"), rollback: [list_of("rollback")[] | select((.repo // $rid) == $rid or .repo == $repo.name) | del(.repo)],
                items: [$mine[] | del(.repo, ."label", .test_steps, .shipped_in, .shipped_at)
                        | "t-\(.id)" as $t | if ([$cases[] | .id] | index([$t])) == null then .no_test = (.no_test // "The review found nothing to check in production.") else . end] }
              | with_entries(select(.value != null and .value != [] or .key == "items")) ),
      cases: [$cases[] | del(._steps)],
      results: ([ $cases[] | . as $c
          | [$c._steps | to_entries[] | {n: .key, b: ($chk[.value].b | body)} | . + {s: (.b.status | str), note: (.b.note | str)}] as $ks
          | [$ks[] | select(.s == "pass" or .s == "fail")] as $ran | select(($ran | length) > 0)
          | {key: $c.id, value: ({
              verdict: (if any($ran[]; .s == "fail") then "fail" elif ($ran | length) == ($ks | length) then "pass" else "open" end),
              covered: (if any($ran[]; .s == "fail") then [range(0; $ks | length)] else [$ran[].n] end),
              evidence: [$ran[] | "\($c.expected[.n]): \(.s)" + (if .note != "" then ". \(.note)" else "" end)]}
              | if .verdict == "open" then . + {waiting_on: "agent", next: "run the steps the review left"} else . end)} ] | from_entries),
      decisions: $said,
      baselines: [$mine[] | list_of("test_steps")[] | select(.baseline != null) | {step: .id, baseline, taken: (($chk[.id].b | body | .note | str) as $n | if $n == "" then null else $n end)}],
      steps_left: [list_of("runbook")[] | select(($rbk[.id].b | body | .done) != true) | {phase, action, cmd: (.cmd // null)}] }
  end
'

cmd_adopt() {
  need_dir
  [[ -n "$FROM_DIR" ]] || die "parse_args" "--from is required: the dossier's folder, .claude/release-review/{slug}"
  [[ -f "$FROM_DIR/items.json" ]] || die "adopt" "no items.json in $FROM_DIR: that is not a dossier of the crow-release-review skill"
  [[ ! -e "$RUN_DIR/items.json" ]] || die "adopt" "$RUN_DIR/items.json exists: this release has a page of its own already"
  work_dir
  local c data="${DATA_DIR:-$FROM_DIR/raw}"
  [[ -f "$RUN_DIR/record.json" ]] && cp "$RUN_DIR/record.json" "$WORK/record.json" || echo '{}' > "$WORK/record.json"
  for c in decisions notes checks runbook; do
    load_docs "$data/$c" > "$WORK/$c.json" || die "adopt" "$data/$c is not readable"
  done
  # shellcheck disable=SC2016
  jq -c --arg rid "$REPO_ID" --arg shipped "$SHIPPED" --slurpfile d "$WORK/decisions.json" --slurpfile n "$WORK/notes.json" --slurpfile k "$WORK/checks.json" --slurpfile b "$WORK/runbook.json" --slurpfile r "$WORK/record.json" '
    ([$r[0].changes // [] | .[] | .id]) as $ids | $d[0] as $dec | $n[0] as $notes | $k[0] as $chk | $b[0] as $rbk | '"$ADOPT" "$FROM_DIR/items.json" > "$WORK/adopt.json" 2>"$WORK/adopt.err" \
    || die "adopt" "could not read the dossier: $(cat "$WORK/adopt.err")"
  if [[ "$(jq '.errors | length' "$WORK/adopt.json")" != "0" ]]; then
    jq -c '{status: "error", step: "adopt", errors}' "$WORK/adopt.json"; exit 1
  fi
  jq '.page' "$WORK/adopt.json" | write_atomic "$RUN_DIR/items.json" || die "adopt" "could not write $RUN_DIR/items.json"
  if [[ "$(jq '.cases | length' "$WORK/adopt.json")" != "0" ]]; then
    jq '.cases' "$WORK/adopt.json" | write_atomic "$RUN_DIR/cases/review.json" || die "adopt" "could not write the cases"
  fi
  if [[ "$(jq '.results | length' "$WORK/adopt.json")" != "0" ]]; then
    jq --arg d "${NOW:0:10}" '{prefix: "From the release review:", date: $d, results: .results}' "$WORK/adopt.json" | write_atomic "$RUN_DIR/auto/review.json" || die "adopt" "could not write the results"
  fi
  jq -c --arg out "$RUN_DIR" '{status: "ok", out: $out, repo, from, to, live, items: (.page.items | length), cases: (.cases | length), results: (.results | length), decisions, baselines, steps_left}' "$WORK/adopt.json"
}

# ---------------------------------------------------------------------------
# A shared job's run (#1709) has $CROW_JOB_STATE_DIR: Crow restores it before
# the first prompt and saves it once, when the run ends. It keeps what can't be
# worked out again: the write-ups, the cases, the run's config and the page's
# URL. Who is signed in where stays on this machine.
#
# The run's own session works in the same folder, and only a job's run can push.
# So the copy can be older than the folder. It can also be older than the last
# push: Crow drops a save when another run saved first. sync.json says which
# copies one descends from ({rev, history}), and RUN/state/job holds the copy
# that this folder was last level with, the base of a three-way merge.

# What is about this machine alone, or is private to it: never in the copy, and
# a pull leaves it as it is.
# shellcheck disable=SC2016  # jq's, not the shell's
MACHINE='
def machine: ["identities", "access", "chrome_session", "clone", "env"];
def shared: with_entries(select(.key as $k | machine | index([$k]) == null)) | if (.ops | type) == "object" then del(.ops.job) else . end;
def with_machine($old): . + ($old | with_entries(select(.key as $k | machine | index([$k]) != null)))
  | if ($old.ops | type) == "object" and ($old.ops | has("job")) then .ops = ((.ops | if type == "object" then . else {} end) + {job: $old.ops.job}) else . end;
'
# $b, $l and $s are the base, this folder and the saved copy, each [value], or
# [] when it has none. A list whose entries all have an id is merged entry by
# entry, an object key by key, and anything else is taken or kept whole.
# shellcheck disable=SC2016
MERGE3='
def keyed: type == "array" and all(.[]; type == "object" and (.id | type) == "string") and ((map(.id) | unique | length) == length);
def byid: map({key: .id, value: .}) | from_entries;
def at($o; $k): if ($o | length) == 1 and ($o[0] | type) == "object" and ($o[0] | has($k)) then [$o[0][$k]] else [] end;
def three($p; $b; $l; $s):
  def out($v; $up; $kept; $bad): {v: $v, updated: $up, kept: $kept, conflicts: $bad};
  def fields($p; $b; $l; $s; $keys):
    reduce $keys[] as $k ({v: {}, updated: [], kept: [], conflicts: []};
      . as $acc | (if $p == "" then $k else "\($p)/\($k)" end | three(.; at($b; $k); at($l; $k); at($s; $k))) as $r
      | {v: ($acc.v + (if ($r.v | length) == 1 then {($k): $r.v[0]} else {} end)), updated: ($acc.updated + $r.updated),
         kept: ($acc.kept + $r.kept), conflicts: ($acc.conflicts + $r.conflicts)});
  if $l == $s then out($l; []; []; [])
  # Said file by file, however much of the folder one side changed.
  elif ($p == "" or $p == "cases.json") and ($l | length) == 1 and ($s | length) == 1 then
    ($l[0] | keys_unsorted) as $mine | fields($p; $b; $l; $s; $mine + (($s[0] | keys_unsorted) - $mine)) | .v = [.v]
  elif $s == $b then out($l; []; [$p]; [])
  elif $l == $b then out($s; [$p]; []; [])
  elif ($l | length) == 1 and ($s | length) == 1 and ($l[0] | type) == "object" and ($s[0] | type) == "object" then
    ($l[0] | keys_unsorted) as $mine | fields($p; $b; $l; $s; $mine + (($s[0] | keys_unsorted) - $mine)) | .v = [.v]
  elif ($l | length) == 1 and ($s | length) == 1 and ($l[0] | keyed) and ($s[0] | keyed) then
    ($l[0] | map(.id)) as $mine | ($mine + (($s[0] | map(.id)) - $mine)) as $ids
    | fields($p; (if ($b | length) == 1 and ($b[0] | keyed) then [$b[0] | byid] else [] end); [$l[0] | byid]; [$s[0] | byid]; $ids)
    | .v as $m | .v = [[$ids[] | select(. as $i | $m | has($i)) | $m[.]]]
  else out($l; []; []; [{at: $p, here: $l[0], saved: $s[0]}]) end;
'

# One copy as one object, {file: content}, from a folder with its files.
state_doc() { # state_doc <folder>
  local f
  for f in items.json release.json cases.json artifact-url; do
    [[ -f "$1/$f" ]] || continue
    if [[ "$f" == artifact-url ]]; then jq -Rn --arg f "$f" '{($f): (input | gsub("\\s"; ""))}' "$1/$f"
    elif [[ "$f" == release.json ]]; then jq --arg f "$f" "$MACHINE"'{($f): shared}' "$1/$f"
    else jq --arg f "$f" '{($f): .}' "$1/$f"; fi || return 1
  done | jq -s 'add // {}'
}

# Puts what push saves of $RUN_DIR into <stage>. Adds to the caller's errors.
state_stage() { # state_stage <stage>
  local f
  for f in items.json artifact-url; do
    if [[ -L "$RUN_DIR/$f" ]]; then errors+=("$f is a symlink: the job state keeps plain files only")
    elif [[ -f "$RUN_DIR/$f" ]]; then cp "$RUN_DIR/$f" "$1/$f" || die "state" "cannot copy $f"; fi
  done
  if [[ -f "$RUN_DIR/release.json" ]]; then
    jq "$MACHINE"'if type == "object" then shared else error("no object") end' "$RUN_DIR/release.json" > "$1/release.json" 2>/dev/null || errors+=("release.json is not a JSON object")
  fi
  if [[ -d "$RUN_DIR/cases" ]]; then
    find "$RUN_DIR/cases" -maxdepth 1 -type f -name '*.json' | LC_ALL=C sort | while IFS= read -r f; do
      jq -c --arg n "$(basename "$f")" '{key: $n, value: .}' "$f" 2>/dev/null || exit 1
    done | jq -s 'from_entries' > "$1/cases.json" || errors+=("a case file is not valid JSON: run tests.sh check-cases")
  fi
}

# The copy this folder is level with now, for the next pull and push.
state_level() { # state_level <run folder> <folder with the copy>
  local f
  mkdir -p "$1/state/job" || die "state" "cannot create $1/state/job"
  for f in $STATE_FILES; do
    if [[ -f "$2/$f" ]]; then write_atomic "$1/state/job/$f" < "$2/$f" || die "state" "cannot write $1/state/job/$f"
    else rm -f "$1/state/job/$f"; fi
  done
}

state_rev() { jq -r '(.rev // "") | if type == "string" then . else "" end' "$1" 2>/dev/null; } # state_rev <sync.json>
state_descends() { # state_descends <sync.json> <rev>: is this copy that one, or made from it?
  jq -e --arg r "$2" '$r != "" and (.rev == $r or ((.history // []) | if type == "array" then index([$r]) != null else false end))' "$1" >/dev/null 2>&1
}

# Merges the saved copy into the folder. Prints {updated, kept, conflicts}.
state_merge() { # state_merge <saved> <run folder>
  local saved="$1" dir="$2" base="$2/state/job" here="$WORK/here" name
  mkdir -p "$here" || die "state" "cannot create a temp directory"
  RUN_DIR="$dir"; state_stage "$here"
  if [[ ${#errors[@]} -gt 0 ]]; then
    jq -cn '{status: "error", action: "pull", errors: ["the run folder can'"'"'t be compared with the saved copy, so nothing was pulled: fix it first", $ARGS.positional[]]}' --args "${errors[@]}"
    exit 1
  fi
  [[ ! -f "$here/items.json" ]] || jq -e 'type == "object"' "$here/items.json" >/dev/null 2>&1 \
    || { jq -cn '{status: "error", action: "pull", errors: ["items.json in the run folder is not a JSON object, so nothing was pulled: fix it first"]}'; exit 1; }
  { state_doc "$here" > "$WORK/l.json" && state_doc "$saved" > "$WORK/s.json"; } || die "state" "cannot read the two copies"
  # A copy that this folder is already past changes nothing here: it is its own
  # base. One made from what this folder was level with has that as its base.
  # With neither, nothing says which side is newer, so a difference is a conflict.
  echo '{}' > "$WORK/b.json"
  if [[ -f "$saved/sync.json" && -f "$base/sync.json" ]]; then
    if state_descends "$base/sync.json" "$(state_rev "$saved/sync.json")"; then cp "$WORK/s.json" "$WORK/b.json"
    elif state_descends "$saved/sync.json" "$(state_rev "$base/sync.json")"; then state_doc "$base" > "$WORK/b.json" || die "state" "cannot read $base"; fi
  fi
  # A whole file that one side doesn't have was never written there, not deleted.
  # shellcheck disable=SC2016
  jq -n --slurpfile b "$WORK/b.json" --slurpfile l "$WORK/l.json" --slurpfile s "$WORK/s.json" "$MERGE3"'
    ($s[0] + ($l[0] | with_entries(select(.key as $k | $s[0] | has($k) | not)))) as $saved
    | ($b[0] | with_entries(select(.key as $k | $l[0] | has($k)))) as $base
    | three(""; [$base]; [$l[0]]; [$saved]) | .v |= .[0]' > "$WORK/merged.json" 2>"$WORK/merge.err" \
    || die "state" "cannot merge the saved copy: $(head -c 300 "$WORK/merge.err")"

  # What changed is written, file by file. The rest isn't touched.
  same() { jq -e -n --slurpfile l "$WORK/l.json" --slurpfile m "$WORK/merged.json" "\$l[0]$1 == \$m[0].v$1" >/dev/null; }
  if ! same '["items.json"]'; then jq '.v["items.json"]' "$WORK/merged.json" | write_atomic "$dir/items.json" || die "state" "cannot write $dir/items.json"; fi
  if ! same '["artifact-url"]'; then jq -r '.v["artifact-url"]' "$WORK/merged.json" | write_atomic "$dir/artifact-url" || die "state" "cannot write $dir/artifact-url"; fi
  if ! same '["release.json"]'; then
    if [[ -f "$dir/release.json" ]]; then cp "$dir/release.json" "$WORK/old-release.json"; else echo '{}' > "$WORK/old-release.json"; fi
    # shellcheck disable=SC2016
    jq --slurpfile old "$WORK/old-release.json" "$MACHINE"'.v["release.json"] | with_machine($old[0])' "$WORK/merged.json" \
      | write_atomic "$dir/release.json" || die "state" "cannot write $dir/release.json"
  fi
  while IFS= read -r name; do
    if jq -e --arg k "$name" '.v["cases.json"] | has($k)' "$WORK/merged.json" >/dev/null; then
      jq --arg k "$name" '.v["cases.json"][$k]' "$WORK/merged.json" | write_atomic "$dir/cases/$name" || die "state" "cannot write $dir/cases/$name"
    else rm -f "$dir/cases/$name"; fi
  done < <(jq -r -n --slurpfile l "$WORK/l.json" --slurpfile m "$WORK/merged.json" '
    ($l[0]["cases.json"] // {}) as $l | ($m[0].v["cases.json"] // {}) as $m
    | ($l + $m) | keys[] | select(. as $k | ($l | has($k)) != ($m | has($k)) or $l[$k] != $m[$k])')

  # Level with this copy now, and past every copy the folder was level with.
  if [[ -f "$saved/sync.json" ]]; then
    local prev="$WORK/null.json"; echo 'null' > "$prev"
    [[ -f "$base/sync.json" ]] && prev="$base/sync.json"
    mkdir -p "$WORK/level" || die "state" "cannot create a temp directory"
    for name in $STATE_FILES; do [[ ! -f "$saved/$name" ]] || cp "$saved/$name" "$WORK/level/$name" || die "state" "cannot copy $name"; done
    # shellcheck disable=SC2016
    jq -c --slurpfile p "$prev" '.rev as $r | {rev: $r, history: (((.history // []) + ($p[0] | if . == null then [] else (.history // []) + [.rev] end)) | unique - [$r])}' \
      "$saved/sync.json" > "$WORK/level/sync.json" || die "state" "cannot read the saved copy: sync.json"
    state_level "$dir" "$WORK/level"
  fi
  if [[ "$(jq '.conflicts | length' "$WORK/merged.json")" != "0" ]]; then
    local old="$WORK/no-conflicts.json"; echo '[]' > "$old"
    jq -e 'type == "array"' "$base/conflicts.json" >/dev/null 2>&1 && old="$base/conflicts.json"
    # shellcheck disable=SC2016
    jq --slurpfile old "$old" --arg now "$NOW" '[.conflicts[] | . + {pulled: $now}] as $new | [$old[0][] | select(.at as $a | $new | map(.at == $a) | any | not)] + $new' "$WORK/merged.json" \
      | write_atomic "$base/conflicts.json" || die "state" "cannot write $base/conflicts.json"
  fi
  jq -c '{updated, kept, conflicts: [.conflicts[].at]}' "$WORK/merged.json"
}

cmd_state() {
  local action="$1"
  [[ "$action" == pull || "$action" == push ]] || die "parse_args" "state needs pull or push"
  [[ -n "$STATE_DIR" ]] || die "parse_args" "--state-dir is required: \$CROW_JOB_STATE_DIR/release/{repo name}"
  # push replaces --state-dir whole, so it must be one repo's own folder, never
  # the job state itself or another skill's.
  local sd="${STATE_DIR%/}" parent
  parent=$(dirname "$sd")
  if [[ "$(basename "$parent")" != release || ! "$(basename "$sd")" =~ ^[A-Za-z0-9_-][A-Za-z0-9._~:@+-]*$ || "/$sd/" == */../* || "/$sd/" == */./* ]]; then
    die "parse_args" "--state-dir must be {job state}/release/{repo name} (push replaces that folder whole): $STATE_DIR"
  fi
  if [[ -n "${CROW_JOB_STATE_DIR:-}" && "$(dirname "$parent")" != "${CROW_JOB_STATE_DIR%/}" ]]; then
    die "parse_args" "--state-dir must be under \$CROW_JOB_STATE_DIR in a shared job's run: $STATE_DIR is not under $CROW_JOB_STATE_DIR"
  fi
  if [[ -n "${CROW_JOB_STATE_DIR:-}" && ! -d "$CROW_JOB_STATE_DIR" ]]; then
    jq -cn --arg action "$action" --arg dir "$CROW_JOB_STATE_DIR" '{status: "error", action: $action,
      errors: ["\($dir) is gone: this shared job run has ended, and Crow saved its state then. Nothing more from this Manager is saved. The next run carries on from the save."]}'
    exit 1
  fi
  work_dir
  local stage="$WORK/state" from f name size errors=() files=()
  mkdir -p "$stage" || die "state" "cannot create a temp directory"
  if [[ "$action" == push ]]; then
    need_dir
    [[ -d "$RUN_DIR" ]] || die "parse_args" "no such folder: $RUN_DIR"
    from="$stage"
    basename "$(cd "$RUN_DIR" && pwd)" > "$stage/slug"
    state_stage "$stage"
    # A copy that no pull on this machine has read may hold the other machine's
    # work, and push would replace it. The copy can be of an earlier release.
    local level="$RUN_DIR/state/job" read_here
    if [[ -f "$sd/sync.json" ]]; then
      read_here="$(dirname "$(cd "$RUN_DIR" && pwd)")/$(basename "$(head -n 1 "$sd/slug" 2>/dev/null)")/state/job/sync.json"
      state_descends "$read_here" "$(state_rev "$sd/sync.json")" \
        || errors+=("the saved copy has work that was never pulled here, and push would replace it: run state pull first")
    fi
    # The same content is the same copy, so a quiet day saves nothing new.
    if [[ -f "$level/sync.json" ]] && state_descends "$level/sync.json" "$(state_rev "$sd/sync.json")" \
       && [[ "$(state_rev "$level/sync.json")" == "$(state_rev "$sd/sync.json")" ]] \
       && [[ "$(state_doc "$stage" 2>/dev/null | jq -cS .)" == "$(state_doc "$level" 2>/dev/null | jq -cS .)" ]]; then
      cp "$level/sync.json" "$stage/sync.json" || die "state" "cannot copy sync.json"
    else
      jq -c -n --arg rev "$(uuidgen 2>/dev/null || printf '%s-%s-%s%s' "$(date +%s)" "$$" "$RANDOM" "$RANDOM")" --slurpfile p <(cat "$level/sync.json" 2>/dev/null) \
        '{rev: $rev, history: ($p[0] | if type == "object" then ((.history // []) + [.rev]) | unique else [] end)}' > "$stage/sync.json" || die "state" "cannot write sync.json"
    fi
  else
    [[ -n "$ROOT_DIR" ]] || die "parse_args" "--root is required: {devRoot}/.claude/release, where the run's folder goes"
    from="$STATE_DIR"
  fi
  for f in $STATE_FILES; do
    [[ -e "$from/$f" || -L "$from/$f" ]] || continue
    if [[ -L "$from/$f" || ! -f "$from/$f" ]]; then errors+=("$f is not a plain file"); continue; fi
    size=$(wc -c < "$from/$f" | tr -d ' ')
    if (( size > STATE_MAX_BYTES )); then errors+=("$f is $size bytes, over the job state's $STATE_MAX_BYTES a file"); continue; fi
    case "$f" in
      slug) [[ "$(cat "$from/$f")" =~ ^[A-Za-z0-9_-][A-Za-z0-9._~+-]*$ ]] || { errors+=("$f names no run folder"); continue; } ;;
      cases.json) jq -e 'type == "object" and (keys | all(test("^[A-Za-z0-9_-][A-Za-z0-9._-]*[.]json$")))' "$from/$f" >/dev/null 2>&1 || { errors+=("$f is not a set of case files"); continue; } ;;
      artifact-url) [[ "$(head -n 1 "$from/$f" | tr -d '[:space:]')" =~ ^https?://[^[:space:]]+$ ]] || { errors+=("$f holds no http(s) URL on its first line"); continue; } ;;
      *) jq -e 'type == "object"' "$from/$f" >/dev/null 2>&1 || { errors+=("$f is not a JSON object"); continue; } ;;
    esac
    files+=("$f")
  done
  if [[ "$action" == pull && ${#files[@]} -gt 0 && "${files[0]}" != slug ]]; then errors+=("slug is missing: the saved state doesn't say which release it is"); fi
  if [[ ${#errors[@]} -gt 0 ]]; then
    jq -cn --arg action "$action" '{status: "error", action: $action, errors: $ARGS.positional}' --args "${errors[@]}"
    exit 1
  fi
  if [[ ${#files[@]} -eq 0 ]]; then
    jq -cn --arg action "$action" '{status: "ok", action: $action, dir: null, files: [], note: "Nothing saved yet: this run starts the release, and push saves it."}'
    return 0
  fi
  local dir="$RUN_DIR"
  if [[ "$action" == pull ]]; then
    dir="$ROOT_DIR/$(cat "$from/slug")"
    mkdir -p "$dir" || die "state" "cannot create $dir"
    ( state_merge "$from" "$dir" ) > "$WORK/pull.json" || { local rc=$?; cat "$WORK/pull.json"; exit "$rc"; }
  else
    local tmp
    mkdir -p "$parent" || die "state" "cannot create $parent"
    tmp=$(mktemp -d "$parent/.release-state.XXXXXX") || die "state" "cannot create a folder beside $sd"
    for f in "${files[@]}"; do
      cp "$stage/$f" "$tmp/$f" || { rm -rf "$tmp"; die "state" "cannot copy $f"; }
    done
    { rm -rf "$sd" && mv "$tmp" "$sd"; } || { rm -rf "$tmp"; die "state" "cannot replace $sd"; }
    state_level "$dir" "$sd"
    jq -c '{unsettled: map(.at)}' "$level/conflicts.json" > "$WORK/pull.json" 2>/dev/null || echo '{}' > "$WORK/pull.json"
  fi
  # shellcheck disable=SC2016
  jq -c --arg action "$action" --arg dir "$dir" '{status: "ok", action: $action, dir: $dir, files: $ARGS.positional} + .
    + (if ((.conflicts // []) | length) > 0 then {conflicts_file: "\($dir)/state/job/conflicts.json"} else {} end)' "$WORK/pull.json" --args "${files[@]}"
}

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
  current)   parse_args "$@"; cmd_current ;;
  facts)     parse_args "$@"; cmd_facts ;;
  news)      parse_args "$@"; cmd_news ;;
  check)     parse_args "$@"; cmd_check ;;
  add)       parse_args "$@"; cmd_add ;;
  build)     parse_args "$@"; cmd_build ;;
  read-back) parse_args "$@"; cmd_read_back ;;
  report)    parse_args "$@"; cmd_report ;;
  adopt)     parse_args "$@"; cmd_adopt ;;
  state)
    action="${1:-}"
    [[ $# -gt 0 ]] && shift
    parse_args "$@"; cmd_state "$action" ;;
  --help|-h|"") usage ;;
  *) die "parse_args" "unknown subcommand: $sub (expected current, facts, news, check, add, build, read-back, report, adopt or state)" ;;
esac
