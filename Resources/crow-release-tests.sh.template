#!/usr/bin/env bash
# crow-release, the tests half (CROW-1724, crow#2020): the cases, their runs and
# their results. The other half, the record and the page, is release.sh. What to
# test, running the checks and judging a failure are the skill's: SKILL.md and
# references/testing.md.
#
#   sources     --dir RUN --path CLONE [--customer-label L] [--refresh]
#                       save the text of every PR in the release (RUN/record.json
#                       says which) and of the issues they close, split out the
#                       customer-label PRs, and write regressions.json: earlier
#                       "... test pass findings" epics' sub-issues that this
#                       release fixes, and those still open
#   fixes       --dir RUN [--refresh]
#                       turn regressions.json into cases/fixes.json: one case
#                       per fixed finding, id "fix:{owner}:{repo}:{N}". Refuses to
#                       overwrite an existing fixes.json without --refresh
#   gaps        --dir RUN --from PREV_RUN [--have local,ops,member] [--refresh | --report]
#                       carry-over: an earlier release's open, blocked and failed
#                       cases as RUN/cases/carry-over.json (ids "{version}:{id}",
#                       test-org/staging checks rerouted to local when --have
#                       local). Cases carried from another release stay, and
#                       edited ones of this PREV_RUN are only written again with
#                       --refresh. --report writes nothing: it says how each old
#                       fail stands in this release
#   check-cases --dir RUN
#                       validate cases/*.json: schema, ids, checks routing
#   card        --dir RUN [--data DIR] [--reopen CASE] [--dry-run]
#                       list the cases as tests of Crow's release record, send
#                       their results, and print what Crow says is approved
#                       (may_run) and what still waits for the operator. Fails
#                       while a PR has neither a case nor a no_test reason.
#                       may_finish: a case whose change has run: only what is
#                       left of it and reads. --reopen: run a case again. It
#                       uses up the approval the case ran under, so one that
#                       changes something needs a new one. The checks that wait
#                       for a date (deploy+1d or later) go to Crow with it: Crow
#                       keeps their clock, and starts a session when they are
#                       due. later: where each stands
#   merge       --dir RUN [--data DIR]
#                       fold every agent result source (RUN/auto/*.json) and the
#                       last db dump into one result per case, and print the
#                       ArtifactData write batches; an unreadable source or an
#                       unknown case id is an error, never dropped
#   tally       --dir RUN [--data DIR]
#                       counts from an `ArtifactData list` dump of `results`,
#                       the open and blocked cases grouped by who they wait on,
#                       and the statuses the operator set
#   mirror      --dir RUN [--data DIR] [--out F]
#                       render the tally as static HTML (RUN/mirror.html) for
#                       the profile's results mirror
#   page-data   --dir RUN
#                       the page's Tests tab, for `release.sh build`
#   sign-in     --dir RUN --identity admin|member [--email E] [--url U] [--wait S]
#                       open a HEADED Chromium on this machine at the sign-in
#                       URL (release.json sign_in.url, or --url); the operator
#                       signs in, never the agent. Saves the session to
#                       RUN/state/auth/{identity}.json (mode 600, never
#                       printed) and records who it is under identities. A
#                       different email or org_id than expected is an error, and
#                       the file is deleted. Needs PLAYWRIGHT_PATH
#   sign-out    --dir RUN
#                       delete RUN/state/auth/ and say which identities it held
#   loopback-probe --dir RUN [--who chrome] [--windows a,b] [--port P] [--wait S]
#                       serve http://127.0.0.1:P/rt-probe/{nonce} until each
#                       window has opened {url}/{label}, and record which did: a
#                       browser that can't is not on this machine, so loopback
#                       sign-ins can't be approved in it
#   ops-baseline --dir RUN [--runner CMD] [--refresh] [--now T]
#                       run every `how: ops` check's query over its baseline
#                       window (the N days before release.json deploy_at) and
#                       record the counts in RUN/ops/baseline.json. Exits 1
#                       when a sign-in expired, a query failed, or a "drops"
#                       check matched nothing before the deploy. It and ops-run
#                       ask the card first, and query only cases it lets run
#                       (may_run, may_finish). not_allowed names the others, and
#                       why. A release Crow has no record of has no card
#   due         --dir RUN [--now T]
#                       every check with a `when`: due now, later (with its
#                       date), or done (an ops check already run)
#   ops-run     --dir RUN [--runner CMD] [--now T] [--rerun]
#                       run the ops checks that are due and not run yet, judge
#                       each against its baseline and trend, record it in
#                       RUN/ops/runs.json, and write RUN/auto/ops-{date}.json. An
#                       expired sign-in is waiting_on access, never a fail. A
#                       check that waited for a date runs only in the session
#                       that Crow started for it (CROW_SESSION_ID)
#   ops-left    --dir RUN [--now T]
#                       for a daily "{slug} ops re-checks" job that an older
#                       version of this skill made: which checks may still run
#                       (RUN/ops/left.json). Crow removes the job once none is.
#                       Any check that is later or due counts, whatever runs it.
#                       left_out names those that ended without a run
#
# RUN is {devRoot}/.claude/release/{name}-{version}. A folder from before the two
# release skills were one, {devRoot}/.claude/release-test/{slug}, works too: the
# cases and results are the same.
#
# Each subcommand prints one JSON object and exits 0 on success, 1 when the
# cases fail validation or something the operator or the agent must act on
# stopped it, 2 on a usage or environment error. Result docs read back from the
# page never fail tally: viewers wrote them, so they are reported, not trusted.
# Requires jq 1.6 or newer; sources needs git and gh (GH_BIN), card and
# the ops- commands need crow (CROW_BIN), sign-in and loopback-probe need node
# (NODE_BIN). --now (YYYY-MM-DDTHH:MM:SSZ, default the current UTC time) is the
# clock `when` is judged against.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_DIR=""
OUT=""
DATA_DIR=""
REPO=""
REPO_PATH=""
TAG=""
PREV=""
CUSTOMER_LABEL=""
REFRESH=0
FROM_DIR=""
HAVE=""
REPORT=0
IDENTITY=""
EMAIL=""
SIGN_URL=""
WAIT=""
PORT=""
WHO="chrome"
WINDOWS=""
GH_BIN="${GH_BIN:-gh}"
NODE_BIN="${NODE_BIN:-node}"
NOW=""
RUNNER=""
RERUN=0
REOPEN=""
DRY_RUN=0
CROW_BIN="${CROW_BIN:-crow}"

die() { # die <step> <message>
  jq -cn --arg step "$1" --arg msg "$2" '{status:"error", step:$step, message:$msg}'
  exit 2
}

usage() {
  sed -n '2,105p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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
      --dir)            RUN_DIR="${2:-}"; shift 2 ;;
      --out)            OUT="${2:-}"; shift 2 ;;
      --data)           DATA_DIR="${2:-}"; shift 2 ;;
      --path)           REPO_PATH="${2:-}"; shift 2 ;;
      --customer-label) CUSTOMER_LABEL="${2:-}"; shift 2 ;;
      --refresh)        REFRESH=1; shift ;;
      --report)         REPORT=1; shift ;;
      --from)           FROM_DIR="${2:-}"; shift 2 ;;
      --have)           HAVE="${2:-}"; shift 2 ;;
      --identity)       IDENTITY="${2:-}"; shift 2 ;;
      --email)          EMAIL="${2:-}"; shift 2 ;;
      --url)            SIGN_URL="${2:-}"; shift 2 ;;
      --wait)           WAIT="${2:-}"; shift 2 ;;
      --port)           PORT="${2:-}"; shift 2 ;;
      --who)            WHO="${2:-}"; shift 2 ;;
      --windows)        WINDOWS="${2:-}"; shift 2 ;;
      --now)            NOW="${2:-}"; shift 2 ;;
      --runner)         RUNNER="${2:-}"; shift 2 ;;
      --rerun)          RERUN=1; shift ;;
      --reopen)         REOPEN="${2:-}"; shift 2 ;;
      --dry-run)        DRY_RUN=1; shift ;;
      --help|-h)        usage ;;
      *) die "parse_args" "unknown argument: $1" ;;
    esac
  done
  require_jq_16
  [[ -n "$RUN_DIR" ]] || die "parse_args" "--dir is required: the run folder, {devRoot}/.claude/release/{name}-{version}"
  if [[ -z "$NOW" ]]; then
    NOW=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  elif [[ ! "$NOW" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    die "parse_args" "--now must be a UTC time, YYYY-MM-DDTHH:MM:SSZ: $NOW"
  fi
}

# Large JSON goes to jq through files, not --argjson: a big release's cases
# or db dump could pass the argument-length limit.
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

# ---------------------------------------------------------------------------
# Shared jq. Case ids are the page db's doc ids, so they must satisfy its
# doc-id grammar. Keyword field names (label) are quoted for jq 1.6.
# shellcheck disable=SC2016  # $vars below are jq's, not the shell's
COMMON='
def HOWS: ["public","browser-public","api","cli","ci","local","browser-auth","human","env","ops"];
def NEEDS: ["none","auth-read","prod-write","cost","org-wide","external","member","chrome","test-org","staging","ops","next-release"];
def TESTABILITY: ["ui","cli","api","public-page","ops-only","not-manually-testable"];
def RISKS: ["high","medium","low"];
def STATUSES: ["pass","fail","blocked","skip","superseded"];
def WAITS: ["operator","agent","access","time"];
# What an ops check expects of its count after the deploy, against the
# baseline: fewer (to at most `limit` a day, default 0), more, at least one
# (or `limit`), or about the same (within a factor of 2).
def TRENDS: ["drops","rises","present","steady"];
def nonempty: type == "string" and length > 0;
def member($xs): . as $v | $xs | map(. == $v) | any;
def bad_id: (type != "string") or (test("^[A-Za-z0-9_.~:@+-]{1,200}$") | not) or . == "." or . == "..";
def id_msg: "id \(tojson) may use only letters, digits and _ - . ~ : @ + (1-200 characters): it is the case'"'"'s doc id in the page db";
def strlist: type == "array" and (map(type == "string") | all);
def numlist: type == "array" and (map(type == "number" and . >= 1 and . == floor) | all);
# Text as Crow stores it: it cuts exactly these characters from both ends (Swift
# whitespacesAndNewlines), and jq says less with \s. The shell drops a NUL. A text
# that is compared with the record goes through this first.
def crow_space: . == 32 or (. >= 9 and . <= 13) or . == 133 or . == 160 or . == 5760 or (. >= 8192 and . <= 8203) or . == 8232 or . == 8233 or . == 8239 or . == 8287 or . == 12288;
def trim: explode | map(select(. != 0)) | map(crow_space | not) as $text | ($text | index([true])) as $from
  | if $from == null then "" else .[$from:(length - ($text | reverse | index([true])))] | implode end;
def arr: if type == "array" then . else [] end;
def obj: if type == "object" then . else {} end;
# Cases written by `fixes` re-verify an earlier pass'"'"'s fixed findings. They
# get their own section and never count toward the release'"'"'s PR coverage.
def FIXES_AREA: "Fixes from earlier passes";
def is_fix: (.fix // null) != null;
# When a check can run: "deploy" (as soon as the release is live) or
# "deploy+Nd", N days after release.json deploy_at.
def when_ok: type == "string" and test("^deploy(\\+[1-9][0-9]?d)?$");
def when_secs: if . == "deploy" then 0 else (capture("^deploy\\+(?<n>[0-9]+)d$").n | tonumber) * 86400 end;
def days_ok: type == "string" and test("^[1-9][0-9]?d$");
def days_of: capture("^(?<n>[0-9]+)d$").n | tonumber;
def iso_ok: type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
def deploy_ts($rel): ($rel | obj | .deploy_at // null) | if iso_ok then fromdateiso8601 else null end;
def okey($id; $e): "\($id)#\($e)";
# A check'"'"'s due time: deploy_at plus its when. With no deploy_at, "deploy"
# checks are due and later ones have no date (null).
# An ops check that compares a daily rate with its baseline (rises, steady)
# needs a full day of logs after the deploy, so it is never due before
# deploy+1d, whatever its when says.
def due_at($dep):
  (if .when == "deploy" then ($dep // 0) elif $dep == null then null else $dep + (.when | when_secs) end) as $at
  | if $at != null and $dep != null and .how == "ops" and (.trend == "rises" or .trend == "steady")
    then ([$at, $dep + 86400] | max) else $at end;
def day_of: todate | .[0:10];
# A check that waits for a date: days after the deploy, at least one. One that is
# due with the deploy (0) is part of the test run itself.
def days_after: due_at(0) / 86400 | ceil;
# Crow counts from when it saw the version live, which can differ from a
# deploy_at that was set by hand. $crow: {"case#expected": when Crow says}.
def due_by($crow; $key; $dep): if ($crow[$key] | iso_ok) then ($crow[$key] | fromdateiso8601) else due_at($dep) end;
def is_later: type == "object" and ((.when // null) | when_ok) and days_after > 0;
# The checks (of one case) that wait for a date: input a checks array, →
# {later: [{expect, when, at}] soonest first, runnable: how many can run now}.
def timing($dep; $now):
  [ .[] | select(type == "object") ] as $ks
  | [ $ks[] | select((.when // null) | when_ok) | {expect, when, at: due_at($dep)} ] as $timed
  | { later: ([ $timed[] | select(.at == null or .at > $now) ] | sort_by(.at // 1e12)),
      runnable: (([ $ks[] | select(((.when // null) | when_ok) | not) ] | length)
                 + ([ $timed[] | select(.at != null and .at <= $now) ] | length)) };
def time_next: "\(.when) (" + (if .at == null then "set deploy_at in release.json" else (.at | day_of) end) + "): expected[\(.expect)]";
def by_person: .how == "human";
def fmt_idx: map("expected[\(.)]") | join(", ");
# Input: the checks of one case. Who has the expected results that are $left:
# time, when every check of theirs waits for a date or the next release. The
# operator, when each has a check and all that can run now are a person'"'"'s.
# Otherwise the agent.
def left_to($left; $dep; $now):
  [ .[] | select(type == "object" and (.expect | IN($left[]))) ] as $ks
  | ($ks | timing($dep; $now)) as $tm
  | [ $ks[] | select(((.when // null) | when_ok | not) or (due_at($dep) | . != null and . <= $now)) ] as $due
  | [ $due[] | select(.needs != "next-release") ] as $can
  | if ($can | length) == 0 and ($tm.later | length) > 0 then {waiting_on: "time", next: ($tm.later[0] | time_next)}
    elif ($can | length) == 0 and ($due | length) > 0 then {waiting_on: "time", next: "the next release: \([$due[].expect] | unique | fmt_idx)"}
    elif ($can | length) > 0 and ($can | all(by_person)) and ($left - [$ks[].expect] | length) == 0
      then {waiting_on: "operator", next: "check \([$can[].expect] | unique | fmt_idx) yourself"}
    else {waiting_on: "agent", next: "cover \($left | fmt_idx)"} end;
# What a check runs on: only how says that it is a build on this machine. A
# staging or a test org that is reached any other way is a system others share.
def on_local: .how == "local";
# What a check does beyond reading. A write to a throwaway local database isn'"'"'t
# one, and a person looking as a member or in a test org changes nothing. With
# needs test-org or staging nobody said that it only reads. Money and messages
# count wherever it runs: a local build that calls a paid model still spends.
def effect:
  if .needs == "cost" then "spends" elif .needs == "external" then "reaches_people"
  elif on_local or (by_person and (.needs == "member" or .needs == "test-org" or .needs == "staging")) then empty
  elif .needs | . == "prod-write" or . == "org-wide" or . == "member" or . == "test-org" or . == "staging" then "writes" else empty end;
# With no checks nobody said what it needs, so it could do anything.
def effects: if (.checks | arr | length) == 0 then ["reaches_people", "spends", "writes"] else [.checks | arr | .[] | select(type == "object") | effect] | unique end;
# The expected results that running a case again is about: those of its checks
# that change something, or all of them when it only reads.
def at_stake:
  ([.checks | arr | .[] | select(type == "object") | select([effect] | length > 0) | .expect] | unique) as $x
  | if ($x | length) > 0 then $x else [range(0; .expected | arr | length)] end;
def set_off: . == "skip" or . == "superseded";
# Input: one result of a source, for a case with these $stake that $changes
# something or not. Was that run? "yes", "no", or "unclear": it checked none of
# what changes something, and doesn'"'"'t say (changed) whether it got that far.
def was_run($stake; $changes):
  (.covered | arr) as $c
  | if any($c[]; . as $i | $stake | index([$i]) != null) then "yes"
    elif $changes and (.changed | type) == "boolean" then (if .changed then "yes" else "no" end)
    elif ($c | length) == 0 and (.verdict == "pass" or .verdict == "fail") then "yes"
    elif $changes and (.verdict | set_off | not) then "unclear" else "no" end;
# The baseline recorded for one ops check (input: the check), or null when
# none was taken or it was taken for another query, window or deploy time.
def base_for($bl; $id; $deploy):
  . as $k
  | (($bl | obj | .checks | obj)[okey($id; $k.expect)] // null)
  | if . != null and .query == $k.query and ((.log_groups // []) == ($k.log_groups // []))
       and .days == (($k.baseline // "7d") | if days_ok then days_of else 7 end) and .deploy_at == $deploy
    then . else null end;
'

# shellcheck disable=SC2016
VALIDATE="$COMMON"'
def check_errors($n):
  if (. // null) == null then empty
  elif type != "array" then "checks must be an array of {expect, how, needs, note}"
  else to_entries[] | .key as $j | .value
    | if type != "object" then "check \($j + 1) must be an object"
      else
        (if (.expect | type) == "number" and .expect == (.expect | floor) and .expect >= 0 and .expect < $n then empty
         else "check \($j + 1): expect must be the 0-based index of an expected result (0 to \($n - 1))" end),
        (if (.how | type) == "string" and (.how | member(HOWS)) then empty
         else "check \($j + 1): how must be one of \(HOWS | join(", "))" end),
        (if (.needs | type) == "string" and (.needs | member(NEEDS)) then empty
         else "check \($j + 1): needs must be one of \(NEEDS | join(", "))" end),
        (if (.note // null) == null or (.note | type) == "string" then empty
         else "check \($j + 1): note must be a string" end),
        (if (.when // null) == null or (.when | when_ok) then empty
         else "check \($j + 1): when must be deploy or deploy+Nd (deploy+1d, deploy+3d, deploy+7d): when it can run" end),
        (if .how != "ops" then empty
         else
           (if .needs == "ops" then empty else "check \($j + 1): how ops goes with needs ops" end),
           (if (.query | nonempty) then empty
            else "check \($j + 1): an ops check needs a query in the profile'"'"'s ops tool (Corveil: a Logs Insights query)" end),
           (if (.when // null) != null then empty
            else "check \($j + 1): an ops check needs when: deploy, deploy+1d, deploy+3d or deploy+7d" end),
           (if (.trend | type) == "string" and (.trend | member(TRENDS)) then empty
            else "check \($j + 1): an ops check needs trend, one of \(TRENDS | join(", ")): what its count does after the deploy" end),
           (if (.baseline // null) == null or (.baseline | days_ok) then empty
            else "check \($j + 1): baseline must be Nd, the days before the deploy to count over (default 7d)" end),
           (if (.log_groups // null) == null or ((.log_groups | strlist) and (.log_groups | length) > 0) then empty
            else "check \($j + 1): log_groups must be a non-empty list of strings" end),
           (if (.limit // null) == null or ((.limit | type) == "number" and .limit >= 0) then empty
            else "check \($j + 1): limit must be a number, 0 or more" end)
         end)
      end
  end;

# Ops checks against their recorded baselines ($bl: ops/baseline.json).
def ops_errors($bl; $deploy):
  . as $c
  | ([.checks | arr | .[] | select(type == "object" and .how == "ops") | .expect]
     | group_by(.) | .[] | select(length > 1) | "expected[\(.[0])] has more than one ops check: write one query per expected result"),
    (.checks | arr | .[] | select(type == "object" and .how == "ops" and .trend == "drops" and (.query | nonempty))
     | . as $k | base_for($bl; $c.id; $deploy) | select(. != null and .count == 0)
     | "expected[\($k.expect)]: the query matched nothing in the \(.days) days before the deploy, so a drop after it cannot be told from a query that never matches: fix the query or its log_groups, then run ops-baseline again");

def ops_warnings($bl; $deploy):
  . as $c
  | (.checks | arr | .[] | select(type == "object") | . as $k
     | if .how == "ops" and (.query | nonempty) then
         (base_for($bl; $c.id; $deploy)) as $b
         | if $deploy == null then empty
           elif $b == null then "expected[\(.expect)]: no pre-deploy baseline for this query yet: run ops-baseline once the read-only checks are approved and the release is live"
           elif .trend == "steady" and $b.count == 0 then "expected[\(.expect)]: the query matched nothing before the deploy, so \"steady\" only proves it still matches nothing"
           else empty end
       elif .needs == "ops" and .how != "ops" then
         "expected[\(.expect)] needs ops but is routed \(.how | tojson): route it how ops, with a query, trend and when, so ops-baseline and ops-run can run it"
       else empty end);

# The operator approves these words, so all of them have to fit on the card.
def does_errors:
  if (.does // null) == null then empty
  elif (.does | type) != "string" then "does must be a string"
  elif (.does | length > 0 and trim == "") then "does is blank"
  elif (.does | length) > 1900 then "does is longer than 1900 characters: the operator approves all of it, so make it one or two sentences"
  else empty end;

def case_errors($bl; $deploy):
  . as $c
  | (if (.id | bad_id) then (.id | id_msg) else empty end),
    (("title", "area", "what_changed") as $k | select(($c | .[$k] | nonempty) | not) | "\($k) is required"),
    (("steps", "expected") as $k
      | select((($c | .[$k] | type) == "array" and ($c | .[$k] | length) > 0 and ($c | .[$k] | map(nonempty) | all)) | not)
      | "\($k) must be a non-empty list of strings"),
    (if (.setup // null) == null or (.setup | strlist) then empty else "setup must be a list of strings" end),
    (("where", "notes") as $k | select(($c | .[$k] // null) != null and ($c | .[$k] | type) != "string") | "\($k) must be a string"),
    does_errors,
    (if (.prs | numlist) then empty else "prs is required: a list of the release PR numbers this case covers ([] when none)" end),
    (if (.issues // null) == null or (.issues | numlist) then empty else "issues must be a list of issue numbers" end),
    (if (.testability // null) == null or (.testability | member(TESTABILITY)) then empty
     else "testability must be one of \(TESTABILITY | join(", "))" end),
    (if (.risk // null) == null or (.risk | member(RISKS)) then empty else "risk must be one of \(RISKS | join(", "))" end),
    (if (.carried // null) == null then empty
     elif (.carried | type) != "object" or ((.carried.from // null) | nonempty | not) then "carried must be {from, status, note}: written by gaps"
     elif (.carried.status | type) != "string" or ((.carried.status | member(STATUSES + ["open"])) | not) then "carried.status must be one of \(STATUSES + ["open"] | join(", "))"
     else empty end),
    (if (.fix // null) == null then empty
     elif (.fix | type) != "object" or ((.fix.issue // null) | nonempty | not) then "fix must be {issue, url, epic, closed_by}: written by fixes"
     else empty end),
    (.checks | check_errors($c.expected | arr | length)),
    ops_errors($bl; $deploy);

def case_warnings($bl; $deploy):
  if (.checks | type) != "array" or (.checks | length) == 0 then
    "no checks: add one {expect, how, needs} per expected result, so it can run without triaging it again"
  else
    ([.checks[] | select(type == "object") | .expect] as $covered
     | [range(0; (.expected | arr | length))] - $covered | .[]
     | "expected[\(.)] has no check (add one with expect: \(.))"),
    ([.checks[] | select(type == "object") | effect] as $effects
     | if ($effects | length) > 0 and (.does | nonempty | not) then
         "changes something but has no does: say in one or two sentences what running it changes and how that is undone, because the operator approves those words"
       elif ($effects | length) == 0 and (.does | nonempty) and ([.checks[] | select(type == "object") | on_local or by_person] | all | not) then
         "has a does, but its checks only read: give the check that changes something its needs, or take the does out"
       else empty end),
    ops_warnings($bl; $deploy)
  end;

def smoke_errors:
  . as $s
  | (if (.id | bad_id) then (.id | id_msg) else empty end),
    (if (.title | nonempty) then empty else "title is required" end),
    (("steps", "expected") as $k
      | select((($s | .[$k] | type) == "array" and ($s | .[$k] | length) > 0 and ($s | .[$k] | map(nonempty) | all)) | not)
      | "\($k) must be a non-empty list of strings"),
    does_errors,
    (.checks | check_errors($s.expected | arr | length)),
    (.checks | arr | .[] | select(type == "object" and (.how == "ops" or (.when // null) != null))
      | "the smoke test runs right after the deploy: a check with how ops or a when belongs in a case");

def where_($what; $i): "\($what) \($i + 1)" + (if (.id | type) == "string" then " (\(.id))" else "" end);

# Input: {files: [{file, data} | {file, unreadable}], release: {...} | null}
def validate:
  (.release | obj) as $rel
  | (.ops_baseline // null) as $bl
  | ($rel.deploy_at // null | if iso_ok then . else null end) as $deploy
  | [ .files[] | . as $f
      | if .unreadable then
          {errors: ["\($f.file): not valid JSON (one array of cases, or {\"cases\": [...]})"], warnings: [], cases: []}
        else
          (.data | if type == "array" then . elif type == "object" and (.cases | type) == "array" then .cases else null end) as $arr
          | if $arr == null then
              {errors: ["\($f.file): must be an array of cases, or {\"cases\": [...]}"], warnings: [], cases: []}
            else
              {errors: [$arr | to_entries[] | .key as $i | .value
                        | if type != "object" then "\($f.file) case \($i + 1) must be an object"
                          else ("\($f.file) " + where_("case"; $i)) as $w | case_errors($bl; $deploy) | "\($w): \(.)" end],
               warnings: [$arr | to_entries[] | .key as $i | .value | select(type == "object")
                          | ("\($f.file) " + where_("case"; $i)) as $w | case_warnings($bl; $deploy) | "\($w): \(.)"],
               cases: [$arr[] | select(type == "object") | . + {_file: $f.file}]}
            end
        end ] as $per
  | ($rel.smoke // []) as $smoke0
  | (if ($smoke0 | type) == "array" then $smoke0 else [] end) as $smoke
  | [$per[].cases[]] as $cases
  | { errors: (
        [$per[].errors[]]
        + (if (.files | length) == 0 then ["no case files: write cases/<slice>.json first"] else [] end)
        + (if ($smoke0 | type) == "array" then [] else ["release.json smoke must be a list"] end)
        + [$smoke | to_entries[] | .key as $i | .value
           | if type != "object" then "release.json smoke \($i + 1) must be an object"
             else ("release.json " + where_("smoke"; $i)) as $w | smoke_errors | "\($w): \(.)" end]
        + [ ([$smoke[] | select(type == "object") | .id] + [$cases[] | .id]) | map(select(type == "string"))
            | group_by(.) | .[] | select(length > 1)
            | "id \(.[0] | tojson) is used more than once: each id keys one result in the page db" ]),
      warnings: ([$per[].warnings[]]
        + [$smoke | to_entries[] | .key as $i | .value | select(type == "object")
           | ("release.json " + where_("smoke"; $i)) as $w | case_warnings(null; null) | "\($w): \(.)"]
        + (if ($bl | type) == "object" and $bl.unreadable == true then ["ops/baseline.json is not valid JSON: run ops-baseline --refresh"] else [] end)
        + (if $deploy == null and ([$cases[] | .checks | arr | .[] | select(type == "object" and (.how == "ops" or (.when // null) != null))] | length) > 0
           then ["release.json has no deploy_at (YYYY-MM-DDTHH:MM:SSZ, when prod started serving the tag): ops baselines and when dates need it"
                 + (if ($rel.deploy_at // null) != null then "; \($rel.deploy_at | tojson) is not in that form" else "" end)]
           else [] end)),
      cases: $cases,
      smoke: [$smoke[] | select(type == "object")],
      routing: (reduce ($cases[] | .checks | arr | .[] | select(type == "object")) as $k
                  ({how: {}, needs: {}}; .how[$k.how | tostring] += 1 | .needs[$k.needs | tostring] += 1)),
      unrouted: ([$cases[] | select((.checks | type) != "array" or (.checks | length) == 0)] | length) };
'

# Sections: the same area rules build and tally use. Input: the validate
# output plus {release, list}.
# shellcheck disable=SC2016
SECTIONS='
def norm_area($order; $aliases):
  ((. // "") | tostring | split(" / ")[0] | trim) as $a
  | ($a | ascii_downcase) as $al
  | ([$order[] | select(ascii_downcase == $al)] | first)
    // ([$aliases | to_entries[] | (.key | ascii_downcase) as $k | select(($k | length) > 0 and ($al | contains($k))) | .value] | first)
    // $a;

# → {sections: [{kind, area, cases}], customer_prs, cust_name}
def sections($rel):
  ($rel.section_order | arr | map(select(type == "string"))) as $general
  | ($rel.customer | obj) as $cust
  | ($cust.section_order | arr | map(select(type == "string"))) as $cust_order
  | ($cust.prs | arr | map(select(type == "number"))) as $cust_prs
  | ($rel.area_aliases | obj | with_entries(select(.value | type == "string"))) as $aliases
  | [ .cases[]
      | . as $c
      | if is_fix then . + {area: FIXES_AREA, _kind: "general"}
        else
          ($c.area | norm_area($general + $cust_order; $aliases)) as $area
          | ((([$c.prs | arr | .[] | . as $p | $cust_prs | map(. == $p) | any] | any)) or ($area | member($cust_order))) as $is_cust
          | . + {area: (if $is_cust and ($cust_order | length) > 0 and (($area | member($cust_order)) | not) then $cust_order[0] else $area end),
                 _kind: (if $is_cust then "customer" else "general" end)}
        end ] as $cases
  | { sections: [
        ("general", "customer") as $kind
        | (if $kind == "general" then [FIXES_AREA] + $general else $cust_order end) as $order
        | [$cases[] | select(._kind == $kind)] as $mine
        | ($order + ([$mine[].area | select(member($order) | not)] | unique)) as $names
        | $names[] as $name
        | [$mine[] | select(.area == $name) | del(._kind)] as $in
        | select(($in | length) > 0)
        | {kind: $kind, area: $name, cases: $in} ],
      customer_prs: $cust_prs };
'

# Loads $RUN_DIR/cases/*.json and release.json into $WORK/input.json.
load_input() {
  work_dir
  local dir="$RUN_DIR/cases" f b
  : > "$WORK/files.jsonl"
  if [[ -d "$dir" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      b=$(basename "$f")
      jq -cs --arg f "$b" 'if length == 1 then {file: $f, data: .[0]} else {file: $f, unreadable: true} end' "$f" 2>/dev/null \
        >> "$WORK/files.jsonl" \
        || jq -cn --arg f "$b" '{file: $f, unreadable: true}' >> "$WORK/files.jsonl"
    done < <(find "$dir" -maxdepth 1 -type f -name '*.json' | LC_ALL=C sort)
  fi
  local rel="$RUN_DIR/release.json"
  if [[ -f "$rel" ]]; then
    jq -e 'type == "object"' "$rel" >/dev/null 2>&1 || die "load" "release.json is not a JSON object: $rel"
    cp "$rel" "$WORK/release.json"
  else
    echo 'null' > "$WORK/release.json"
  fi
  # The ops baselines (ops-baseline), so check-cases can tell a query that
  # never matched from one that dropped.
  local bl="$RUN_DIR/ops/baseline.json"
  if [[ -f "$bl" ]]; then
    jq -c 'if type == "object" then . else {unreadable: true} end' "$bl" > "$WORK/baseline.json" 2>/dev/null \
      || echo '{"unreadable": true}' > "$WORK/baseline.json"
  else
    echo 'null' > "$WORK/baseline.json"
  fi
  jq -n --slurpfile files "$WORK/files.jsonl" --slurpfile rel "$WORK/release.json" --slurpfile bl "$WORK/baseline.json" \
    '{files: $files, release: $rel[0], ops_baseline: $bl[0]}' > "$WORK/input.json" || die "load" "could not read the case files in $dir"
}

# Runs validation into $WORK/valid.json; returns 1 (after printing the
# errors) when the cases fail.
validate_cases() {
  local out
  out=$(jq -c "$VALIDATE"' validate' "$WORK/input.json" 2>&1) || die "validate" "validation filter failed: $out"
  printf '%s\n' "$out" > "$WORK/valid.json"
  if [[ "$(jq -r '.errors | length' "$WORK/valid.json")" != "0" ]]; then
    jq -c '{status:"error", step:"validate", errors, warnings}' "$WORK/valid.json"
    return 1
  fi
  return 0
}

cmd_check_cases() {
  load_input
  validate_cases || exit 1
  jq -c '{status:"ok", cases: (.cases | length), files: ([.cases[]._file] | unique | length), smoke: (.smoke | length),
          routing, unrouted, warnings}' "$WORK/valid.json"
}

# ---------------------------------------------------------------------------

# Coverage: every PR of the release needs a case, or a reason in items.json
# (`no_test`) why nobody has to test it. Writes $WORK/coverage.json:
# {release: [PR numbers], excused: [PR numbers]}. What is in the release is what
# Crow's record says, as `release.sh facts` last saved it. Only a folder from
# before the two release skills were one has no record: it has prs/list.txt, or,
# for a carry-over run (release.json mode "gaps"), no list at all.
coverage() {
  local list="$RUN_DIR/prs/list.txt" rec="$RUN_DIR/record.json"
  if [[ -f "$rec" ]]; then
    jq -ce 'if (.changes | type) == "array" then [.changes[] | .pr | select(type == "number")] | unique else error("no changes") end' "$rec" > "$WORK/list.json" 2>/dev/null \
      || die "coverage" "record.json doesn't say what is in the release: run release.sh facts again"
  elif jq -e '(. // {}).mode == "gaps"' "$WORK/release.json" >/dev/null 2>&1 || [[ ! -f "$list" ]]; then
    echo '[]' > "$WORK/list.json"
  else
    tr -s '[:space:],' '\n' < "$list" | { grep -E '^[0-9]+$' || true; } | jq -sc 'map(tonumber) | unique' > "$WORK/list.json"
  fi
  if [[ -f "$RUN_DIR/items.json" ]]; then
    jq -c '[(.items // [])[] | select(type == "object" and (.no_test | type) == "string" and (.no_test | length) > 0) | .pr | select(type == "number")]' \
      "$RUN_DIR/items.json" > "$WORK/excused.json" 2>/dev/null || die "coverage" "items.json is not readable: run release.sh check"
  else
    echo '[]' > "$WORK/excused.json"
  fi
  jq -cn --slurpfile l "$WORK/list.json" --slurpfile e "$WORK/excused.json" '{release: $l[0], excused: $e[0]}' > "$WORK/coverage.json"
}

# The page's Tests tab, for `release.sh build`: the smoke test and the cases in
# sections. With no case written yet it is empty, not an error.
cmd_page_data() {
  load_input
  coverage
  if [[ ! -s "$WORK/files.jsonl" ]]; then
    jq -cn --slurpfile c "$WORK/coverage.json" --slurpfile rel "$WORK/release.json" '($rel[0] // {}) as $r
      | {customer: {name: "", blurb: ""}, smoke: [], sections: [], cases: 0, fix_cases: 0, customer_cases: 0,
         release_prs: ($c[0].release | length), missing: ($c[0].release - $c[0].excused), extra_prs: [], warnings: []}'
    return 0
  fi
  validate_cases || exit 1
  # shellcheck disable=SC2016
  jq -c --slurpfile rel "$WORK/release.json" --slurpfile cov "$WORK/coverage.json" "$COMMON$SECTIONS"'
    ($rel[0] | obj) as $r | $cov[0].release as $release
    | sections($r) as $s
    | ([.cases[] | select(is_fix | not) | .prs | arr | .[]] | unique) as $covered
    | ($r.customer | obj) as $cust
    | { customer: {name: (if ($cust.name | nonempty) then $cust.name else ($cust["label"] // "") end),
                   blurb: (if ($cust.blurb | type) == "string" then $cust.blurb else "" end)},
        smoke: .smoke,
        sections: [$s.sections[] | .cases |= map(del(._file))],
        cases: (.cases | length),
        fix_cases: ([.cases[] | select(is_fix)] | length),
        customer_cases: ([$s.sections[] | select(.kind == "customer") | .cases[]] | length),
        release_prs: ($release | length),
        missing: ($release - $covered - $cov[0].excused),
        extra_prs: (if ($release | length) == 0 then [] else $covered - $release end),
        warnings: (.warnings
          + (if ($cust.blurb_html // null) != null then ["release.json customer.blurb_html is not rendered; put plain text in customer.blurb"] else [] end)) }
  ' "$WORK/valid.json" 2>"$WORK/page-err" || die "page-data" "could not assemble the cases: $(cat "$WORK/page-err")"
}

# ---------------------------------------------------------------------------
# The card (crow#2020): the cases as the tests of Crow's release record, so the
# operator approves them on the release's card, and their results as they come
# in. A case that changes something is a test of its own, with what it does in
# words. Cases that only read are one test per area, those on a local build are
# one, and those only a person can do are one: 90 cases must not become 90
# lines on the card. The smoke test runs against production like any other, so
# it is on the card the same way. Nothing here approves; may_run is what Crow
# says is approved, and nothing else may run.
#
# An approval covers the exact words of a test. So a test is sent with its words
# when it is new or they changed, and with only a result when that is what
# changed. RUN/card.json remembers which tests this run put there, so a test the
# operator or another session noted is never touched.
#
# One approval is one run of a case that changes something. Crow uses an
# approval up when a result arrives, so a run Crow hasn't heard of has to count
# here: a case has run once a source (RUN/auto) covers what changes something or
# says that it got that far (changed), or the page has its result, whichever
# comes first. One that doesn't say counts as run. --reopen is the only way to
# run it again. It uses up an approval that is still unused, opens the test with
# the words it has now, and moves the old run's results out of RUN/auto into
# RUN/card.json (reopened), so neither they nor the page's old status count as
# the new run.
#
# A case set to skip or superseded is not in may_run, approved or not. Crow keeps
# the approval of a skipped test, so the skip is what counts here, and only
# --reopen ends it, once the page no longer says so.

# shellcheck disable=SC2016
CARD="$COMMON$SECTIONS"'
def clip($n): if length > $n then .[0:$n - 1] + "…" else . end;
def oneline: gsub("\\s+"; " ") | trim;
def words: (if (.does | nonempty) then .does
            else ([.checks | arr | .[] | select(type == "object") | select([effect] | length > 0) | .note | select(nonempty)] | join("; "))
              | if length > 0 then . else null end end);
# Input: the cases and the smoke test. → {id: {status, ran, unclear, off, page, auto, old}}.
# `ran`: it changed something, or may have, whatever its verdict: a write that
# timed out is a run. `unclear`: nothing says which. $had: what had run before,
# so a result that was written over still counts.
# `old` are the results to set aside when this case is the one that is opened
# again. `off`: somebody decided that it isn'"'"'t run. That holds until it is
# opened again, also when the page is cleared or its dump is missing.
def states($page; $srcs; $was; $skipped; $had; $reopen):
  [ (.smoke[], .cases[]) | . as $c | at_stake as $stake | ((effects | length) > 0) as $changes
    | ($page[$c.id] // "open") as $p
    | ($was[$c.id] // null) as $w
    | ($w != null and $w.done != true) as $again
    | ($again and ($w.was | arr | index([$p]) != null)) as $stale
    | [ $srcs[] | .source as $s | .data as $d | ($d.results | obj | .[$c.id]) | select(type == "object")
        | {source: $s, prefix: ($d.prefix // null), date: ($d.date // null), result: .} ] as $all
    | [ $all[] | select(.result | was_run($stake; $changes) != "no") ] as $runs
    | ([$all[] | .result | was_run($stake; $changes)]) as $said
    | [$c.checks | arr | .[] | select(is_later) | .expect] as $late
    | ($changes and $c.id != $reopen and (($had | index([$c.id])) != null or ($said | index(["yes"])) != null
        or (($stale | not) and ($p == "pass" or $p == "fail")))) as $sure
    | ($changes and $c.id != $reopen and ($sure | not) and (($said | index(["unclear"])) != null
        or ($p == "blocked" and ($stale | not) and ($said | index(["no"])) == null))) as $unclear
    | ([range(0; $c.expected | arr | length)] - [$all[].result.covered | arr | .[]]) as $left
    # As merge judges it: pass and fail only when every expected result is covered.
    | (if ($left | length) > 0 then "open"
       elif any($all[]; .result.verdict == "fail") then "fail"
       elif any($runs[]; .result.verdict == "pass") or any($all[]; .source == "later-card" and .result.verdict == "open") then "pass" else "open" end) as $auto
    | {key: $c.id, value: (
        {page: $p, auto: $auto, old: [$all[] | select((.result | was_run($stake; $changes) != "no") or .result.verdict == "fail" or (.result.verdict | set_off)
                 or any(.result.covered | arr | .[]; . as $i | $late | index([$i]) != null))],
         unclear: $unclear, sure: $sure, ran: ($sure or $unclear),
         off: ($c.id != $reopen and (($p | set_off)
               or (($p == "open" or $p == "blocked" or $stale) and (any($all[]; .result.verdict | set_off) or ($skipped | index([$c.id])) != null))))}
        + if $c.id == $reopen then {status: "open"}
          else {status: (if $stale or ($changes and $p == "open") then $auto else $p end)} end
        + {pending: ($c.id == $reopen or ($again and ($sure | not) and ($runs | length) == 0 and ($stale or $p == "open")))} )} ] | from_entries;
# Input: the release, as Crow shows it. Why nothing more is run for it, or null.
def over:
  .run as $run
  | ([.actions | arr | .[] | select(.kind == "rollback" or (.kind == "rerun" and .outcome != "not_done"))] | last) as $back
  | if (.card.approvals.stopped // .stopped // null) != null then "stopped"
    # Crow closes one whose checks all have a result, and opens it again for more.
    elif (.closed // null) != null and .closed.tested != true then "closed"
    elif (.replaced // null) != null then "replaced"
    elif (.rollback | obj | .approval // null) != null then "being_rolled_back"
    elif $back == null or $back.kind != "rollback" or $back.during_deploy == true
         or (($run | obj | .attempt // 1) > ($back.attempt // 1)) then null
    elif $back.outcome == "done" then "rolled_back"
    # It failed or was never reported, so what is live is not known until the
    # operator says on the card that this version still is.
    elif any(.choices | arr | .[]; .kind == "test" and (.at // "") >= ($back.finished_at // "")) then null
    else "half_rolled_back" end;
# Input: the release. Why its tests can'"'"'t run yet, or null once it is out. With a
# red check the operator says on the card to go on to the tests. When Crow has no
# way to look, $deploy_at in release.json says that somebody did.
def not_live($deploy_at):
  (.watch | obj) as $w | ($w.state // "planned") as $s
  | if ($s | IN("live", "published", "nothing_to_deploy")) then null
    elif ($s | IN("live_with_failed_check", "published_with_failed_check"))
         and any(.choices | arr | .[]; .kind == "test" and (.at // "") >= ($w.since // "")) then null
    elif $s == "cant_tell" and $w.reason == "no_live_check" and ($deploy_at | iso_ok) then null
    else $s end;
def result_of($st):
  [.cases[] | $st[.] // "open"] as $r
  | if ($r | length) == 0 then "open"
    elif any($r[]; . == "fail") then "failed"
    elif any($r[]; . == "open" or . == "blocked") then "open"
    elif any($r[]; . == "pass") then "passed" else "skipped" end;
# A case in the words of a line that many cases share. Its id is in there, so the
# words say exactly which cases an approval covers.
def entry: "\(.title | oneline | gsub(";"; ",") | clip(150)) (\(.id))";
# Input: the cases that share the line $name. → its tests. A line that is
# approved, or has a result, keeps its words and only the cases they name. Every
# other case goes on a line that is still open to change, or on a new one
# ("…, part 2"), and waits there for its own approval.
def lines($name; $head; $there; $st; $on):
  sort_by(.id) as $all
  | ($name + ", part ") as $more
  | ([ $there[] | . as $l
       | (if .title == $name then 1
          elif (.title | startswith($more)) and (.title | ltrimstr($more) | test("^[0-9]{1,4}$")) then (.title | ltrimstr($more) | tonumber)
          else null end) as $n
       | select($n != null) | {n: $n, name: .title, does: (.does // ""), approval, result, moved_to} ] | sort_by(.n)) as $mine
  | (reduce $mine[] as $l ({taken: [], rows: [], loose: []};
      .taken as $taken
      | ($l.does | ltrimstr($head) | split("; ")) as $in
      | [$in[] | capture("\\((?<id>[^() ]+)\\)$") | .id] as $named
      # A case that has a result was run under these words, also when its title
      # changed since. One that has none was not approved under the new title.
      | [$all[] | select(.id | IN($taken[]) | not)
         | select((entry | IN($in[])) or ((.id | IN($named[])) and ($st[.id] // "open") != "open")) | .id] as $hits
      | if ($l.result == null and $l.approval == null and $l.moved_to == null and ({cases: $hits} | result_of($st)) == "open") then .loose += [$l.name]
        else
          # Never approved: it only holds what ran all the same.
          [$hits[] | select(($on | not) or $l.approval != null or $l.moved_to != null or ($st[.] // "open") != "open")] as $keep
          | if ($keep | length) > 0 or ($l.result != null and any($all[]; .id | IN($named[])))
            then .taken += $keep | .rows += [{name: $l.name, does: $l.does, cases: $keep}] else . end
        end)) as $kept
  | [$all[] | select(.id | IN($kept.taken[]) | not)] as $rest
  | (reduce $rest[] as $c ([];
      if length > 0 and ($head | length) + ([(.[-1][], $c) | entry | length + 2] | add) <= 1900 then .[-1] += [$c] else . + [[$c]] end)) as $new
  | ($kept.loose + [([range(1; ($mine | length) + ($new | length) + 1)] - [$mine[].n])[] | if . == 1 then $name else "\($more)\(.)" end]) as $names
  | $kept.rows + [$new | to_entries[] | {name: $names[.key], does: ($head + ([.value[] | entry] | join("; "))), cases: [.value[].id]}]
  | .[] | . + {described: true, effects: []};
# What a case ran under stays its test when its text is put right: an approval
# covers a name and words, so under a new name the run would look unapproved.
# A case that has not run, or is opened again, goes by the text it has now.
def own_name: "\(.title | oneline | clip(180)) (\(.id))";
def reads_line: "Read-only checks: ";
# Input: a case. → {test, stays} for the test of its own that Crow has, or null.
def own_test($there; $state; $reopen):
  . as $c | own_name as $now | $state[$c.id] as $s
  | ([ $there[] | select((.title | endswith(" (\($c.id))")) and (.title | startswith(reads_line) | not) or .title == $now) ]
      | sort_by((.approval // null) != null, (.result // null) != null, .title == $now) | last) as $t
  | if $t == null then null
    else {test: $t, stays: ($c.id != $reopen and (($t.moved_to // null) != null or ($t.result // null) != null
            or (($t.approval // null) != null and ($s.ran or $s.status != "open"))))} end;
# Input: a case that only reads. → the line it ran on, when that is one of the
# read-only lines: its area may be another one now. A line of another kind
# allowed something else, so it is not counted.
def ran_on($there; $state; $reopen):
  . as $c
  | if $c.id == $reopen or $state[$c.id].status == "open" then null
    else first($there[] | select((.title | startswith(reads_line)) and ((.approval // null) != null or (.result // null) != null)
             and ((.does // "") | split("; ") | any(endswith("(\($c.id))"))))
           | .title | sub(", part [0-9]{1,4}$"; "")) // null end;
# → [{name, does, effects, cases}]: the smoke test, then the cases in page order.
# `was`: the name Crow has for it, when that is not its name any more.
# $there: the tests Crow has. $st: each case with its status. $on: the card
# takes approvals.
def tests($rel; $there; $state; $on; $reopen):
  ($state | map_values(.status)) as $st |
  sections($rel) as $s
  | ([.smoke[] | . + {area: "Smoke test"}] + [$s.sections[] | .area as $a | .cases[] | . + {area: $a}]
      | map(. + {_own: own_test($there; $state; $reopen)})) as $cases
  # A does is never dropped: with checks that only read, it is shown all the same.
  | [$cases[] | select(._own.stays == true or (effects | length) > 0 or ((.does | nonempty) and (.checks | all(on_local or by_person) | not)))] as $changing
  | [($cases - $changing)[] | . + {_line: ran_on($there; $state; $reopen)}] as $rest
  | [$rest[] | select(._line == null and (.checks | all(by_person)))] as $person
  | ($rest - $person) as $reads
  | [$reads[] | select(._line == null and (.checks | all(on_local or by_person)))] as $local
  | [ $changing[] | (words != null and (.checks | arr | length) > 0) as $said
      | ._own as $own | own_name as $now
      | (if $own.stays then $own.test.title else $now end) as $name
      | {name: $name, was: (if $own != null and $own.test.title != $name then $own.test.title else null end)}
      # It says no longer that it changes anything, but its run was one that did.
      + if $own.stays and (effects | length) == 0 and ((.does | nonempty) | not) then
          {does: ($own.test.does // ""), described: true, effects: ($own.test.effects // []), cases: [.id]} else {does: (if $said then words else "Nobody said what it does" end | oneline | clip(1900)),
         described: $said, effects: effects, cases: [.id]} end ]
    + [ ($reads - $local | map(._line //= reads_line + .area) | group_by(._line))[] | .[0]._line as $name | lines($name; "Only reads: "; $there; $st; $on) ]
    + [ $local | lines("Checks on a local build"; "Builds the version and runs it on this machine, with its own database. Touches nothing in production: "; $there; $st; $on) ]
    + [ $person | lines("Checks a person does"; "You do these yourself, from the page: "; $there; $st; $on) ];
def say($st):
  [.cases[] | $st[.] // "open"] as $r
  | if ($r | length) < 2 then null
    else [("pass", "fail", "blocked", "skip", "superseded", "open") as $k | ([$r[] | select(. == $k)] | length) as $n | select($n > 0) | "\($n) \($k)"] | join(", ") end;
'

# The checks that wait for a date (crow#2021). Crow keeps their clock: each is on
# the record with its day and with the test whose approval covers it, under the
# name "{case}#{expected}". Crow starts one session for all that are due, and
# that session runs them.
# shellcheck disable=SC2016
LATER="$CARD"'
def ENDS: ["passed", "failed", "skipped", "not_needed"];
def ended: .state | IN(ENDS[]);
def text($n): oneline | clip($n);
# Input: the cases. $card: what cmd_card worked out. → every later check, with
# the result this folder has for it: {name, case, expect, test, days, by, what, result, note}.
def later_checks($card; $page; $srcs; $runs; $crow; $dep; $now):
  [ .cases[] | . as $c | ($page[$c.id] | obj) as $p
    | first(($card.tests[] | select(.cases | index([$c.id]) != null) | .name), "") as $test
    | .checks | arr | .[] | select(is_later) | . as $k
    | okey($c.id; .expect) as $name | days_after as $days
    | due_by($crow; $name; $dep) as $at
    | ($at != null and $at <= $now) as $came
    | [ $srcs[] | select($came and $k.how != "ops" and .source != "later-card") | .source as $s | .data as $d
        | select((($d.date // null) | type) == "string" and $d.date >= ($at | day_of))
        | $d.results[$c.id] | select(type == "object" and (.covered | arr | index([$k.expect]) != null) and (.verdict | IN("pass", "fail", "open")))
        | {date: $d.date, source: $s, verdict, evidence: ([.evidence | arr | .[] | strings] | join(" "))} ] as $found
    | (if ($card.off | index([$c.id])) != null then
         (if $p.status == "superseded" or any($srcs[].data.results[$c.id]; type == "object" and .verdict == "superseded")
          then {result: "not_needed", note: "A later decision made its case moot"} else {result: "skipped", note: "Its case is skipped"} end)
       elif $k.how == "ops" and ($runs[$name] | type) == "object" then
         {result: (if $runs[$name].verdict == "pass" then "passed" else "failed" end), note: ($runs[$name].sentence // "")}
       elif ($found | length) > 0 then ($found | sort_by(.date, .source) | last
         | {result: (if .verdict == "fail" then "failed" else "passed" end), note: .evidence})
       elif $came and $k.how != "ops" and (($p.operator and ($p.status == "pass" or $p.status == "fail")) or ($k | by_person) and $p.status == "pass") then
         {result: (if $p.status == "pass" then "passed" else "failed" end), note: "The release\u0027s page says so"}
       elif ($card.failed_run | index([$c.id])) != null then {result: "not_needed", note: "Its case failed, so its run is over"}
       else {result: "open", note: ""} end)
      + {name: $name, case: $c.id, expect: $k.expect, total: ($c.expected | arr | length), test: $test, days: $days, by: (if $k | by_person then "person" else "session" end),
         what: ("\($c.title | text(150)): \($c.expected[$k.expect] // "" | tostring | text(300))")}
    | .note |= (text(1500) | if . == "" then "The release\u0027s page has the evidence" else . end) ];
# Input: the later checks. $there: those Crow has. → what to tell Crow.
def later_moves($there; $card; $known; $reopen):
  . as $mine | (reduce $there[] as $e ({}; .[$e.name] = $e)) as $by
  | if $card.over != null then [] else
    [ $mine[] | . as $k | ($by[.name] // null) as $e
      | {kind: "later", do: "register", name, result: "open", test, days, by, note: .what} as $open
      | ($e != null and ($e.test != .test or $e.days != .days or $e.by_person != (.by == "person") or $e.what != .what)) as $other
      | if .test == "" or ($e.moved_to // null) != null then empty
        # One that already ran needs no clock.
        elif $e == null then (if .result == "open" or .case == $reopen then $open else empty end)
        elif .case == $reopen then (if ($e | ended) or $other then $open else empty end)
        elif ($e | ended) and $e.by != null then empty
        elif .result == "open" then (if $other and ($e | ended | not) then $open else empty end)
        elif ($e | ended) and (.result == "skipped" or .result == "not_needed") then empty
        elif .result != $e.state or .note != ($e.note // "") then {kind: "later", do: "result", name, result, note}
        else empty end ]
    + [ $there[] | . as $e | select((.moved_to // null) == null and any($mine[]; .name == $e.name) == false)
        | select(($known | index([$e.name])) != null
            # It came from an earlier release, and its case is one of ours now.
            or ($e.from != null and any($mine[]; .name | endswith(":" + $e.name) or endswith(":" + ($e.name | sub("^[^:#]+:"; ""))))))
        | {kind: "later", do: "remove", name} ] end;
# Input: the later checks. What the operator said of them on the card, as a
# source, so that merge puts it on the page. null: nothing. $checks: {case: its checks}.
# Each result has a date and prefix of its own, from the last answer in its case:
# an answer in one case must not make those of another look new.
def later_answers($there; $reopen; $checks; $dep; $now):
  [ .[] | . as $k | select(.case != $reopen) | $there[] | select(.name == $k.name and (.by // null) != null and (.state | IN("passed", "failed", "skipped")))
    | {name, case: $k.case, expect: $k.expect, total: $k.total, state, at: (.at // ""),
       says: "expected[\($k.expect)], by \(.by) on the release\u0027s card (\(.at // "" | .[0:10])): \(.state). \(.note // "")"} ] as $said
  | if ($said | length) == 0 then null else
    ([$said[].at] | max | .[0:10]) as $date
    | {prefix: "On the card (\($date)):", date: $date, answered: [$said[].name],
       results: ([$said | group_by(.case)[] | . as $g | ([.[].at] | max | .[0:10]) as $on | {key: .[0].case, value: ({
         # A skipped check is no pass and no fail. Its case is skipped only when nothing else is in it.
         verdict: (if any(.[]; .state == "failed") then "fail" elif any(.[]; .state == "passed") then "pass"
                   elif length == .[0].total then "skip" else "open" end),
         covered: ([.[].expect] | sort), changed: false, evidence: [.[].says], date: $on, prefix: "On the card (\($on)):"}
         # An open result says who has the rest. merge works that out again, as
         # other sources may have covered some of it by then.
         | if .verdict == "open" then . as $r | . + ($checks[$g[0].case] | left_to([range(0; $g[0].total)] - $r.covered; $dep; $now)) else . end)}] | from_entries)} end;
'

cmd_card() {
  local rec="$RUN_DIR/record.json" id
  [[ -f "$rec" ]] || die "card" "no record.json in $RUN_DIR: run release.sh facts first"
  id=$(jq -r 'if .planned == false then "" else (.id // "") end' "$rec")
  [[ -n "$id" ]] || die "card" "Crow has no record of this release, so there is no card: the operator approves in chat (SKILL.md, A release Crow doesn't know)"
  load_input
  validate_cases || exit 1
  coverage
  # shellcheck disable=SC2016
  if ! jq -e --slurpfile c "$WORK/coverage.json" '($c[0].release - $c[0].excused - [.cases[] | select((.fix // null) == null) | (.prs // [])[]]) | length == 0' "$WORK/valid.json" >/dev/null; then
    # shellcheck disable=SC2016
    jq -c --slurpfile c "$WORK/coverage.json" '{status: "error", step: "coverage",
      message: "changes with no case: give each PR a case, or say in items.json why it needs none (no_test)",
      missing: ($c[0].release - $c[0].excused - [.cases[] | select((.fix // null) == null) | (.prs // [])[]])}' "$WORK/valid.json"
    exit 1
  fi
  if [[ -n "$REOPEN" ]] && ! jq -e --arg c "$REOPEN" 'any((.smoke[], .cases[]); .id == $c)' "$WORK/valid.json" >/dev/null; then
    die "parse_args" "--reopen: no case $REOPEN"
  fi

  "$CROW_BIN" release show --release "$id" > "$WORK/show.json" 2>"$WORK/show.err" \
    || die "card" "crow release show failed for $id: $(head -c 300 "$WORK/show.err" "$WORK/show.json" 2>/dev/null)"
  jq -e '.release | type == "object"' "$WORK/show.json" >/dev/null 2>&1 || die "card" "crow release show printed no release"

  # The results so far, when the page has any.
  echo '{}' > "$WORK/statuses.json"
  [[ -n "$DATA_DIR" ]] || DATA_DIR="$RUN_DIR/dbdump/results"
  if [[ -e "$DATA_DIR" ]]; then
    tally_json card
    jq -c '[.rows[] | {key: .id, value: .status}] | from_entries' "$WORK/tally.json" > "$WORK/statuses.json" || die "card" "could not read the results"
  fi
  local known="$RUN_DIR/card.json"
  [[ -f "$known" ]] && jq -e '(.tests | type) == "array"' "$known" >/dev/null 2>&1 && cp "$known" "$WORK/known.json" || echo '{"tests": []}' > "$WORK/known.json"
  # A source that can't be read could hold a run, so nothing is said to be free
  # to run until it can.
  load_sources
  local bad
  bad=$(jq -rs '[.[] | select(.unreadable or (.data | type) != "object" or (.data.results | type) != "object") | "auto/\(.source).json"] | join(", ")' "$WORK/sources.jsonl")
  [[ -z "$bad" ]] || die "card" "can't read $bad, so it isn't known what already ran: fix it first"
  # What the operator said on the card of a check that waited for a date is a
  # result like any other.
  card_later "$id" answers

  # A release that is over runs nothing more, and gets no new test. Its open
  # tests are on the next release then, and Crow takes no note of them here.
  # What to tell Crow. Changed words are sent only while a test has not run:
  # what already ran, ran under the words it had. A result that went back to
  # open is only sent with --reopen, because opening a test ends the approval
  # it ran under. Crow keeps an approval that no result used up, so --reopen
  # sends a result first (use), under the words that were approved.
  # shellcheck disable=SC2016
  jq -c --slurpfile rel "$WORK/release.json" --slurpfile show "$WORK/show.json" --slurpfile st "$WORK/statuses.json" \
    --slurpfile known "$WORK/known.json" --slurpfile srcs "$WORK/sources.jsonl" --arg reopen "$REOPEN" --arg now "$NOW" "$CARD"'
    ($show[0].release.tests | arr) as $there
    | ($known[0].reopened | obj) as $was
    | states($st[0]; $srcs; $was; ($known[0].skipped | arr); ($known[0].ran | arr); $reopen) as $state
    | ($state | map_values(.status)) as $st
    | (reduce $there[] as $t ({}; .[$t.title] = $t)) as $by
    | [tests($rel[0] | obj; $there; $state; ($show[0].release.card.approvals // null) != null; $reopen)[] | . + {ran: any(.cases[]; $state[.].ran)}] as $tests
    | ($show[0].release | over) as $over
    | { tests: $tests, over: $over, not_live: ($show[0].release | not_live($rel[0] | obj | .deploy_at // null)),
        ran: [$state | to_entries[] | select(.value.sure) | .key],
        unclear: [$state | to_entries[] | select(.value.unclear) | .key],
        pending: [$state | to_entries[] | select(.value.pending) | .key],
        failed_run: [$state | to_entries[] | select(.value.sure and .value.status == "fail") | .key],
        old: (if $reopen == "" then [] else $state[$reopen].old end),
        reopened: (($was | with_entries(.key as $k | ($state[$k] // null) as $s
            | if $s != null and $s.page != "open" and (.value.was | arr | index([$s.page]) == null) then .value.done = true else . end))
          + (if $reopen == "" then {} else {($reopen): {at: $now, done: false,
               was: ([$state[$reopen] | .page, .auto | select(. != "open")] | unique),
               runs: (($was[$reopen].runs | arr) + $state[$reopen].old)}} end)),
        undescribed: [$tests[] | select(.described | not) | .cases[0]],
        off: [$state | to_entries[] | select(.value.off) | .key],
        moves: (
          [ $tests[] | . as $t | ($by[$t.name] // null) as $c
            | ($t | result_of($st)) as $r | ($t | say($st)) as $say
            | (($c.effects // [] | sort) != ($t.effects | sort) or ($c.does // "") != $t.does) as $words
            | ($c.result // "open") as $was
            | (if $t.was != null then $by[$t.was] else $c end) as $old
            # An approval that no result used up is used first (use). A test that
            # gets another name leaves it behind under the old one.
            | (if $reopen != "" and ($t.cases | index($reopen)) != null and $over == null
                 and ($old.effects // [] | length) > 0 and ($old.approval // null) != null and $old.result != "passed" and $old.result != "failed"
               then {do: "use", name: $old.title, result: (if ($state[$reopen] | .page == "pass" or .auto == "pass") then "passed" else "failed" end),
                     note: (if $old.result == "skipped" then "Was skipped. It is opened again, and needs a new approval" else "Ran once, and is opened to run again" end)} else empty end),
              if ($c.moved_to // null) != null or ($c == null and $over != null) then empty
              elif $c == null or ($over == null and $words and $r == "open" and ($t.ran | not) and ($reopen == "" or ($t.cases | index($reopen)) == null)) then {do: "register", name: $t.name, does: $t.does, effects: $t.effects, result: "open", note: $say},
                                            (if $r != "open" then {do: "result", name: $t.name, result: $r, note: $say} else empty end)
              elif $reopen != "" and ($t.cases | index($reopen)) != null then
                {do: "reopen", name: $t.name, does: $t.does, effects: $t.effects, result: "open", note: $say}
              elif $r != "open" and ($r != $was or ($say // "") != ($c.note // "")) then {do: "result", name: $t.name, result: $r, note: $say}
              else empty end ]
          + [ [$known[0].tests[], ($tests[].was // empty)] | unique | .[] | . as $n | select($by[$n] != null and ($tests | map(.name == $n) | any | not))
              | select($over == null and ($by[$n].moved_to // null) == null) | {do: "remove", name: $n} ]) }' "$WORK/valid.json" > "$WORK/card.json" 2>"$WORK/card.err" \
    || die "card" "could not work out the card: $(head -c 400 "$WORK/card.err")"

  # The page is where the operator said not to run it, so that is where it ends.
  if [[ -n "$REOPEN" ]] && jq -e --arg c "$REOPEN" '.[$c] == "skip" or .[$c] == "superseded"' "$WORK/statuses.json" >/dev/null; then
    die "card" "the page says $(jq -r --arg c "$REOPEN" '.[$c]' "$WORK/statuses.json") for $REOPEN: that has to be taken off the page before it is opened again"
  fi
  if [[ -n "$REOPEN" ]] && jq -e '.over != null' "$WORK/card.json" >/dev/null; then
    die "card" "$id is $(jq -r '.over | gsub("_"; " ")' "$WORK/card.json"): nothing more is run for it"
  fi
  card_later "$id" moves
  local move args effect out n=0
  if [[ $DRY_RUN -eq 0 ]]; then
    # Known first: a run that stops halfway must still know its own tests.
    jq -c --slurpfile k "$WORK/known.json" '{tests: ([$k[0].tests[], .tests[].name] | unique), later: ([$k[0].later[]?, .later[].name] | unique), reopened: ($k[0].reopened // {}), skipped: ($k[0].skipped // []), ran: ($k[0].ran // [])}' "$WORK/card.json" | write_atomic "$known" || die "card" "could not write $known"
    while IFS= read -r move; do
      [[ -n "$move" ]] || continue
      args=(release note --release "$id" --kind "$(jq -r '.kind // "test"' <<<"$move")" --name "$(jq -r '.name' <<<"$move")")
      case "$(jq -r '.kind // "test"' <<<"$move") $(jq -r '.do' <<<"$move")" in
        *" remove") args+=(--remove) ;;
        "later register")
          args+=(--result open --test "$(jq -r '.test' <<<"$move")" --when "deploy+$(jq -r '.days' <<<"$move")d" --by "$(jq -r '.by' <<<"$move")") ;;
        "test register"|"test reopen")
          args+=(--result open --does "$(jq -r '.does' <<<"$move")")
          if [[ "$(jq '.effects | length' <<<"$move")" == "0" ]]; then args+=(--effect none)
          else while IFS= read -r effect; do args+=(--effect "$effect"); done < <(jq -r '.effects[]' <<<"$move"); fi ;;
        *) args+=(--result "$(jq -r '.result' <<<"$move")") ;;
      esac
      if [[ "$(jq -r '.do' <<<"$move")" != "remove" && "$(jq -r '.note // ""' <<<"$move")" != "" ]]; then args+=(--note "$(jq -r '.note' <<<"$move")"); fi
      out=$("$CROW_BIN" "${args[@]}" 2>&1) || die "card" "crow release note failed for \"$(jq -r '.name' <<<"$move")\" after $n of them: ${out:0:300}"
      n=$((n+1))
    done < <(jq -c '.moves[]' "$WORK/card.json")
    if [[ $n -gt 0 ]]; then
      "$CROW_BIN" release show --release "$id" > "$WORK/show.json" 2>/dev/null || die "card" "crow release show failed for $id"
    fi
    # Only now that Crow has it: if that failed, the old run still counts.
    if [[ -n "$REOPEN" ]]; then set_aside "$REOPEN"; fi
  fi

  # Crow says what is approved. A test that changed something and has run is
  # used up: it is not in may_run until it is opened and approved again. What is
  # left of such a case and only reads may still be finished (may_finish).
  # shellcheck disable=SC2016
  jq -c --slurpfile show "$WORK/show.json" --arg reopen "$REOPEN" --argjson dry "$([[ $DRY_RUN -eq 1 ]] && echo true || echo false)" '
    ($show[0].release) as $r
    | (($r.card.approvals // null) != null) as $on
    | .over as $over | .off as $off | ($over == null and .not_live == null) as $go
    | (reduce ($r.tests // [])[] as $t ({}; .[$t.title] = $t)) as $by
    | [ .tests[] | . as $t | ($by[$t.name] // {}) as $c
        | ($c.result == "passed" or $c.result == "failed") as $over
        | . + {approval: (if $dry and ($t.cases | index([$reopen])) != null then null else $c.approval // null end), result: ($c.result // "open"), moved_to: ($c.moved_to // null),
               # Crow has these very words, so an approval is for these very cases.
               same: (($c.does // "") == $t.does and ($c.effects // [] | sort) == ($t.effects | sort)),
               used: (($t.effects | length) > 0 and ($over or $t.ran)), finish: ($t.ran and ($over | not))}
        # Crow says skipped: then nothing in it is run. A whole id is compared:
        # inside and contains also match a part of one, and ids are often part
        # of another (fix:acme:api:20 and :202, keys and v1.0.0:keys).
        | .off = [.cases[] | select($c.result == "skipped" or IN($off[]))] | .left = .cases - .off ] as $rows
    | {status: "ok", release: $r.id, approvals: (if $on then "on" else "off" end), over: $over, not_live,
       tests: ($rows | length),
       changed: (if $dry then [] else [.moves[] | {do, name}] end), would_change: (if $dry then .moves else [] end),
       may_run: (if $on and $go then [$rows[] | select(.approval != null and .same and .described and (.used | not)) | .left[]] else [] end),
       may_finish: (if $on and $go then [$rows[] | select(.approval != null and .finish) | .left[]] else [] end),
       unclear,
       skipped: ([$rows[].off[]] | unique),
       reopened: .pending,
       moved: [$rows[] | select(.moved_to != null) | {name, to: .moved_to}],
       from_earlier: [.tests as $mine | ($r.tests // [])[] | select((.from // null) != null and (.moved_to // null) == null and (.result // null) == null)
                      | . as $t | select(any($mine[]; .name == $t.title) | not) | {name: .title, from}],
       later_from_earlier: [.later as $mine | [.tests[].name] as $tests | ($r.card.later // [])[] | select(.from != null and .moved_to == null and (.state | IN("passed", "failed", "skipped", "not_needed") | not))
                      | . as $e | select(($tests | index([$e.test])) != null and (any($mine[]; .name == $e.name) | not)) | {name, from}],
       later: (if ($r.card | has("later")) then [$r.card.later[] | {name, test, state, due_at, session, problem, by, asks, moved_to, note}] else null end),
       waits: [$rows[] | select($over == null and .moved_to == null and (.approval == null or (.same | not)) and .result == "open" and (.ran | not) and (.left | length) > 0) | {name, effects, cases: .left}],
       ran_without_approval: [($r.tests // [])[] | select(.unapproved == true) | .title],
       undescribed}' "$WORK/card.json" > "$WORK/card-out.json" || die "card" "could not read what is approved"
  if [[ $DRY_RUN -eq 0 ]]; then
    jq -c --slurpfile o "$WORK/card-out.json" --arg now "$NOW" '{tests: [.tests[].name], later: [.later[].name], may_run: $o[0].may_run, skipped: $o[0].skipped, ran, reopened, at: $now}' "$WORK/card.json" \
      | write_atomic "$known" || die "card" "could not write $known"
  fi
  cat "$WORK/card-out.json"
}

# The checks that wait for a date, for cmd_card. A crowd from before crow#2021
# has no list of them (card.later), and is told of none.
#   answers  what the operator said on the card → RUN/auto/later-card.json, and
#            $WORK/sources.jsonl
#   moves    what to tell Crow, added to the moves in $WORK/card.json, with later
card_later() { # card_later <release id> <answers|moves>
  local runs="$RUN_DIR/ops/runs.json" src="$RUN_DIR/auto/later-card.json" on
  on=$(jq '.release.card | type == "object" and has("later")' "$WORK/show.json")
  if [[ "$2" == answers ]]; then
    [[ "$on" == true ]] || return 0
    # shellcheck disable=SC2016
    jq -c --slurpfile show "$WORK/show.json" --slurpfile rel "$WORK/release.json" --arg reopen "$REOPEN" --arg now "$NOW" "$LATER"'
      ([.cases[] | {key: .id, value: (.checks | arr)}] | from_entries) as $checks
      | later_checks({tests: [], off: [], failed_run: []}; {}; []; {}; {}; null; 0)
      | later_answers($show[0].release.card.later; $reopen; $checks; deploy_ts($rel[0]); ($now | fromdateiso8601))' \
      "$WORK/valid.json" > "$WORK/later-card.json" 2>"$WORK/card.err" || die "card" "could not read what the card says of the later checks: $(head -c 400 "$WORK/card.err")"
    # shellcheck disable=SC2016
    jq -c --slurpfile a "$WORK/later-card.json" -n '(inputs | select(.source != "later-card")), ($a[0] | select(. != null) | {source: "later-card", data: .})' \
      "$WORK/sources.jsonl" > "$WORK/sources-new.jsonl" && mv "$WORK/sources-new.jsonl" "$WORK/sources.jsonl" || die "card" "could not read the results"
    [[ $DRY_RUN -eq 0 ]] || return 0
    if [[ "$(cat "$WORK/later-card.json")" == null ]]; then rm -f "$src"
    elif ! jq -e --slurpfile a "$WORK/later-card.json" '. == $a[0]' "$src" >/dev/null 2>&1; then
      jq '.' "$WORK/later-card.json" | write_atomic "$src" || die "card" "could not write $src"
    fi
    return 0
  fi
  if [[ "$on" != true ]]; then
    jq -c '.later = []' "$WORK/card.json" > "$WORK/card-later.json" && mv "$WORK/card-later.json" "$WORK/card.json" || die "card" "could not work out the later checks"
    return 0
  fi
  ops_page card
  if [[ -f "$runs" ]]; then
    jq -e 'type == "object"' "$runs" >/dev/null 2>&1 || die "card" "ops/runs.json can't be read, so it isn't known what already ran: fix it first"
    cp "$runs" "$WORK/runs.json"
  else echo '{}' > "$WORK/runs.json"; fi
  # shellcheck disable=SC2016
  jq -c --slurpfile card "$WORK/card.json" --slurpfile show "$WORK/show.json" --slurpfile page "$WORK/page.json" --slurpfile srcs "$WORK/sources.jsonl" \
    --slurpfile runs "$WORK/runs.json" --slurpfile rel "$WORK/release.json" --slurpfile known "$WORK/known.json" --arg reopen "$REOPEN" --arg now "$NOW" "$LATER"'
    $card[0] as $c | $show[0].release.card.later as $there
    | later_checks($c; $page[0]; $srcs; ($runs[0].checks | obj); ($there | map({key: .name, value: .due_at}) | from_entries); deploy_ts($rel[0]); ($now | fromdateiso8601)) as $later
    | $c + {later: $later, moves: ($c.moves + ($later | later_moves($there; $c; ($known[0].later | arr); $reopen)))}' \
    "$WORK/valid.json" > "$WORK/card-later.json" 2>"$WORK/card.err" && mv "$WORK/card-later.json" "$WORK/card.json" \
    || die "card" "could not work out the later checks: $(head -c 400 "$WORK/card.err")"
}

# Takes the results in $WORK/card.json (old) out of RUN/auto: card.json keeps
# them. The file stays, and says why it may be empty. What a log check found
# after the old run goes too, so it is due again.
set_aside() { # set_aside <case id>
  local src f runs="$RUN_DIR/ops/runs.json"
  if [[ -f "$runs" ]]; then
    # shellcheck disable=SC2016
    jq --arg c "$1" --slurpfile l "$WORK/card.json" '([$l[0].later[] | select(.case == $c) | .name]) as $names
        | if (.checks | type) == "object" then .checks |= with_entries(select(.key as $k | $names | index([$k]) == null)) else . end' "$runs" > "$WORK/aside.json" \
      && write_atomic "$runs" < "$WORK/aside.json" || die "card" "could not take the old results of $1 out of $runs"
  fi
  while IFS= read -r src; do
    [[ -n "$src" ]] || continue
    f="$RUN_DIR/auto/$src.json"
    jq --arg c "$1" 'del(.results[$c]) | .reopened = (((.reopened // []) + [$c]) | unique)' "$f" > "$WORK/aside.json" \
      && write_atomic "$f" < "$WORK/aside.json" || die "card" "could not take the old result of $1 out of $f"
  done < <(jq -r '[.old[].source] | unique | .[]' "$WORK/card.json")
}

# ---------------------------------------------------------------------------
# Tally. The dump arrives as `ArtifactData list` wrote it with out_dir
# (<dir>/<doc_id>.json, bare bodies or {data}), or as one JSON file (an array
# of docs, an {id: doc} map, or one {id, data, version} per line).

# A doc's version comes along when the dump has one ({id, data, version}
# lines, or an out_dir file that kept it); bare bodies have none.
load_docs() { # load_docs <path> → [{id, raw, version, unreadable?}]
  local path="$1"
  if [[ ! -e "$path" ]]; then
    printf '[]'
  elif [[ -d "$path" ]]; then
    local f id first=1
    printf '['
    for f in "$path"/*.json; do
      [[ -e "$f" ]] || continue
      id=$(basename "$f" .json)
      [[ $first -eq 1 ]] || printf ','
      first=0
      jq -c --arg id "$id" '{id: $id, raw: ., version: (if type == "object" and (.data | type) == "object" then (.version // null) else null end)}' "$f" 2>/dev/null \
        || jq -cn --arg id "$id" '{id: $id, raw: null, unreadable: true}'
    done
    printf ']'
  else
    jq -cs '
      def doc: if type == "object" then {id: ((.id // .doc_id // .docId) | if type == "string" then . else null end), raw: .,
                                         version: (if (.data | type) == "object" then (.version // null) else null end)}
               else {id: null, raw: ., version: null} end;
      if length == 1 and (.[0] | type) == "array" then .[0] | map(doc)
      elif length == 1 and (.[0] | type) == "object" and ((.[0] | has("id") and has("data")) | not) then
        .[0] | to_entries | map({id: .key, raw: .value, version: null})
      else map(doc) end' "$path" 2>/dev/null \
      || die "tally" "not JSON (an array, an {id: doc} map, or one doc per line): $path"
  fi
}

# A status counts as the agent's only when the doc says so: status_by
# "agent…", or (pages from before status_by) an `at` ending "(auto…)" or
# "(Chrome…)". Anything else the operator (or another viewer) set, and the
# agent must never overwrite it.
# shellcheck disable=SC2016
RESULTS='
def body: if type == "object" and (.data | type) == "object" then .data else . end;
def still: (.note // "") | tostring
  | ([scan("Still (?:manual|open)[^\n]*")] | last)
    // (if length > 0 then (if length > 160 then "…" + .[length - 160:] else . end) else null end);
def agent_set:
  ((.status_by // null) | type == "string" and startswith("agent"))
  or (((.status_by // null) == null) and (((.at // "") | tostring) | test("\\((auto|Chrome|agent)[^)]*\\)\\s*$")));
def dbmap($d): reduce ($d[] | select(.id != null)) as $x ({}; .[$x.id] = ($x.raw | body));
'

# Tally: input is the validate output. Every open or blocked case says who it
# waits on (waiting_on: operator, agent, access or time) and its next step. A
# case with no doc yet waits on the agent ("not run yet"); a doc that doesn't
# say is grouped under "unknown", so the gap shows.
# shellcheck disable=SC2016
TALLY="$COMMON$SECTIONS$RESULTS"'
def tally($docs; $rel0; $now):
  ($rel0 | obj) as $rel
  | deploy_ts($rel) as $dep
  | dbmap($docs) as $db
  | sections($rel) as $s
  | ([.smoke[] | {id, title, area: "Smoke test", kind: "smoke", checks: (.checks | arr)}]
     + [$s.sections[] | .kind as $k | .area as $a | .cases[] | {id, title, area: $a, kind: $k, checks: (.checks | arr)}]) as $rows0
  | [ $rows0[] | . as $c | ($db[$c.id] // null) as $doc
      | ($c.checks | timing($dep; $now)) as $tm
      | ($doc | obj) as $b
      | ($b.status // "") as $st
      | $c + { status: (if ($st | type) == "string" and ($st | member(STATUSES)) then $st else "open" end),
               bad_status: (if ($st | type) == "string" and ($st == "" or ($st | member(STATUSES))) then null else $st end),
               note: ($b.note // ""), at: ($b.at // null),
               by_operator: (($st | type) == "string" and ($st | member(STATUSES)) and (($b | agent_set) | not)),
               doc: ($doc != null), waiting_raw: ($b.waiting_on // null), next_raw: ($b.next // null) }
      # A case not run yet whose every check waits for a date (when) waits
      # on time, until the soonest of them.
      | (.doc | not) as $nodoc
      | ($nodoc and $tm.runnable == 0 and ($tm.later | length) > 0) as $timed
      | if .status == "open" or .status == "blocked" then
          . + {waiting_on: (if $timed then "time"
                            elif $nodoc then "agent"
                            elif (.waiting_raw | type) == "string" and (.waiting_raw | member(WAITS)) then .waiting_raw
                            else "unknown" end),
               next: (if $timed then ($tm.later[0] | time_next)
                      elif (.next_raw | nonempty) then .next_raw elif .doc then still else "not run yet" end)}
        else . + {waiting_on: null, next: null} end
      | del(.checks) ] as $rows
  | ([$rows[].status] | reduce .[] as $x ({pass: 0, fail: 0, blocked: 0, skip: 0, superseded: 0, open: 0}; .[$x] += 1)) as $counts
  | (reduce ($rows[] | select(.waiting_on != null)) as $r
       ({operator: [], agent: [], access: [], time: [], unknown: []};
        .[$r.waiting_on] += [{id: $r.id, title: $r.title, status: $r.status, next: $r.next}])) as $waiting
  | { status: "ok",
      total: ($rows | length),
      counts: $counts,
      line: ("\($rows | length) cases: " + ([("pass", "fail", "blocked", "skip", "superseded", "open") as $k | select($counts[$k] > 0) | "\($counts[$k]) \($k)"] | join(", "))),
      waiting_line: ("Waiting on: " + ([("operator", "agent", "access", "time", "unknown") as $k | ($waiting[$k] | length) as $n | select($n > 0) | "\($k) \($n)"]
                                       | if length == 0 then "nothing" else join(", ") end)),
      waiting: $waiting,
      by_area: [ ($rows | reduce .[].area as $a ([]; . as $acc | if ($a | member($acc)) then . else . + [$a] end)) as $order
                 | $order[] as $a | [$rows[] | select(.area == $a)]
                 | {area: $a, kind: .[0].kind, total: length,
                 pass: (map(select(.status == "pass")) | length), fail: (map(select(.status == "fail")) | length),
                 blocked: (map(select(.status == "blocked")) | length), skip: (map(select(.status == "skip")) | length),
                 superseded: (map(select(.status == "superseded")) | length),
                 open: (map(select(.status == "open")) | length)} ],
      open: [ $rows[] | select(.status == "open") | {id, area, title, waiting_on, next, still: (if .doc then still else null end)} ],
      fail: [ $rows[] | select(.status == "fail") | {id, title, still: still} ],
      blocked: [ $rows[] | select(.status == "blocked") | {id, title, waiting_on, next, still: still} ],
      superseded: [ $rows[] | select(.status == "superseded") | {id, title, why: still} ],
      operator_set: [ $rows[] | select(.by_operator) | {id, status, at} ],
      unknown_docs: ([$db | keys[] | select(. as $k | $rows | map(.id == $k) | any | not)]),
      bad: ([ $rows[] | select(.bad_status != null) | {id, status: .bad_status, problem: "status must be one of pass, fail, blocked, skip, superseded or empty"} ]
            + [ $rows[] | select(.status == "superseded" and ((.note | tostring | trim) == "")) | {id, status, problem: "superseded needs a reason in its note: the decision that made the case moot, linked"} ]
            + [ $rows[] | select((.waiting_raw | nonempty) and ((.waiting_raw | member(WAITS)) | not))
                | {id, status, problem: "waiting_on \(.waiting_raw | tojson) must be one of operator, agent, access or time"} ]),
      unreadable: [ $docs[] | select(.unreadable) | .id ],
      rows: [ $rows[] | {id, area, kind, title, status, waiting_on, next, still: (if .doc then still else null end)} ] };
'

# Loads the cases and the db dump (DATA_DIR, default RUN/dbdump/results) and
# writes the tally to $WORK/tally.json.
tally_json() { # tally_json <step>
  [[ -n "$DATA_DIR" ]] || DATA_DIR="$RUN_DIR/dbdump/results"
  [[ -e "$DATA_DIR" ]] || die "parse_args" "no db dump at $DATA_DIR: run ArtifactData list on results with out_dir $RUN_DIR/dbdump first"
  load_input
  validate_cases > "$WORK/verrors.json" || die "$1" "the cases fail validation: run check-cases and fix them first"
  # A subshell, so a die inside load_docs reaches stdout instead of the file.
  ( load_docs "$DATA_DIR" ) > "$WORK/docs.json" || { cat "$WORK/docs.json"; exit 2; }
  jq -c --slurpfile docs "$WORK/docs.json" --slurpfile rel "$WORK/release.json" --arg now "$NOW" \
    "$TALLY"' tally($docs[0]; $rel[0]; $now | fromdateiso8601)' \
    "$WORK/valid.json" > "$WORK/tally.json" 2>&1 || die "$1" "tally filter failed: $(head -c 400 "$WORK/tally.json")"
}

cmd_tally() {
  tally_json tally
  jq -c 'del(.rows)' "$WORK/tally.json"
}

# ---------------------------------------------------------------------------
# Merge. Each agent result source is one file, RUN/auto/{source}.json:
#   {"prefix": "Runs (2026-12-16, API/CLI):", "date": "2026-12-16",
#    "results": {"<case id>": {"verdict": "pass|fail|blocked|skip|superseded|open",
#      "covered": [0, 1], "evidence": ["…"], "still_manual": "…",
#      "waiting_on": "operator|agent|access|time", "next": "…"}}}
# `covered` holds the 0-based indexes of the expected results this source
# checked. merge folds every source and the last db dump into one result per
# case, under the rules of references/testing.md: a status the operator set is never
# overwritten (only the note grows); pass and fail only when every expected
# result is covered (across all sources); a merged "open" never clears a
# status already recorded. Notes are appended once: a paragraph already in
# the note is not written again, so merge can run after every tier.

# shellcheck disable=SC2016
MERGE="$COMMON$RESULTS"'
def VERDICTS: STATUSES + ["open"];
def isdate: type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$");
def idxlist($n): type == "array" and (map(type == "number" and . >= 0 and . == floor and . < $n) | all);
def shape: "must be {\"prefix\", \"date\", \"results\": {case id: {verdict, covered, evidence, still_manual, waiting_on, next}}}";
def entry_errors($c):
  . as $r
  | if type != "object" then "must be an object: {verdict, covered, evidence, still_manual, waiting_on, next}"
    else
      (if (.verdict | type) == "string" and (.verdict | member(VERDICTS)) then empty
       else "verdict must be one of \(VERDICTS | join(", "))" end),
      (if (.covered // []) | idxlist($c.n) then empty
       else "covered must list 0-based indexes of the case'"'"'s expected results (0 to \($c.n - 1))" end),
      (if (.changed // null) == null or (.changed | type) == "boolean" then empty else "changed must be true or false: did the run change something, or may it have?" end),
      (if (.evidence // []) | strlist then empty else "evidence must be a list of strings" end),
      (if (.verdict | type) == "string" and .verdict != "open" and ((.evidence // []) | length) == 0
       then "\(.verdict) needs evidence: what was checked and what it showed" else empty end),
      (if (.still_manual // null) == null or (.still_manual | type) == "string" then empty else "still_manual must be a string" end),
      (if (.waiting_on // null) == null or ((.waiting_on | type) == "string" and (.waiting_on == "" or (.waiting_on | member(WAITS)))) then empty
       else "waiting_on must be one of \(WAITS | join(", "))" end),
      (if (.next // null) == null or (.next | type) == "string" then empty else "next must be a string" end),
      (if (.verdict == "open" or .verdict == "blocked")
          and (((.waiting_on | nonempty) and (.next | nonempty)) | not)
       then "\(.verdict) needs waiting_on (\(WAITS | join(", "))) and next (the step, the approval, the sign-in or the date)" else empty end)
    end;
def paragraph:
  ([.prefix | trim]
   + [(.r.evidence // [])[] | trim | select(length > 0)]
   + (if (.r.still_manual | nonempty) then ["Still manual: \(.r.still_manual | trim)"]
      elif ((.r.evidence // []) | length) == 0 and (.r.waiting_on | nonempty) then ["Waiting on \(.r.waiting_on): \(.r.next // "" | trim)"]
      else [] end))
  | join(" ");

# Input: the validate output. → the merge result.
def merge($docs; $srcs; $rel; $now):
  deploy_ts($rel | obj) as $dep
  | ([.smoke[] | {id, title, n: (.expected | arr | length), checks: (.checks | arr), stake: at_stake, changes: ((effects | length) > 0)}]
     + [.cases[] | {id, title, n: (.expected | arr | length), checks: (.checks | arr), stake: at_stake, changes: ((effects | length) > 0)}]
   | map({key: .id, value: .}) | from_entries) as $cmap
  | (reduce ($docs[] | select(.id != null)) as $x ({}; .[$x.id] = {b: ($x.raw | body | obj), version: ($x.version // null)})) as $db
  | [ $srcs | to_entries[] | .key as $order | .value | . as $f | "auto/\(.source).json" as $file
      | if .unreadable then {source, file: $file, errors: ["\($file): not valid JSON"], entries: []}
        elif (.data | type) != "object" or (.data.results | type) != "object" then {source, file: $file, errors: ["\($file): \(shape)"], entries: []}
        else .data as $d
          | [ (if ($d.prefix | nonempty) then empty else "\($file): prefix is required: the note prefix this source writes, like \"Runs (2026-12-16, API/CLI):\"" end),
              (if ($d.date | isdate) then empty else "\($file): date is required, as YYYY-MM-DD" end) ] as $ferr
          | [ $d.results | to_entries[] | .key as $id | .value as $r | ($cmap[$id] // null) as $c
              # The card dates each case by its own answer (later_answers).
              | (if $f.source == "later-card" and ($r | obj | (.date | isdate) and (.prefix | nonempty)) then $r else $d end) as $of
              | {id: $id, r: $r, source: $f.source, prefix: $of.prefix, date: $of.date, order: $order,
                 errors: (if $c == null then ["\($file): \($id | tojson) is not a case id on this page (check-cases lists them)"]
                          else [$r | entry_errors($c) | "\($file) \($id): \(.)"] end)} ] as $es
          | {source, file: $file, prefix: $d.prefix, date: $d.date, errors: ($ferr + [$es[].errors[]]),
             entries: (if ($ferr | length) > 0 then [] else [$es[] | select((.errors | length) == 0) | del(.errors)] end),
             total: ($es | length), emptied: (($es | length) == 0 and ($d.reopened | arr | length) > 0)}
        end ] as $per
  | [ $per[].errors[] ] as $errors
  | [ $per[].entries[] ] as $entries
  | { sources: [ $per[] | {source, file, prefix: (.prefix // null), date: (.date // null), results: (.total // 0), merged: (.entries | length)} ],
      merged: ([ $per[] | {key: .source, value: (.entries | length)} ] | from_entries),
      errors: ($errors + (if ($srcs | length) == 0 then ["no agent result sources: write auto/{source}.json first (references/testing.md, Results)"] else [] end)),
      warnings: ([ $per[] | select((.errors | length) == 0 and (.entries | length) == 0 and .emptied != true) | "\(.file) contributed 0 results" ]
        + [ $entries[] | $cmap[.id] as $c | select(.r | was_run($c.stake; $c.changes) == "unclear")
            | "auto/\(.source).json \(.id): this case changes something. Say changed: true when the run got that far or may have, or false when it stopped before. Until then it counts as run" ]) }
  | if (.errors | length) > 0 then . else
    . as $head
    | [ $entries | group_by(.id)[] | sort_by(.date, .order) as $es
        | $es[0].id as $id | $cmap[$id] as $c
        | ($db[$id] // null) as $d | ($d.b // {}) as $b
        | ([$es[].r.covered // [] | .[]] | unique) as $cov
        | ([range(0; $c.n)] - $cov) as $uncovered
        | [$es[].r.verdict] as $vs
        # A check skipped on the card is no pass. Once other sources cover the
        # rest, nothing is left to wait for, so it doesn'"'"'t hold the case open.
        | any($es[]; .source == "later-card" and .r.verdict == "open") as $skipped
        | (if ($vs | index("fail")) != null then "fail"
           elif ($vs | index("superseded")) != null then "superseded"
           elif ($vs | index("skip")) != null then "skip"
           elif (($vs | index("pass")) != null or $skipped) and ($uncovered | length) == 0 then "pass"
           elif ($vs | index("blocked")) != null then "blocked"
           else "open" end) as $v0
        | (if ($v0 == "fail" or $v0 == "pass") and ($uncovered | length) > 0 then "open" else $v0 end) as $v
        # The newest source that says who the case waits on is right. On the day of
        # an answer on the card, that is the other source, whatever its name. Three
        # exceptions: the card knows nothing of the other sources, so its own wait
        # is worked out again here. A blocked case keeps the wait that blocks it. And
        # a wait for a date that is no newer than the answer may be for that check.
        | ($es | map(select((.r.waiting_on | nonempty) and ((($skipped and $v == "blocked") | not) or .r.verdict == "blocked")))
           | sort_by(.date, .source != "later-card", .order)) as $wc
        # No source said who it waits on: whoever has what is still uncovered.
        # A source'"'"'s wait for a date that has come (every check still
        # uncovered has a when, and none is later) ends, and goes to them too.
        | ([$c.checks[] | select(type == "object" and (.expect | IN($uncovered[])))]) as $uk
        | ($uk | timing($dep; $now)) as $tm
        | (($uk | length) > 0 and ($uk | map((.when // null) | when_ok) | all) and ($tm.later | length) == 0) as $came
        | ($c.checks | left_to($uncovered; $dep; $now)) as $rest
        | (if ($wc | length) == 0 or $wc[-1].source == "later-card"
             or ($wc[-1].r.waiting_on == "time" and any($es[]; .source == "later-card" and .date >= $wc[-1].date)) then $rest
           else ($wc[-1] | {waiting_on: .r.waiting_on, next: (.r.next // "")}) end)
          | (if .waiting_on == "time" and $came and $rest.waiting_on != "time" then $rest | .next += ": its date has come" else . end) as $w
        | (($b.note // "") | tostring) as $note0
        | ([$es[] | paragraph] | reduce .[] as $p ([]; if (map(. == $p) | any) then . else . + [$p] end)
           | map(select(. as $p | $note0 | contains($p) | not))) as $paras
        | (if ($paras | length) == 0 then $note0
           else ($note0 | if (trim | length) > 0 then . + "\n\n" else "" end) + ($paras | join("\n\n")) end) as $note
        | ($b.status // "") as $st0
        | (($st0 | type) == "string" and ($st0 | member(STATUSES))) as $has_status
        | ($has_status and (($b | agent_set) | not)) as $operator
        | (if $operator or ($v == "open" and $has_status) then $st0 elif $v == "open" then "" else $v end) as $status
        | (if $operator then {}
           elif $status == "" or $status == "blocked" then
             (if $v == "open" or $v == "blocked" then $w else {} end)
           else {waiting_on: "", next: ""} end) as $wf
        | ("\($es | map(.date) | max) (auto)") as $at
        | (if $operator then {note: $note}
           else {status: $status, note: $note} + $wf
                + (if $status != $st0 or ($d == null) then {status_by: "agent"} else {} end) end) as $want
        | ($want | with_entries(select(. as $e | ($b[$e.key] // "") != $e.value))) as $patch
        | { id: $id, title: $c.title, verdict: $v, status: $status, operator: $operator,
            waiting_on: (if $status == "" or $status == "blocked" then ($wf.waiting_on // $b.waiting_on // null) else null end),
            next: (if $status == "" or $status == "blocked" then ($wf.next // $b.next // null) else null end),
            uncovered: $uncovered, sources: [$es[].source] | unique,
            downgraded: (($v0 == "fail" or $v0 == "pass") and $v == "open"), was: $v0,
            disagree: ($operator and $v != "open" and $v != $st0), was_status: $st0,
            write: (if ($patch | length) == 0 then null
                    elif $d == null then {op: "set", collection: "results", doc_id: $id,
                                          data: ({id: $id, status: "", note: "", status_by: "agent"} + ($want | with_entries(select(.value != ""))) + {at: $at})}
                    else {op: "update", collection: "results", doc_id: $id,
                          data: ($patch + (if $operator then {} else {at: $at} end))}
                         + (if $d.version != null then {if_version: $d.version} else {} end) end),
            pin: ($d != null and $d.version == null) } ] as $res
    | [ $res[] | .write | select(. != null) ] as $writes
    | {status: "ok"} + $head + {
        cases: ($res | length),
        changed: ($writes | length),
        unchanged: [ $res[] | select(.write == null) | .id ],
        batches: [ range(0; ($writes | length); 50) as $i | $writes[$i:$i + 50] ],
        pins_needed: [ $res[] | select(.write != null and .write.op == "update" and .pin) | .id ],
        kept: [ $res[] | select(.operator) | {id, status: .was_status, agents: .verdict} ],
        disagree: [ $res[] | select(.disagree) | {id, operator: .was_status, agents: .verdict} ],
        downgraded: [ $res[] | select(.downgraded) | {id, verdict: .was, uncovered: (.uncovered | fmt_idx)} ],
        results: [ $res[] | {id, title, status, waiting_on, next, uncovered, sources} ] }
    end;
'

# Every agent result source, in name order → $WORK/sources.jsonl.
load_sources() {
  local f b
  : > "$WORK/sources.jsonl"
  if [[ -d "$RUN_DIR/auto" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      b=$(basename "$f" .json)
      jq -cs --arg s "$b" 'if length == 1 then {source: $s, data: .[0]} else {source: $s, unreadable: true} end' "$f" 2>/dev/null \
        >> "$WORK/sources.jsonl" \
        || jq -cn --arg s "$b" '{source: $s, unreadable: true}' >> "$WORK/sources.jsonl"
    done < <(find "$RUN_DIR/auto" -maxdepth 1 -type f -name '*.json' | LC_ALL=C sort)
  fi
}

cmd_merge() {
  [[ -n "$DATA_DIR" ]] || DATA_DIR="$RUN_DIR/dbdump/results"
  [[ -e "$DATA_DIR" ]] || die "parse_args" "no db dump at $DATA_DIR: run ArtifactData list on results with out_dir $RUN_DIR/dbdump first (an empty folder for a page with no results yet)"
  load_input
  validate_cases > "$WORK/verrors.json" || die "merge" "the cases fail validation: run check-cases and fix them first"
  ( load_docs "$DATA_DIR" ) > "$WORK/docs.json" || { cat "$WORK/docs.json"; exit 2; }
  load_sources
  jq -c --slurpfile docs "$WORK/docs.json" --slurpfile srcs "$WORK/sources.jsonl" --slurpfile rel "$WORK/release.json" --arg now "$NOW" \
    "$MERGE"' merge($docs[0]; $srcs; $rel[0]; $now | fromdateiso8601)' \
    "$WORK/valid.json" > "$WORK/merge.json" 2>&1 || die "merge" "merge filter failed: $(head -c 400 "$WORK/merge.json")"
  if [[ "$(jq -r '.errors | length' "$WORK/merge.json")" != "0" ]]; then
    jq -c '{status: "error", step: "merge", errors, warnings, merged, sources}' "$WORK/merge.json"
    exit 1
  fi
  write_atomic "$RUN_DIR/merge.json" < "$WORK/merge.json" || die "merge" "could not write $RUN_DIR/merge.json"
  cat "$WORK/merge.json"
}

# ---------------------------------------------------------------------------
# Mirror: the tally as one static HTML page (no script, no external assets)
# for the profile's results mirror. Every text is HTML-escaped, and braces
# too, so a product that resolves {{ … }} tags in its HTML finds none.

# shellcheck disable=SC2016
MIRROR='
def h: tostring | @html | gsub("\\{"; "&#123;") | gsub("\\}"; "&#125;");
def url_ok: type == "string" and test("^https://[^\\s\"<>{}]+$");
def items($xs): if ($xs | length) == 0 then "<p class=\"none\">None.</p>"
                else "<ul>" + ($xs | map("<li><b>" + (.id | h) + "</b> " + (.title | h) + (if (.next | nonempty) then " <span class=\"next\">→ " + (.next | h) + "</span>" elif (.still | nonempty) then " <span class=\"next\">" + (.still | h) + "</span>" else "" end) + "</li>") | join("")) + "</ul>" end;
def LABELS: {operator: "The operator", agent: "The agent", access: "Access: a sign-in, a key or an account", time: "Time: a date, a wait or the next release", unknown: "Not said: these notes need a waiting_on"};
. as $t | ($rel[0] | obj) as $r
| (if ($r.title | nonempty) then $r.title else "\($r.product // (($r.repo // "") | split("/") | last)) \($r.tag // "")" + " release" end) as $title
| (if ($r.plan_url | url_ok) then $r.plan_url else $page end) as $page
| [ "<!DOCTYPE html>", "<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">",
    "<title>" + ($title | h) + ": results</title>",
    "<style>body{font:15px/1.5 system-ui,sans-serif;margin:0 auto;max-width:1100px;padding:24px 16px;color:#111}h1{font-size:28px;margin:0 0 4px}h2{font-size:20px;margin:28px 0 8px;border-bottom:2px solid #1240e0}h3{font-size:16px;margin:16px 0 4px}table{border-collapse:collapse;width:100%}th,td{text-align:left;padding:4px 8px;border-bottom:1px solid #dde;vertical-align:top}.sub,.none,.foot{color:#555}.line{font-size:18px;font-weight:600}.next{color:#444}.s-pass{color:#0f7a3d}.s-fail{color:#c41d2b}.s-blocked{color:#a35c00}</style>",
    "</head><body>",
    "<h1>" + ($title | h) + ": results</h1>",
    "<p class=\"sub\">Updated " + ($now | h) + (if ($page | url_ok) then " · statuses are set on the <a href=\"" + ($page | h) + "\">release page</a>" else "" end) + "</p>",
    "<p class=\"line\">" + ($t.line | h) + "</p>",
    "<p>" + ($t.waiting_line | h) + "</p>",
    "<h2>Waiting on</h2>",
    ( ("operator", "agent", "access", "time", "unknown") as $k | select(($t.waiting[$k] | length) > 0)
      | "<h3>" + (LABELS | .[$k] | h) + " (" + ($t.waiting[$k] | length | tostring) + ")</h3>" + items($t.waiting[$k]) ),
    (if ([$t.waiting[] | length] | add) == 0 then "<p class=\"none\">Nothing is open or blocked.</p>" else empty end),
    "<h2>Failed (" + ($t.fail | length | tostring) + ")</h2>", items($t.fail),
    "<h2>By area</h2><table><tr><th>Area</th><th>Cases</th><th>Pass</th><th>Fail</th><th>Blocked</th><th>Skip</th><th>Superseded</th><th>Open</th></tr>",
    ( $t.by_area[] | "<tr><td>" + (.area | h) + "</td>" + ([.total, .pass, .fail, .blocked, .skip, .superseded, .open] | map("<td>" + tostring + "</td>") | join("")) + "</tr>" ),
    "</table>",
    "<h2>Every case</h2><table><tr><th>Case</th><th>Area</th><th>Title</th><th>Status</th><th>Waiting on</th><th>Next</th></tr>",
    ( $t.rows[] | "<tr><td>" + (.id | h) + "</td><td>" + (.area | h) + "</td><td>" + (.title | h) + "</td><td class=\"s-" + (.status | h) + "\">" + (.status | h)
                  + "</td><td>" + (.waiting_on // "" | h) + "</td><td>" + (.next // "" | h) + "</td></tr>" ),
    "</table>",
    "<p class=\"foot\">A read-only mirror, rendered by the crow-release skill from the release page'"'"'s results after each tier. Set statuses on that page, not here.</p>",
    "</body></html>" ]
| join("\n")
'

cmd_mirror() {
  [[ -n "$OUT" ]] || OUT="$RUN_DIR/mirror.html"
  tally_json mirror
  local page=""
  [[ -f "$RUN_DIR/artifact-url" ]] && page=$(head -n 1 "$RUN_DIR/artifact-url" | tr -d '[:space:]')
  jq -r --slurpfile rel "$WORK/release.json" --arg page "$page" --arg now "$(date -u '+%Y-%m-%d %H:%M UTC')" "$COMMON$MIRROR" "$WORK/tally.json" \
    > "$WORK/mirror.html" 2>&1 || die "mirror" "could not render the mirror: $(head -c 400 "$WORK/mirror.html")"
  write_atomic "$OUT" < "$WORK/mirror.html" || die "mirror" "could not write $OUT"
  jq -c --arg out "$OUT" --argjson bytes "$(wc -c < "$OUT" | tr -d ' ')" '{status: "ok", out: $out, bytes: $bytes, line, waiting_line}' "$WORK/tally.json"
}

# ---------------------------------------------------------------------------
# Sources: the text of every PR in the release, and of the issues they close.
# What is in the release comes from Crow's record (RUN/record.json, written by
# `release.sh facts`), never from the notes or git log.

cmd_sources() {
  local rec="$RUN_DIR/record.json"
  [[ -f "$rec" ]] || die "sources" "no record.json in $RUN_DIR: run release.sh facts first"
  jq -e '(.repo | type) == "string" and (.version | type) == "string" and (.commit | type) == "string" and (.changes | type) == "array"' "$rec" >/dev/null 2>&1 \
    || die "sources" "record.json is not a release record: run release.sh facts again"
  REPO=$(jq -r '.repo' "$rec"); TAG=$(jq -r '.version' "$rec"); PREV=$(jq -r '.since // .since_commit // ""' "$rec")
  [[ -n "$REPO_PATH" ]] || die "parse_args" "--path is required: a local clone of $REPO (it is only read, never checked out)"
  command -v git >/dev/null 2>&1 || die "preflight" "git is required"
  command -v "$GH_BIN" >/dev/null 2>&1 || die "preflight" "gh is required"
  git -C "$REPO_PATH" rev-parse --git-dir >/dev/null 2>&1 || die "sources" "not a git checkout: $REPO_PATH"
  work_dir
  mkdir -p "$RUN_DIR/prs" "$RUN_DIR/issues" || die "sources" "cannot create $RUN_DIR"

  local head_sha prev_sha err
  head_sha=$(jq -r '.commit' "$rec"); prev_sha=$(jq -r '.since_commit // .since // ""' "$rec")
  if ! git -C "$REPO_PATH" cat-file -e "$head_sha^{commit}" 2>/dev/null || ! git -C "$REPO_PATH" cat-file -e "$prev_sha^{commit}" 2>/dev/null; then
    err=$(git -C "$REPO_PATH" fetch origin --tags --quiet 2>&1) || die "sources" "git fetch failed in $REPO_PATH: $err"
  fi
  git -C "$REPO_PATH" cat-file -e "$head_sha^{commit}" 2>/dev/null || die "sources" "$REPO_PATH does not have the release's commit $head_sha: is it a clone of $REPO?"
  prev_sha=$(git -C "$REPO_PATH" rev-parse --verify --quiet "$prev_sha^{commit}") || die "sources" "$REPO_PATH does not have the start of the release, $PREV"

  # When each release was published: it bounds which cross-repo fixes shipped.
  # The tag may not exist yet, so the end of the range may be open.
  local releases note=""
  if ! releases=$("$GH_BIN" release list -R "$REPO" --limit 50 --json tagName,publishedAt,isDraft,isPrerelease 2>&1) \
     || ! jq -e 'type == "array"' <<<"$releases" >/dev/null 2>&1; then
    note="could not list the releases of $REPO, so fixes from other repos are matched by commit dates: ${releases:0:200}"; releases='[]'
  fi
  jq -c --arg t "$TAG" '([.[] | select(.tagName == $t and (.isDraft | not))] | .[0]) // {} | {publishedAt: (.publishedAt // null)}' <<<"$releases" > "$WORK/release.json"

  local label_log=""
  if [[ -n "$CUSTOMER_LABEL" ]]; then
    label_log=$(git -C "$REPO_PATH" log --first-parent -i -F --grep="$CUSTOMER_LABEL" --format='%s' "$prev_sha..$head_sha") \
      || die "sources" "git log --grep failed for $PREV..$TAG"
  fi
  printf '%s\n' "$label_log" > "$WORK/label-subjects.txt"

  local nums
  nums=$(jq -r '[.changes[] | .pr | select(type == "number")] | unique | .[]' "$rec")
  printf '%s\n' "$nums" | write_atomic "$RUN_DIR/prs/list.txt" || die "sources" "could not write prs/list.txt"

  # Each PR and closing issue, saved once (--refresh fetches again): JSON for
  # the helper, Markdown for the case-writing agents.
  local pr f fetched=0 failed=() issue_failed=() pr_json
  : > "$WORK/pr-meta.jsonl"
  for pr in $nums; do
    f="$RUN_DIR/prs/$pr.json"
    if [[ $REFRESH -eq 1 || ! -s "$f" ]]; then
      if pr_json=$("$GH_BIN" pr view "$pr" -R "$REPO" \
            --json number,title,body,labels,closingIssuesReferences,files,url,author,mergedAt 2>/dev/null) \
         && jq -e 'type == "object" and (.number | type) == "number"' <<<"$pr_json" >/dev/null 2>&1; then
        printf '%s\n' "$pr_json" | write_atomic "$f" || die "sources" "could not write $f"
        fetched=$((fetched+1))
      else
        failed+=("$pr"); continue
      fi
    fi
    # shellcheck disable=SC2016
    jq -r '"# PR \(.number): \(.title)",
           "labels: \([(.labels // [])[] | .name] | join(","))",
           "closes: \([(.closingIssuesReferences // [])[] | "#\(.number)"] | join(" "))",
           "files: \([(.files // [])[] | .path] | join(" "))",
           "url: \(.url // "")",
           "",
           (.body // "")' "$f" | write_atomic "$RUN_DIR/prs/$pr.md" || die "sources" "could not write prs/$pr.md"
    # An issue of this repo has no repo here. GitHub may write the name with
    # capitals, and Crow doesn't.
    # shellcheck disable=SC2016
    jq -c --arg repo "$REPO" '{pr: .number, labels: [(.labels // [])[] | .name],
            issues: [(.closingIssuesReferences // [])[]
                     | {n: .number, repo: (if (.repository | type) == "object" then "\(.repository.owner.login)/\(.repository.name)" else null end)}
                     | if ((.repo // "") | ascii_downcase) == ($repo | ascii_downcase) then .repo = null else . end]}' \
      "$f" >> "$WORK/pr-meta.jsonl"
  done

  local n irepo iname ijson
  : > "$WORK/issue-meta.jsonl"
  while IFS=$'\t' read -r n irepo; do
    [[ -n "$n" ]] || continue
    [[ -n "$irepo" && "$irepo" != "null" ]] || irepo="$REPO"
    if [[ "$irepo" == "$REPO" ]]; then iname="$n"; else iname="${irepo//\//-}-$n"; fi
    f="$RUN_DIR/issues/$iname.json"
    if [[ $REFRESH -eq 1 || ! -s "$f" ]]; then
      if ijson=$("$GH_BIN" issue view "$n" -R "$irepo" --json number,title,body,labels,url 2>/dev/null) \
         && jq -e 'type == "object"' <<<"$ijson" >/dev/null 2>&1; then
        printf '%s\n' "$ijson" | write_atomic "$f" || die "sources" "could not write $f"
      else
        issue_failed+=("$irepo#$n"); continue
      fi
    fi
    jq -r '"# Issue \(.number): \(.title)", "labels: \([(.labels // [])[] | .name] | join(","))", "url: \(.url // "")", "", (.body // "")' \
      "$f" | write_atomic "$RUN_DIR/issues/$iname.md" || die "sources" "could not write issues/$iname.md"
    jq -c --arg repo "$irepo" '{n: .number, repo: $repo, labels: [(.labels // [])[] | .name]}' "$f" >> "$WORK/issue-meta.jsonl"
  done < <(jq -rs '[.[].issues[]] | unique_by([.n, .repo])[] | "\(.n)\t\(.repo)"' "$WORK/pr-meta.jsonl")

  local failed_json issue_failed_json
  failed_json=$(printf '%s\n' "${failed[@]+"${failed[@]}"}" | jq -Rsc 'split("\n") | map(select(length > 0) | tonumber)')
  issue_failed_json=$(printf '%s\n' "${issue_failed[@]+"${issue_failed[@]}"}" | jq -Rsc 'split("\n") | map(select(length > 0))')

  # shellcheck disable=SC2016
  jq -n --arg repo "$REPO" --arg clabel "$CUSTOMER_LABEL" --arg note "$note" \
    --argjson fetched "$fetched" --argjson failed "$failed_json" --argjson ifailed "$issue_failed_json" \
    --slurpfile r "$rec" --slurpfile pm "$WORK/pr-meta.jsonl" --slurpfile im "$WORK/issue-meta.jsonl" --rawfile ls "$WORK/label-subjects.txt" '
    def member($xs): . as $v | $xs | map(. == $v) | any;
    def lc: ascii_downcase;
    ($clabel | lc) as $l
    | (reduce $im[] as $i ({}; .["\($i.repo)#\($i.n)"] = $i.labels)) as $ilabels
    | ([$ls | split("\n")[] | (capture("\\(#(?<n>[0-9]+)\\)\\s*$") // capture("^Merge pull request #(?<n>[0-9]+)") // empty) | .n | tonumber] | unique) as $by_log
    | (if $clabel == "" then [] else
        [ $pm[] | . as $m
          | ([ (if ($l | member($m.labels | map(lc))) then "label" else empty end),
               (if ([$m.issues[] | ($ilabels["\(.repo // $repo)#\(.n)"] // []) | map(lc) | . as $ls | $l | member($ls)] | any) then "issue-label" else empty end),
               (if ($m.pr | member($by_log)) then "commit" else empty end) ]) as $why
          | select(($why | length) > 0) | {pr: $m.pr, why: $why} ] end) as $cust
    | { status: "ok",
        prs: ([$r[0].changes[] | .pr | select(type == "number")] | unique | length),
        direct_commits: [$r[0].changes[] | select((.pr | type) != "number") | {id, title}],
        customer: (if $clabel == "" then null else {"label": $clabel, prs: [$cust[].pr], why: $cust} end),
        fetched: $fetched, fetch_failed: $failed, issue_fetch_failed: $ifailed,
        warnings: (
          (if $note != "" then [$note] else [] end)
          + (if ($failed | length) > 0 then ["could not fetch PRs \($failed | map(tostring) | join(", ")): run sources again"] else [] end)
          + (if ($ifailed | length) > 0 then ["could not fetch issues \($ifailed | join(", ")): run sources again"] else [] end)) }
  ' > "$WORK/sources.json" 2>&1 || die "sources" "could not put the sources together: $(cat "$WORK/sources.json")"

  # The customer split goes into release.json; everything else there is kept.
  if [[ -n "$CUSTOMER_LABEL" ]]; then
    local existing="$RUN_DIR/release.json"
    [[ -f "$existing" ]] || echo '{}' > "$existing"
    jq -e 'type == "object"' "$existing" >/dev/null 2>&1 || die "sources" "release.json is not a JSON object: $existing"
    jq --slurpfile s "$WORK/sources.json" '.customer = ((.customer // {}) + {"label": $s[0].customer["label"], prs: $s[0].customer.prs})' \
      "$existing" > "$WORK/release-new.json" || die "sources" "could not update release.json"
    write_atomic "$existing" < "$WORK/release-new.json" || die "sources" "could not write release.json"
  fi

  find_regressions "$prev_sha" "$releases"

  jq -c --arg dir "$RUN_DIR" --slurpfile rg "$RUN_DIR/regressions.json" '
         {status, dir: $dir, prs, direct_commits, customer_prs: (if .customer == null then null else .customer.prs end),
          customer_why: (if .customer == null then null else .customer.why end),
          fetched, fetch_failed, issue_fetch_failed,
          regressions: [$rg[0].regressions[].ref], known_open: [$rg[0].known_open[].ref],
          warnings: (.warnings + $rg[0].warnings)}' "$WORK/sources.json"
}

# Regressions: every sub-issue of an earlier "… test pass findings" epic of
# this repo that this release fixes, with its Verify after release checks
# parsed, plus the ones still open (known_open). A same-repo finding counts when a PR that closed it is in this
# release's PR set. A cross-repo finding (its fix shipped in another repo)
# counts when it was closed as completed between the previous release's
# publish and this one's, or by a PR in this release. Writes RUN/regressions.json.
# Never fatal: a failed lookup is a warning, and the file says what is missing.
find_regressions() { # find_regressions <prev sha> <releases json>
  local prev_sha="$1" releases="$2" epics err prev_ct
  prev_ct=$(git -C "$REPO_PATH" log -1 --format=%ct "$prev_sha" 2>/dev/null) || prev_ct=0
  : > "$WORK/rg-items.jsonl"; : > "$WORK/rg-closers.jsonl"
  local warn=()

  if ! epics=$("$GH_BIN" issue list -R "$REPO" --state all --search 'test pass findings in:title' \
                 --json number,title,url,createdAt,body --limit 50 2>&1) \
     || ! jq -e 'type == "array"' <<<"$epics" >/dev/null 2>&1; then
    warn+=("could not search $REPO for earlier test pass findings epics: ${epics:0:200}"); epics='[]'
  fi
  # shellcheck disable=SC2016
  jq -c --arg tag "$TAG" --slurpfile rel "$WORK/release.json" '
    (($rel[0].publishedAt // null) | if type == "string" then fromdateiso8601 else null end) as $pub
    | [ .[] | select((.title // "") | test("test pass findings\\s*$"; "i"))
        | . + {tag: (.title | capture("^\\s*(?<t>\\S+)").t)}
        | select(.tag != $tag)
        | select($pub == null or ((.createdAt // "") | test("^[0-9]{4}-") | not) or ((.createdAt | fromdateiso8601) <= $pub)) ]
    | sort_by(.createdAt // "") | reverse' <<<"$epics" > "$WORK/rg-epics.json" 2>/dev/null || echo '[]' > "$WORK/rg-epics.json"

  # Each epic's sub-issues, or its task list (`- [ ] T1 — #N`, `owner/repo#N`)
  # when it has none, normalized to {repo, number, title, state, reason,
  # closed_at, url, body, epic, epic_tag}.
  local n etag subs refs r inum ij
  while IFS=$'\t' read -r n etag; do
    [[ -n "$n" ]] || continue
    # An empty list means the epic has no sub-issues: fall back to its task
    # list. A failed call (or a reply that isn't a list) is a warning too, so
    # a lost epic never looks like an epic with nothing in it.
    if ! subs=$("$GH_BIN" api "repos/$REPO/issues/$n/sub_issues?per_page=100" 2>&1) \
       || ! jq -e 'type == "array"' <<<"$subs" >/dev/null 2>&1; then
      warn+=("could not list the sub-issues of $REPO#$n (the $etag findings epic), so only its task list was read: ${subs:0:200}")
      subs='[]'
    fi
    if jq -e 'length > 0' <<<"$subs" >/dev/null 2>&1; then
      # shellcheck disable=SC2016
      jq -c --arg epic "$REPO#$n" --arg etag "$etag" '.[]
        | {repo: ((.repository_url // "") | sub("^.*/repos/"; "")), number, title, state: ((.state // "") | ascii_downcase),
           reason: ((.state_reason // "") | ascii_downcase), closed_at, url: .html_url, body: (.body // ""),
           epic: $epic, epic_tag: $etag}' <<<"$subs" >> "$WORK/rg-items.jsonl"
      continue
    fi
    # shellcheck disable=SC2016
    refs=$(jq -r --arg n "$n" --arg repo "$REPO" '.[] | select((.number | tostring) == $n) | (.body // "") | split("\n")[]
             | select(test("^\\s*[-*] \\[[ xX]\\] "))
             | capture("(?<r>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#(?<n>[0-9]+)") // empty
             | "\(.r // $repo)\t\(.n)"' "$WORK/rg-epics.json")
    while IFS=$'\t' read -r r inum; do
      [[ -n "$inum" ]] || continue
      if ij=$("$GH_BIN" issue view "$inum" -R "$r" --json number,title,state,stateReason,closedAt,body,url 2>/dev/null) \
         && jq -e 'type == "object"' <<<"$ij" >/dev/null 2>&1; then
        # shellcheck disable=SC2016
        jq -c --arg repo "$r" --arg epic "$REPO#$n" --arg etag "$etag" '
          {repo: $repo, number, title, state: ((.state // "") | ascii_downcase), reason: ((.stateReason // "") | ascii_downcase),
           closed_at: .closedAt, url, body: (.body // ""), epic: $epic, epic_tag: $etag}' <<<"$ij" >> "$WORK/rg-items.jsonl"
      else
        warn+=("could not read $r#$inum from the $etag findings epic")
      fi
    done <<<"$refs"
  done < <(jq -r '.[] | "\(.number)\t\(.tag)"' "$WORK/rg-epics.json")

  # Which closed findings could this release have fixed? Ask GitHub which PRs
  # closed each one, but only for those closed after the previous tag's commit
  # (a day early, for clock skew): older ones shipped in an earlier release.
  local cand
  # shellcheck disable=SC2016
  cand=$(jq -rs --argjson since "$(( prev_ct > 86400 ? prev_ct - 86400 : 0 ))" '
    unique_by([(.repo | ascii_downcase), .number])[]
    | select(.state == "closed" and .reason != "not_planned")
    | select(((.closed_at // "") | test("^[0-9]{4}-")) and ((.closed_at | fromdateiso8601) >= $since))
    | "\(.repo)\t\(.number)"' "$WORK/rg-items.jsonl")
  local cj
  while IFS=$'\t' read -r r inum; do
    [[ -n "$inum" ]] || continue
    if cj=$("$GH_BIN" issue view "$inum" -R "$r" --json closedByPullRequestsReferences 2>/dev/null) \
       && jq -e 'type == "object"' <<<"$cj" >/dev/null 2>&1; then
      # shellcheck disable=SC2016
      jq -c --arg repo "$r" --argjson n "$inum" '{repo: $repo, number: $n, closed_by: [(.closedByPullRequestsReferences // [])[]
          | {repo: (if (.repository | type) == "object" and (.repository.owner | type) == "object" then "\(.repository.owner.login)/\(.repository.name)"
                    else ((.url // "") | capture("github\\.com/(?<r>[^/]+/[^/]+)/pull/").r // null) end),
             number, url}]}' <<<"$cj" >> "$WORK/rg-closers.jsonl"
    else
      warn+=("could not read which PRs closed $r#$inum")
    fi
  done <<<"$cand"

  local warn_json
  warn_json=$(printf '%s\n' "${warn[@]+"${warn[@]}"}" | jq -Rsc 'split("\n") | map(select(length > 0))')
  # shellcheck disable=SC2016
  jq -n --arg repo "$REPO" --arg tag "$TAG" --arg prev "$PREV" --argjson prev_ct "$prev_ct" --argjson warn "$warn_json" \
    --argjson releases "$releases" --slurpfile rel "$WORK/release.json" --slurpfile epics "$WORK/rg-epics.json" \
    --rawfile list "$RUN_DIR/prs/list.txt" --slurpfile items "$WORK/rg-items.jsonl" --slurpfile closers "$WORK/rg-closers.jsonl" '
    def trim: sub("^\\s+"; "") | sub("\\s+$"; "");
    def ts: if type == "string" and test("^[0-9]{4}-") then fromdateiso8601 else null end;
    def first_index(f): [to_entries[] | select(.value | f) | .key] | .[0];
    # The Verify after release list (docs/ticket-standard.md): "- **step**",
    # then "  - field: value" sub-items; deeper lines continue the last field.
    def verify_section:
      (. // "") | gsub("\r"; "") | split("\n") as $lines
      | ($lines | first_index(test("^\\s*(#{1,6}\\s*)?\\*{0,2}Verify after release\\*{0,2}:?\\s*$"; "i"))) as $s
      | if $s == null then null
        else $lines[($s + 1):] as $rest
          | ($rest | first_index(test("^#{1,6}\\s") or test("^\\*\\*[^*]+\\*\\*:?\\s*$"))) as $e
          | ($rest | if $e == null then . else .[0:$e] end) end;
    def parse_verify:
      reduce .[] as $l ({checks: [], none: null, last: null};
        if ($l | test("^[-*] \\*\\*.+\\*\\*")) then
          .checks += [{step: ($l | capture("^[-*] \\*\\*(?<s>.+?)\\*\\*").s | trim)}] | .last = null
        elif ($l | test("^[-*] needs:\\s*`?[A-Za-z+-]+`?\\s*·")) then
          # The one-line form older findings used: "- needs: X · how. Expect: …".
          ($l | capture("^[-*] needs:\\s*`?(?<n>[A-Za-z+-]+)`?\\s*·\\s*(?<rest>.*)$")) as $m
          | ($m.rest | capture("^(?<how>.*?)\\s*\\bExpect:\\s*(?<expect>.*)$"; "i") // {how: $m.rest, expect: null}) as $he
          | .checks += [{step: ($he.how | trim | sub("\\.\\s.*$"; "") | if length > 60 then .[0:57] + "…" else . end),
                         step_derived: true, needs: $m.n, how: ($he.how | trim)} + (if $he.expect then {expect: ($he.expect | trim)} else {} end)]
          | .last = null
        elif ($l | test("^\\s*([-*] )?None:")) then .none = ($l | sub("^\\s*([-*] )?None:\\s*"; "") | trim)
        elif (.checks | length) > 0 and ($l | test("^\\s+[-*] [a-z_]+:")) then
          ($l | capture("^\\s+[-*] (?<k>[a-z_]+):\\s*(?<v>.*)$")) as $kv
          | .checks[(.checks | length) - 1][$kv.k] = ($kv.v | trim) | .last = $kv.k
        elif .last != null and ($l | test("^\\s{2,}\\S")) then
          .checks[(.checks | length) - 1][.last] += " " + ($l | trim)
        else . end)
      | .checks |= map(if has("needs") then .needs |= gsub("[`\\s]"; "") else . end
                       | if has("optional") then .optional = ((.optional | gsub("[`\\s]"; "") | ascii_downcase) == "true") else . end)
      | del(.last);
    ([$list | split("\n")[] | split(" ")[] | select(test("^[0-9]+$")) | tonumber] | unique) as $prs
    | ($releases | map(select(.tagName == $prev)) | .[0].publishedAt | ts) as $prev_pub
    | ($prev_pub // $prev_ct) as $from
    | ($rel[0].publishedAt | ts) as $to
    # A repo is the same one however its name is written: Crow uses lower case,
    # GitHub the owner'"'"'s, and a task list whatever was typed.
    | def ours: ((. // "") | ascii_downcase) == ($repo | ascii_downcase);
    (reduce $closers[] as $c ({}; .["\($c.repo)#\($c.number)"] = $c.closed_by)) as $cb
    | [ $items | unique_by([(.repo | ascii_downcase), .number]) | .[]
        | . + {ref: "\(.repo)#\(.number)"}
        | . + {closed_by: ($cb[.ref] // [])} ] as $all
    | [ $all[] | select(.state == "closed" and .reason != "not_planned")
        | . as $i
        | ([.closed_by[] | select((.repo | ours) and (.number | IN($prs[])))] | length > 0) as $in_release
        | ((.repo | ours | not) and ((.closed_by | length) > 0)
           and ((.closed_at | ts) as $t | $t != null and $t > $from and ($to == null or $t <= $to))) as $cross
        | select($in_release or $cross)
        | (.body | verify_section) as $sec
        | ($sec // [] | parse_verify) as $v
        | {ref, id: "fix:\(.repo | sub("/"; ":")):\(.number)", repo, number, title, url, epic, epic_tag, closed_at, closed_by,
           why: (if $in_release then "closed by a PR in this release" else "cross-repo, closed between \($prev) and \($tag)" end),
           verify: $v.checks, verify_none: $v.none, verify_found: ($sec != null)} ] as $fixed
    | { status: "ok", repo: $repo, tag: $tag, prev_tag: $prev,
        epics: [$epics[0][] | {ref: "\($repo)#\(.number)", tag, title, url}],
        regressions: $fixed,
        known_open: [ $all[] | select(.state == "open") | {ref, repo, number, title, url, epic, epic_tag} ],
        closed_not_in_release: [ $all[] | select(.state == "closed" and .reason != "not_planned")
                                 | select(.ref as $r | $fixed | map(.ref == $r) | any | not)
                                 | select(((.closed_at | ts) // 0) > $from)
                                 | {ref, title, closed_at, closed_by: [.closed_by[] | "\(.repo)#\(.number)"]} ],
        warnings: ($warn
          + [ $fixed[] | select(.verify_found | not) | "\(.ref) has no Verify after release list: write its fix: case from the issue by hand" ]
          + [ $fixed[] | select(.verify_found and (.verify | length) == 0 and .verify_none == null)
              | "\(.ref): could not read any check from its Verify after release list" ]) }
  ' > "$WORK/regressions.json" 2>&1 || die "sources" "could not assemble regressions.json: $(cat "$WORK/regressions.json")"
  write_atomic "$RUN_DIR/regressions.json" < "$WORK/regressions.json" || die "sources" "could not write regressions.json"
}

# ---------------------------------------------------------------------------
# Fixes: regressions.json → cases/fixes.json, one case per fixed finding.

cmd_fixes() {
  local src="$RUN_DIR/regressions.json" out="$RUN_DIR/cases/fixes.json"
  [[ -f "$src" ]] || die "fixes" "no regressions.json in $RUN_DIR: run sources first"
  jq -e 'type == "object" and (.regressions | type) == "array"' "$src" >/dev/null 2>&1 \
    || die "fixes" "regressions.json has no regressions list: run sources again"
  if [[ -f "$out" && $REFRESH -eq 0 ]]; then
    die "fixes" "cases/fixes.json exists and may hold your edits; pass --refresh to write it again from regressions.json"
  fi
  work_dir
  # The ticket standard's needs (who can run a check) onto this skill's
  # routing: agent → api/auth-read, agent+aws → env/ops, agent+staff →
  # browser-auth/auth-read, human → human/none. Optional checks are left out
  # of expected (a case passes only when every expected result is covered)
  # and named in the notes instead.
  # shellcheck disable=SC2016
  jq -c "$COMMON"'
    def route: (. // "" | ascii_downcase | gsub("[`\\s]"; "")) as $k
      | if $k == "agent" then {how: "api", needs: "auth-read"}
        elif $k == "agent+aws" then {how: "env", needs: "ops"}
        elif $k == "agent+staff" then {how: "browser-auth", needs: "auth-read"}
        elif $k == "human" then {how: "human", needs: "none"}
        # Older findings named this skill'"'"'s own needs instead.
        elif $k == "auth-read" then {how: "api", needs: "auth-read"}
        elif $k == "ops" then {how: "env", needs: "ops"}
        elif $k == "none" then {how: "public", needs: "none"}
        else {how: "human", needs: "none", unknown: $k} end;
    def text($k): if (.[$k] | type) == "string" and (.[$k] | length) > 0 then .[$k] else null end;
    def closers: [.closed_by | arr | .[] | "\(.repo)#\(.number)"] | join(", ");
    .repo as $run_repo
    | [ .regressions[] | . as $r
      | ([.verify | arr | .[] | select(type == "object" and (.optional != true))]) as $req
      | ([.verify | arr | .[] | select(type == "object" and .optional == true)]) as $opt
      | (if ($req | length) > 0 then $req
         else [{step: "The finding no longer reproduces",
                how: (if $r.verify_none != null then "Nothing to check after the release (\($r.verify_none)): confirm the fix is in this release and record it"
                      else "Read \($r.url) and reproduce its Observation on this release" end),
                expect: "The finding no longer reproduces", needs: "human", _fallback: true}] end) as $checks
      | { id, area: FIXES_AREA,
          title: "\($r.epic_tag) finding \($r.ref): \($r.title)",
          prs: [],
          what_changed: "Filed from the \($r.epic_tag) test pass (\($r.epic)) and closed by \($r | closers): this re-runs its Verify after release checks on the release.",
          where: $r.url,
          setup: [],
          steps: [ $checks[] | (if .step_derived then "" else "\(.step): " end) + (text("how") // "see the issue")
                   + (if text("baseline") then " Baseline (was due before the deploy): \(.baseline)" else "" end)
                   + (if text("when") then " When: \(.when)." else "" end) ],
          expected: [ $checks[] | (if .step_derived then "" else "\(.step): " end) + (text("expect") // "as the issue says") ],
          checks: [ $checks | to_entries[] | .key as $i | .value | (.needs | route) as $rt
                    | {expect: $i, how: $rt.how, needs: $rt.needs,
                       note: ("Verify after release needs: \(.needs // "unset")"
                              + (if $rt.unknown then " (not in the ticket standard: routed to the operator)" else "" end)
                              + (if ._fallback then "; no checks in the issue, so this one was written by fixes" else "" end))} ],
          notes: ([ (if ($opt | length) > 0 then "Optional checks left out (run only if the operator asks): " + ([$opt[] | .step] | join("; ")) + "." else empty end),
                    (if ($r.verify_found | not) then "The issue has no Verify after release list: write checks from it before the tests run." else empty end) ] | join(" ")),
          fix: {issue: $r.ref, url: $r.url, epic: $r.epic, epic_tag: $r.epic_tag, closed_by: [$r.closed_by | arr | .[] | "\(.repo)#\(.number)"]} }
        + (if ($r.repo | ascii_downcase) == ($run_repo // "" | ascii_downcase) then {issues: [$r.number]} else {} end)
      | if .notes == "" then del(.notes) else . end ]
  ' "$src" > "$WORK/fixes.json" 2>&1 || die "fixes" "could not build the fix cases: $(cat "$WORK/fixes.json")"
  local count
  count=$(jq 'length' "$WORK/fixes.json")
  # No fixes: write nothing, and with --refresh remove an earlier fixes.json,
  # so a stale fix: case never stays on the page.
  local removed=false
  if [[ "$count" != "0" ]]; then
    jq '.' "$WORK/fixes.json" | write_atomic "$out" || die "fixes" "could not write $out"
  elif [[ -f "$out" ]]; then
    rm -f "$out" || die "fixes" "could not remove the stale $out"
    removed=true
  fi
  # shellcheck disable=SC2016
  jq -c --arg out "$out" --argjson written "$([[ "$count" != "0" ]] && echo true || echo false)" --argjson removed "$removed" '
    {status: "ok", out: $out, written: $written, removed: $removed, cases: length, ids: map(.id),
     routing: (reduce (.[] | .checks[]) as $k ({how: {}, needs: {}}; .how[$k.how] += 1 | .needs[$k.needs] += 1)),
     to_write_by_hand: [.[] | select(.checks | any(.note | contains("written by fixes"))) | .id],
     unknown_needs: [.[] | select(.checks | any(.note | contains("not in the ticket standard"))) | .id]}' "$WORK/fixes.json"
}

# ---------------------------------------------------------------------------
# Carry-over: what an earlier release's tests left open, blocked or failed, as
# cases of this release.

cmd_gaps() {
  [[ -n "$FROM_DIR" ]] || die "parse_args" "--from is required: the earlier release's run folder"
  [[ "$(cd "$FROM_DIR" 2>/dev/null && pwd)" != "$(cd "$RUN_DIR" 2>/dev/null && pwd)" ]] \
    || die "parse_args" "--from and --dir must be different runs"
  [[ -f "$RUN_DIR/record.json" ]] || die "gaps" "no record.json in $RUN_DIR: run release.sh facts first"
  TAG=$(jq -r '.version // ""' "$RUN_DIR/record.json")
  [[ -n "$TAG" ]] || die "gaps" "record.json names no version: run release.sh facts again"
  [[ -f "$FROM_DIR/release.json" ]] || die "gaps" "no release.json in $FROM_DIR"
  local data="${DATA_DIR:-$FROM_DIR/dbdump/results}"
  [[ -e "$data" ]] || die "gaps" "no db dump at $data: dump the previous page's results (ArtifactData list, out_dir $FROM_DIR/dbdump) first"
  local have_json
  have_json=$(printf '%s' "$HAVE" | tr ',' '\n' | jq -Rsc 'split("\n") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))')
  # shellcheck disable=SC2016
  jq -e 'all(.[]; . == "local" or . == "ops" or . == "member")' <<<"$have_json" >/dev/null \
    || die "parse_args" "--have takes a comma list of local, ops and member"

  # The previous pass: its cases (validated) and its results.
  local run="$RUN_DIR"
  RUN_DIR="$FROM_DIR"; load_input
  validate_cases > "$WORK/verrors.json" || die "gaps" "the previous pass's cases fail validation: run check-cases --dir $FROM_DIR"
  cp "$WORK/valid.json" "$WORK/prev-valid.json"; cp "$WORK/release.json" "$WORK/prev-release.json"
  ( load_docs "$data" ) > "$WORK/prev-docs.json" || { cat "$WORK/prev-docs.json"; exit 2; }
  RUN_DIR="$run"
  local cur="$RUN_DIR/dbdump/results"
  if [[ -e "$cur" ]]; then ( load_docs "$cur" ) > "$WORK/cur-docs.json" || { cat "$WORK/cur-docs.json"; exit 2; }
  else echo '[]' > "$WORK/cur-docs.json"; fi

  # shellcheck disable=SC2016
  jq -c --slurpfile pdocs "$WORK/prev-docs.json" --slurpfile cdocs "$WORK/cur-docs.json" \
    --slurpfile prel "$WORK/prev-release.json" \
    --arg tag "$TAG" --arg from "$FROM_DIR" --argjson have "$have_json" "$COMMON"'
    def body: if type == "object" and (.data | type) == "object" then .data else . end;
    def dbmap($d): reduce ($d[] | select(.id != null)) as $x ({}; .[$x.id] = ($x.raw | body));
    def tail($n): if length > $n then "…" + .[length - $n:] else . end;
    def still: (.note // "") | tostring
      | ([scan("Still (?:manual|open)[^\n]*")] | last) // (if length > 0 then tail(240) else "" end);
    ($prel[0] | obj) as $p
    | ($p.tag // "prev") as $ptag
    | dbmap($pdocs[0]) as $pdb | dbmap($cdocs[0]) as $cdb
    | ("local" | member($have)) as $local
    | def avail($n): if $n == "test-org" or $n == "staging" then $local
                     elif $n == "ops" then ("ops" | member($have))
                     elif $n == "member" then ("member" | member($have))
                     elif $n == "env" then false
                     else true end;
    # Each id here is one of its own. A case carried before already has a version
    # before its id: that one comes off, unless a case of that release has the
    # rest as its id. Then it stays on, and after that a number is added. All its
    # cases are named, also those that passed, so a new result renames nothing.
    def before: ($p.mode // "") == "gaps" or (.carried | type) == "object";
    def named($rest; $n): "\($ptag | gsub("[^A-Za-z0-9_.~@+-]"; "-")):\($rest)" as $id
      | if $n == 1 then $id[0:200] else "~\($n)" as $tail | $id[0:200 - ($tail | length)] + $tail end;
    (reduce ((.cases | map(select(before | not))) + (.cases | map(select(before))))[] as $c ({ids: {}, taken: {}};
        .taken as $taken
        | first((if ($c | before) then $c.id | sub("^[^:]+:"; "") | select(. != "") | named(.; 1) else empty end),
                (range(1; 100000) as $n | named($c.id; $n))
                | select($taken[.] | not)) as $id
        | .ids[$c.id] = $id | .taken[$id] = true)).ids as $ids
    | [ .cases[] | del(._file) | . as $k
      | ($pdb[$k.id] // {}) as $doc
      | (($doc.status // "") | if member(STATUSES) then . else "open" end) as $was
      | select($was == "open" or $was == "blocked" or $was == "fail")
      | ($k.checks | arr) as $checks
      | ($k + {
          id: $ids[$k.id],
          title: (if $was == "fail" then "Re-check \($ptag) fail: \($k.title)" else $k.title end),
          checks: [ $checks[] | if type == "object" and ((.needs == "test-org" or .needs == "staging") and $local)
                                then . + {how: "local", note: ((.note // "") + (if (.note // "") == "" then "" else "; " end) + "rerouted to the local stack (gaps)")}
                                else . end ],
          notes: ((($k.notes // "") | if . == "" then "" else . + " " end)
                  + "Carried from \($ptag) (\($was))" + (($doc | still) | if . == "" then "." else ": " + . end)),
          carried: {from: $ptag, status: $was, note: (($doc.note // "") | tostring | tail(600))} })
      | . + {_missing: [ .checks[] | select(type == "object") | .needs | select(avail(.) | not) ] | unique} ] as $carry
    | { status: "ok", from: $from, from_tag: $ptag, tag: $tag,
        cases: [ $carry[] | del(._missing) ],
        summary: {
          carried: ($carry | length),
          open: [ $carry[] | select(.carried.status == "open") | .id ],
          blocked: [ $carry[] | select(.carried.status == "blocked") | .id ],
          rerouted_local: ([ $carry[] | .checks[] | select(type == "object" and .how == "local" and (.note // "" | contains("rerouted to the local stack"))) ] | length),
          still_blocked: [ $carry[] | select((._missing | length) > 0) | {id, needs: ._missing} ],
          fails: [ $carry[] | select(.carried.status == "fail")
                   | (($cdb[.id] // {}).status // "") as $now
                   | {id, title, result: (if $now == "pass" then "fixed and verified"
                                          elif $now == "fail" then "still open"
                                          elif $now == "superseded" then "superseded"
                                          else "not checked" end)} ] } }
  ' "$WORK/prev-valid.json" > "$WORK/gaps.json" 2>&1 || die "gaps" "could not assemble the carry-over: $(cat "$WORK/gaps.json")"

  if [[ $REPORT -eq 0 ]]; then
    local out="$RUN_DIR/cases/carry-over.json"
    [[ -f "$out" ]] && cp "$out" "$WORK/carried.json" || echo '[]' > "$WORK/carried.json"
    jq -e 'type == "array" and all(.[]; type == "object")' "$WORK/carried.json" >/dev/null 2>&1 || die "gaps" "cases/carry-over.json is not a list of cases: fix it first"
    # The cases of another release stay. This one's are written over only when
    # asked: they may hold what was edited since, such as does.
    # shellcheck disable=SC2016
    jq --slurpfile old "$WORK/carried.json" '.from_tag as $t | [$old[0][] | select((.carried | type) != "object" or .carried.from != $t)] as $others
        | {cases: ($others + .cases), edited: (($old[0] - $others) as $mine | $mine != [] and $mine != .cases)}' "$WORK/gaps.json" > "$WORK/carry-new.json" \
      || die "gaps" "could not read cases/carry-over.json"
    if [[ $REFRESH -eq 0 && "$(jq '.edited' "$WORK/carry-new.json")" == "true" ]]; then
      die "gaps" "cases/carry-over.json holds other cases of $(jq -r '.from_tag' "$WORK/gaps.json") than this would write, and may hold your edits; pass --refresh to write them again"
    fi
    jq '.cases' "$WORK/carry-new.json" | write_atomic "$out" || die "gaps" "could not write cases/carry-over.json"
  fi
  jq -c --arg out "$RUN_DIR/cases/carry-over.json" --argjson written "$([[ $REPORT -eq 0 ]] && echo true || echo false)" \
    '{status, from, from_tag, tag, out: $out, written: $written} + .summary' "$WORK/gaps.json"
}

# ---------------------------------------------------------------------------
# Signed-in identities (CROW-1776). The saved state is a live session: it is
# written only by pw_harness.cjs, mode 600, and nothing here ever prints it.
cmd_sign_in() {
  local rel="$RUN_DIR/release.json" iurl url fields want want_org admin_email state line rc me errs msg
  [[ "$IDENTITY" =~ ^(admin|member)$ ]] || die "parse_args" "--identity must be admin or member"
  [[ -f "$rel" ]] || die "sign-in" "no release.json in $RUN_DIR (release.sh facts writes it)"
  jq -e 'type == "object"' "$rel" >/dev/null 2>&1 || die "sign-in" "release.json is not a JSON object"
  iurl=$(jq -r '.sign_in.identity_url // "" | strings' "$rel")
  url="${SIGN_URL:-$(jq -r '.sign_in.url // "" | strings' "$rel")}"
  [[ "$iurl" =~ ^https?:// ]] || die "sign-in" "release.json has no sign_in.identity_url: copy the profile's sign_in block into release.json"
  [[ "$url" =~ ^https?:// ]] || die "sign-in" "no sign-in URL: set sign_in.url in release.json or pass --url"
  fields=$(jq -c '.sign_in.fields // {email: "email"} | if type == "object" and (.email | type) == "string" then . else empty end' "$rel")
  [[ -n "$fields" ]] || die "sign-in" "release.json sign_in.fields must be an object naming an email path"
  want="${EMAIL:-$(jq -r --arg i "$IDENTITY" '.identities[$i].email // "" | strings' "$rel")}"
  [[ -n "$want" ]] || die "sign-in" "no expected email for $IDENTITY: pass --email with the account the operator signs in as"
  if [[ "$IDENTITY" == "member" ]]; then
    admin_email=$(jq -r '.identities.admin.email // "" | strings' "$rel")
    [[ -z "$admin_email" || "$(tr '[:upper:]' '[:lower:]' <<<"$admin_email")" != "$(tr '[:upper:]' '[:lower:]' <<<"$want")" ]] \
      || die "sign-in" "the member must be a different account from the admin ($admin_email)"
  fi
  want_org=$(jq -r --arg i "$IDENTITY" '.identities[$i].org_id // "" | strings' "$rel")
  if [[ -n "$WAIT" && ! "$WAIT" =~ ^[1-9][0-9]*$ ]]; then die "parse_args" "--wait must be a number of seconds"; fi
  command -v "$NODE_BIN" >/dev/null 2>&1 || die "sign-in" "node is required (Playwright runs under it; the profile says which version)"
  [[ -n "${PLAYWRIGHT_PATH:-}" ]] || die "sign-in" "set PLAYWRIGHT_PATH to the product repo's playwright package (see the product profile)"

  state="$RUN_DIR/state/auth/$IDENTITY.json"
  work_dir
  # stderr goes to a file, never to the output: Playwright's own messages stay out of the transcript.
  "$NODE_BIN" "$SCRIPT_DIR/scripts/pw_harness.cjs" sign-in --state "$state" --url "$url" \
    --identity-url "$iurl" --fields "$fields" --wait "${WAIT:-600}" > "$WORK/sign-in.out" 2> "$WORK/sign-in.err"
  rc=$?
  line=$(tail -n 1 "$WORK/sign-in.out")
  if [[ $rc -ne 0 ]] || ! jq -e '.status == "ok" and (.me | type) == "object"' <<<"$line" >/dev/null 2>&1; then
    msg=$(jq -r '.message // empty' <<<"$line" 2>/dev/null || true)
    die "sign-in" "${msg:-the sign-in helper failed (exit $rc)}"
  fi
  me=$(jq -c '.me | with_entries(select(.key | test("^(email|role|org|org_id|user_id|expires_at)$")))' <<<"$line")

  errs=$(jq -cn --argjson me "$me" --arg want "$want" --arg org "$want_org" --arg id "$IDENTITY" '
    [ (if ($me.email // "" | ascii_downcase) != ($want | ascii_downcase)
       then "the \($id) window signed in as \($me.email // "nobody"), not \($want): sign in again with the right account" else empty end),
      (if $org != "" and ($me.org_id // "") != "" and $me.org_id != $org
       then "\($me.email) is in org \($me.org_id), not the recorded \($org)" else empty end) ]')
  if [[ "$errs" != "[]" ]]; then
    rm -f "$state"
    jq -cn --argjson e "$errs" --arg id "$IDENTITY" '{status: "error", step: "sign-in", identity: $id, errors: $e, state: "deleted"}'
    exit 1
  fi

  jq --arg i "$IDENTITY" --argjson me "$me" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg st "state/auth/$IDENTITY.json" '
    .identities = ((.identities // {}) | if type == "object" then . else {} end)
    | .identities[$i] = (((.identities[$i] // {}) | if type == "object" then . else {} end) + $me
        + {via: "playwright", state: $st, checked_at: $at})' "$rel" > "$WORK/release.json" \
    || die "sign-in" "could not update release.json"
  write_atomic "$rel" < "$WORK/release.json" || die "sign-in" "could not write release.json"
  jq -cn --arg id "$IDENTITY" --argjson me "$me" --arg st "$state" \
    '{status: "ok", identity: $id, me: $me, state: $st, mode: "600", note: "the state is a live session: never print it, paste it or copy it"}'
}

cmd_sign_out() {
  local dir="$RUN_DIR/state/auth" rel="$RUN_DIR/release.json" names
  names=$(find "$dir" -maxdepth 1 -type f -name '*.json' 2>/dev/null | sed 's|.*/||; s|\.json$||' | LC_ALL=C sort | jq -Rsc 'split("\n") | map(select(length > 0))')
  rm -rf "$dir" || die "sign-out" "could not delete $dir"
  if [[ -f "$rel" ]] && jq -e '(.identities | type) == "object"' "$rel" >/dev/null 2>&1; then
    work_dir
    jq --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      .identities |= with_entries(if (.value | type) == "object" and (.value.state // "") != ""
                                  then .value |= (del(.state) + {signed_out_at: $at}) else . end)' "$rel" > "$WORK/release.json" \
      || die "sign-out" "could not update release.json"
    write_atomic "$rel" < "$WORK/release.json" || die "sign-out" "could not write release.json"
  fi
  jq -cn --argjson n "${names:-[]}" --arg d "$dir" '{status: "ok", removed: $n, dir: $d, left: false}'
}

cmd_loopback_probe() {
  local nonce url probe_dir out rc
  [[ "$WHO" =~ ^[a-z0-9-]{1,40}$ ]] || die "parse_args" "--who must be a short label (chrome, operator, ...)"
  if [[ -z "$PORT" ]]; then PORT=$(( 40000 + RANDOM % 9000 )); fi
  if [[ ! "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1024 || PORT > 65535 )); then die "parse_args" "--port must be 1024-65535"; fi
  if [[ -n "$WAIT" && ! "$WAIT" =~ ^[1-9][0-9]*$ ]]; then die "parse_args" "--wait must be a number of seconds"; fi
  [[ -z "$WINDOWS" || "$WINDOWS" =~ ^[a-z0-9-]{1,40}(,[a-z0-9-]{1,40})*$ ]] || die "parse_args" "--windows must be a comma list of short labels (admin,member)"
  command -v "$NODE_BIN" >/dev/null 2>&1 || die "loopback-probe" "node is required"
  nonce=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  [[ "$nonce" =~ ^[0-9a-f]{16}$ ]] || die "loopback-probe" "could not make a nonce"
  url="http://127.0.0.1:$PORT/rt-probe/$nonce"
  probe_dir="$RUN_DIR/loopback"
  mkdir -p "$probe_dir" || die "loopback-probe" "cannot create $probe_dir"
  jq -n --arg url "$url" --arg who "$WHO" --arg w "$WINDOWS" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson wait "${WAIT:-300}" \
    '($w | split(",") | map(select(length > 0))) as $ws
     | {url: $url, who: $who, started_at: $at, wait: $wait}
     + (if ($ws | length) > 0
        then {urls: ($ws | map({key: ., value: "\($url)/\(.)"}) | from_entries),
              note: "open each window'"'"'s URL in that window; the probe waits for all of them"}
        else {note: "open this URL in the browser under test"} end)' \
    | write_atomic "$probe_dir/probe.json" || die "loopback-probe" "could not write probe.json"
  out="$probe_dir/$WHO.json"
  "$NODE_BIN" "$SCRIPT_DIR/scripts/pw_harness.cjs" loopback-probe --port "$PORT" --path "/rt-probe/$nonce" \
    --windows "$WINDOWS" --wait "${WAIT:-300}" --out "$out" > "$probe_dir/.last" 2>/dev/null
  rc=$?
  if [[ $rc -eq 2 ]] || ! jq -e '.status == "ok"' "$probe_dir/.last" >/dev/null 2>&1; then
    die "loopback-probe" "$(jq -r '.message // "the probe helper failed"' "$probe_dir/.last" 2>/dev/null || echo "the probe helper failed")"
  fi
  jq -c --arg url "$url" --arg who "$WHO" '{status, who: $who, url: $url, reached, windows, hits, at, waited}
    + {route: (if .reached then "every window reached this machine: loopback sign-ins may be approved in them"
               else "not reached by \([.windows | to_entries[] | select(.value | not) | .key] | join(", ")): those windows are not on this machine (or never opened their URL); approve loopback sign-ins in headed Playwright here, in a window that reached it, or in the operator'"'"'s own browser on this machine" end)}
    | with_entries(select(.value != null))' "$probe_dir/.last"
  [[ $rc -eq 0 ]]
}

# ---------------------------------------------------------------------------
# Ops checks (CROW-1777): a `how: ops` check carries a query in the profile's
# ops tool, a baseline window before the deploy, a trend and a when. The
# baseline is counted while the cases are written (ops-baseline), and each
# check runs once it is due (ops-run): in the test run, or in the session that
# Crow starts on its day (crow#2021).
#
# The runner is the profile's (release.json ops.runner: a command, string or
# argv list, run from {devRoot}; --runner overrides it). It is called as
#   RUNNER --start ISO --end ISO --query-file F [--log-group G]...
# and prints one JSON object: {"status":"ok","count":N} and exit 0, or exit 3
# with {"status":"access","message":…} when its sign-in has expired. Anything
# else is a failed query. It must never print a secret or a log line.

# shellcheck disable=SC2016
OPS="$COMMON"'
def r1: (. * 10 + 0.5 | floor) / 10;
# Matches a day. A window shorter than a day counts as one day: scaling a
# sub-day sample up would turn 1 match in the first hour into "24 a day".
def per_day($n; $secs): ($n / ([$secs / 86400, 1] | max)) | r1;
def ops_checks($dep):
  [ .cases[] | .id as $id | .title as $t | (.checks | arr)[]
    | select(type == "object" and .how == "ops")
    | {case: $id, title: $t, key: okey($id; .expect), expect, query, log_groups: (.log_groups // []),
       when, trend, limit: (.limit // null), days: ((.baseline // "7d") | days_of), due: due_at($dep)} ];
'

# Loads and validates the cases, and requires deploy_at.
# → $WORK/valid.json, $WORK/release.json; DEPLOY_AT set.
ops_load() { # ops_load <step>
  load_input
  validate_cases > "$WORK/verrors.json" || { cat "$WORK/verrors.json"; exit 1; }
  DEPLOY_AT=$(jq -r '(.deploy_at // "") | if type == "string" then . else "" end' "$WORK/release.json" 2>/dev/null)
  [[ "$DEPLOY_AT" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || die "$1" "release.json needs deploy_at, when prod started serving the tag, as YYYY-MM-DDTHH:MM:SSZ: release.sh facts writes it once Crow sees the release live"
}

# A run folder of the crow-release-test skill saved paths into that skill, such
# as its profile's runner. Crow has removed those files, and they are here under
# the same names (crow#2020). A file that is still there is the operator's own.
moved_path() { # moved_path <word of the runner>
  local word="$1" old new
  if [[ "$word" =~ ([^[:space:]=\'\"]*skills/crow-release-test/)([^[:space:]\'\"]+) ]]; then
    old="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"; new="$SCRIPT_DIR/${BASH_REMATCH[2]}"
    if [[ ! -e "$old" && -e "$new" ]]; then word="${word%%"$old"*}$new${word#*"$old"}"; fi
  fi
  printf '%s' "$word"
}

# The runner as an argv array (RUNNER_ARGV).
RUNNER_ARGV=()
ops_runner() { # ops_runner <step>
  RUNNER_ARGV=()
  if [[ -n "$RUNNER" ]]; then
    RUNNER_ARGV=("$RUNNER")
  else
    local kind line
    kind=$(jq -r '(.ops.runner // null) | type' "$WORK/release.json" 2>/dev/null)
    case "$kind" in
      string) RUNNER_ARGV=("$(jq -r '.ops.runner' "$WORK/release.json")") ;;
      array)
        while IFS= read -r line; do RUNNER_ARGV+=("$line"); done \
          < <(jq -r '.ops.runner[] | tostring' "$WORK/release.json")
        ;;
    esac
  fi
  [[ ${#RUNNER_ARGV[@]} -gt 0 && -n "${RUNNER_ARGV[0]}" ]] \
    || die "$1" "no ops runner: set ops.runner in release.json from the profile's ops section, or pass --runner"
  local i
  for i in "${!RUNNER_ARGV[@]}"; do RUNNER_ARGV[i]=$(moved_path "${RUNNER_ARGV[i]}"); done
}

# Runs one query. Sets RQ_KIND (ok, access, error), RQ_COUNT and RQ_MSG.
run_query() { # run_query <query> <start> <end> <log groups json>
  local args=() lg out rc
  printf '%s' "$1" > "$WORK/query.txt"
  while IFS= read -r lg; do [[ -n "$lg" ]] && args+=(--log-group "$lg"); done < <(jq -r '.[]' <<<"$4")
  out=$("${RUNNER_ARGV[@]}" --start "$2" --end "$3" --query-file "$WORK/query.txt" "${args[@]+"${args[@]}"}" 2>"$WORK/runner.err")
  rc=$?
  RQ_COUNT=""; RQ_MSG=""
  if [[ $rc -eq 3 ]]; then
    RQ_KIND=access
    RQ_MSG=$(jq -r '.message // empty' <<<"$out" 2>/dev/null | head -c 300)
    [[ -n "$RQ_MSG" ]] || RQ_MSG="the ops sign-in has expired"
  elif [[ $rc -eq 0 ]] && RQ_COUNT=$(jq -er 'select(type == "object" and .status == "ok" and (.count | type) == "number") | .count' <<<"$out" 2>/dev/null); then
    RQ_KIND=ok
  else
    RQ_KIND=error; RQ_COUNT=""
    RQ_MSG=$( { jq -r '.message // empty' <<<"$out" 2>/dev/null; head -c 300 "$WORK/runner.err"; } | tr '\n' ' ' | head -c 300)
    [[ -n "$RQ_MSG" ]] || RQ_MSG="the runner exited $rc with no count"
  fi
}

# What the page's last dump says of each case, for a check that a person did or
# ended there. → $WORK/page.json: {case: {status, operator}}, {} with no dump.
ops_page() { # ops_page <step>
  [[ ! -f "$WORK/page.json" ]] || return 0
  if [[ ! -e "${DATA_DIR:-$RUN_DIR/dbdump/results}" ]]; then echo '{}' > "$WORK/page.json"; return 0; fi
  tally_json "$1"
  # shellcheck disable=SC2016
  jq -c '[.operator_set[].id] as $op | [.rows[] | .id as $id | {key: $id, value: {status, operator: ($op | index([$id]) != null)}}] | from_entries' \
    "$WORK/tally.json" > "$WORK/page.json" || die "$1" "could not read the results"
}

# What the card says, right now, of each case (references/testing.md, The card).
# An ops check reads production with nobody watching, days later, so it is asked
# here and not left to whoever starts it. A dry run: it tells Crow nothing.
# → $WORK/gate.json: {case: {why, ended}} for each case that may not run. ended:
# no approval on the card lets it run any more. Empty for a release Crow has no
# record of, but for what is skipped on its page: what was approved is in
# approvals.md then, in words.
# → $WORK/gate-later.json: {"case#expected": why} for each check that waited for
# a date and that this session may not run. Crow starts one session for it, so
# that no check is run twice, and an answer the operator gave stays.
ops_gate() { # ops_gate <step>
  local rec="$RUN_DIR/record.json" planned out rc
  ops_page "$1"
  echo '{}' > "$WORK/gate-later.json"; echo '{}' > "$WORK/crow-due.json"
  jq -c 'with_entries(select(.value.status == "skip" or .value.status == "superseded") | .value = {why: "it is skipped", ended: true})' "$WORK/page.json" > "$WORK/gate.json" \
    || die "$1" "could not read the results"
  [[ -f "$rec" ]] || return 0
  planned=$(jq -r 'if type != "object" then error("not an object") else .planned != false end' "$rec" 2>/dev/null) \
    || die "$1" "record.json can't be read, so it isn't known what is approved: run release.sh facts first"
  [[ "$planned" == "true" ]] || return 0
  out=$(bash "${BASH_SOURCE[0]}" card --dir "$RUN_DIR" ${DATA_DIR:+--data "$DATA_DIR"} --now "$NOW" --dry-run); rc=$?
  if [[ $rc -ne 0 ]]; then printf '%s\n' "$out"; exit "$rc"; fi
  printf '%s\n' "$out" > "$WORK/gate-card.json"
  # shellcheck disable=SC2016
  jq -c --slurpfile k "$WORK/gate-card.json" '$k[0] as $k
    | [ .cases[] | .id as $id
        | ([$k.waits[] | select(.cases | index([$id]) != null) | .name] | .[0]) as $line
        | (if $k.over != null then {why: "the release is \($k.over | gsub("_"; " "))", ended: true}
           elif ($k.skipped | index([$id])) != null then {why: "it is skipped", ended: true}
           elif $k.approvals == "off" then {why: "approvals are off here, so nothing runs against production", ended: false}
           elif ($k.may_run + $k.may_finish | index([$id])) != null then null
           elif $line != null then {why: "it waits for approval on the card: \($line)", ended: false}
           elif $k.not_live != null then {why: "the release is not known to be live (\($k.not_live | gsub("_"; " ")))", ended: false}
           else {why: "its approval is used up: tests.sh card --reopen \($id) asks for a new one", ended: true} end)
        | select(. != null) | {key: $id, value: .} ] | from_entries' "$WORK/valid.json" > "$WORK/gate.json" \
    || die "$1" "could not read what the card allows"
  # shellcheck disable=SC2016
  jq -c --slurpfile k "$WORK/gate-card.json" --arg me "${CROW_SESSION_ID:-}" "$COMMON"'
    $k[0].later as $there
    | if $there == null then {} else (reduce $there[] as $e ({}; .[$e.name] = $e)) as $by
    | [ .cases[] | .id as $id | (.checks | arr)[] | select(is_later) | okey($id; .expect) as $key | ($by[$key] // null) as $e
        | (if $e == null then "Crow does not have it yet: run tests.sh card. Crow starts a session for it when it is due"
           elif $e.moved_to != null then "it moved to \($e.moved_to)"
           elif $e.by != null then "\($e.by) said on the card how it went"
           elif $e.state == "person" then "a person does it: Crow asks the operator on the card"
           elif $e.session != null then (if ($e.session | ascii_downcase) == ($me | ascii_downcase) then null else "session \($e.session) has it" end)
           elif $e.state == "later" then "it is due \($e.due_at // "later") by Crow\u0027s clock"
           elif $e.state == "due" and $e.problem == null then "Crow is about to start a session for it"
           else null end) | select(. != null) | {key: $key, value: .} ] | from_entries end' "$WORK/valid.json" > "$WORK/gate-later.json" \
    && jq -c '[.later // [] | .[] | {key: .name, value: .due_at}] | from_entries' "$WORK/gate-card.json" > "$WORK/crow-due.json" \
    || die "$1" "could not read who has the later checks"
}

ops_signin() { jq -r '(.ops.signin // "") | if type == "string" and length > 0 then . else "the ops sign-in in the profile'"'"'s ops section" end' "$WORK/release.json"; }

cmd_ops_baseline() {
  ops_load ops-baseline
  ops_runner ops-baseline
  ops_gate ops-baseline
  local bl="$RUN_DIR/ops/baseline.json"
  if [[ -f "$bl" ]] && jq -e 'type == "object"' "$bl" >/dev/null 2>&1 && [[ $REFRESH -eq 0 ]]; then
    cp "$bl" "$WORK/bl.json"
  else
    echo '{}' > "$WORK/bl.json"
  fi
  # Every ops check, and whether its recorded baseline is still current.
  # shellcheck disable=SC2016
  jq -c --arg deploy "$DEPLOY_AT" --slurpfile bl "$WORK/bl.json" --slurpfile g "$WORK/gate.json" "$OPS"'
    ($deploy | fromdateiso8601) as $dep
    | ops_checks($dep)[] | . as $k
    | ({expect, query, log_groups, baseline: "\(.days)d"} | base_for($bl[0]; $k.case; $deploy)) as $b
    | . + {why: ($g[0][$k.case].why // null), current: ($b != null), from: ($dep - .days * 86400 | todate), to: $deploy}' \
    "$WORK/valid.json" > "$WORK/ops.jsonl" || die "ops-baseline" "could not list the ops checks"
  : > "$WORK/took.jsonl"; : > "$WORK/fails.jsonl"
  local line key access=""
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    key=$(jq -r '.key' <<<"$line")
    if [[ "$(jq -r '.current or .why != null' <<<"$line")" == "true" ]]; then continue; fi
    if [[ -n "$access" ]]; then
      jq -c --arg m "$access" '{key, kind: "access", message: $m}' <<<"$line" >> "$WORK/fails.jsonl"; continue
    fi
    run_query "$(jq -r '.query' <<<"$line")" "$(jq -r '.from' <<<"$line")" "$(jq -r '.to' <<<"$line")" "$(jq -c '.log_groups' <<<"$line")"
    case "$RQ_KIND" in
      ok)     jq -c --argjson n "$RQ_COUNT" --arg at "$NOW" --arg deploy "$DEPLOY_AT" "$OPS"'
                {key, case, expect, query, log_groups, days, deploy_at: $deploy, from, to, count: $n,
                 per_day: per_day($n; .days * 86400), trend, at: $at}' <<<"$line" >> "$WORK/took.jsonl" \
                || die "ops-baseline" "could not record the baseline of $key" ;;
      access) access="$RQ_MSG"
              jq -c --arg m "$RQ_MSG" '{key, kind: "access", message: $m}' <<<"$line" >> "$WORK/fails.jsonl" ;;
      *)      jq -c --arg m "$RQ_MSG" '{key, kind: "error", message: $m}' <<<"$line" >> "$WORK/fails.jsonl" ;;
    esac
  done < "$WORK/ops.jsonl"

  # shellcheck disable=SC2016
  jq -n --slurpfile old "$WORK/bl.json" --slurpfile took "$WORK/took.jsonl" --slurpfile all "$WORK/ops.jsonl" --arg deploy "$DEPLOY_AT" '
    ([$all[] | .key]) as $keys
    | {deploy_at: $deploy,
       checks: ((($old[0].checks // {}) | with_entries(select(.key | IN($keys[]))))
                + (reduce $took[] as $t ({}; .[$t.key] = ($t | del(.key, .trend)))))}' > "$WORK/bl-new.json" \
    || die "ops-baseline" "could not assemble the baselines"
  write_atomic "$bl" < "$WORK/bl-new.json" || die "ops-baseline" "could not write $bl"

  local signin
  signin=$(ops_signin)
  # shellcheck disable=SC2016
  jq -c --arg out "$bl" --arg signin "$signin" --slurpfile took "$WORK/took.jsonl" --slurpfile fails "$WORK/fails.jsonl" --slurpfile all "$WORK/ops.jsonl" '
    ([$all[] | {key: .key, value: .trend}] | from_entries) as $trend
    | [.checks | to_entries[] | select($trend[.key] == "drops" and .value.count == 0) | .key] as $zero
    | ([$fails[] | select(.kind == "access")]) as $acc
    | {status: (if ($fails | length) > 0 or ($zero | length) > 0 then "error" else "ok" end),
       step: "ops-baseline", out: $out, deploy_at,
       checks: ($all | length), ran: ($took | length), kept: ([$all[] | select(.current)] | length),
       not_allowed: [$all[] | select(.why != null and (.current | not)) | {key, how: "ops", why}],
       counts: [.checks | to_entries[] | select(.key | IN($all[].key)) | {key, count: .value.count, per_day: .value.per_day, days: .value.days}],
       zero_drops: $zero,
       access: (if ($acc | length) > 0 then {message: $acc[0].message, next: $signin, waiting: [$acc[].key]} else null end),
       errors: ([$fails[] | select(.kind == "error") | "\(.key): \(.message)"]
                + [$zero[] | "\(.): a drops check whose query matched nothing before the deploy (check-cases reports it): fix the query"])}' \
    "$WORK/bl-new.json" > "$WORK/bl-out.json" || die "ops-baseline" "could not summarize the baselines"
  cat "$WORK/bl-out.json"
  [[ "$(jq -r '.status' "$WORK/bl-out.json")" == "ok" ]] || exit 1
}

# Every check with a `when`, and where it stands at NOW.
ops_schedule() { # → $WORK/due.json
  local runs="$RUN_DIR/ops/runs.json"
  if [[ -f "$runs" ]] && jq -e 'type == "object"' "$runs" >/dev/null 2>&1; then cp "$runs" "$WORK/runs.json"; else echo '{}' > "$WORK/runs.json"; fi
  # What the result sources have covered: {"case#i": latest source date}. A
  # timed check that isn't an ops query is done once a source dated on or
  # after its due day covers it, so it is run once, as ops-run
  # does an ops check (ops/runs.json). An unreadable source covers nothing.
  # What a person does is done too once the page has its case's result, and any
  # check once the operator said on the card how it went.
  ops_page due
  local f
  : > "$WORK/covered.jsonl"
  jq -c '.answered // [] | if type == "array" then . else [] end' "$RUN_DIR/auto/later-card.json" > "$WORK/answered.json" 2>/dev/null || echo '[]' > "$WORK/answered.json"
  [[ -f "$WORK/crow-due.json" ]] || echo '{}' > "$WORK/crow-due.json"
  if [[ -d "$RUN_DIR/auto" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      # shellcheck disable=SC2016
      jq -c 'select(type == "object" and (.results | type) == "object" and (.date | type) == "string") | .date as $d
             | .results | to_entries[] | .key as $id | (.value | if type == "object" then (.covered // []) else [] end)[]
             | select(type == "number") | {key: "\($id)#\(.)", date: $d}' "$f" >> "$WORK/covered.jsonl" 2>/dev/null || true
    done < <(find "$RUN_DIR/auto" -maxdepth 1 -type f -name '*.json' | LC_ALL=C sort)
  fi
  # shellcheck disable=SC2016
  jq -c --arg deploy "$DEPLOY_AT" --arg now "$NOW" --slurpfile runs "$WORK/runs.json" --slurpfile cov "$WORK/covered.jsonl" --slurpfile page "$WORK/page.json" --slurpfile said "$WORK/answered.json" --slurpfile crow "$WORK/crow-due.json" "$OPS"'
    ($deploy | fromdateiso8601) as $dep | ($now | fromdateiso8601) as $n
    | ($runs[0].checks // {}) as $done
    | (reduce $cov[] as $c ({}; .[$c.key] = ([.[$c.key] // "", $c.date] | max))) as $covered
    | [ .cases[] | .id as $id | .title as $t | (.checks | arr)[] | select(type == "object" and ((.when // null) | when_ok))
        | okey($id; .expect) as $k | due_by($crow[0]; $k; $dep) as $at
        | {case: $id, title: $t, key: $k, expect, how, needs, when, due_at: ($at | todate),
           state: (if ($said[0] | index([$k])) != null then "done"
                   elif $at > $n then "later"
                   elif .how == "ops" then (if ($done[$k] // null) != null then "done" else "due" end)
                   elif ($covered[$k] // "") >= ($at | day_of) then "done"
                   elif by_person and ($page[0][$id] | .status == "pass" or (.status == "fail" and .operator)) then "done"
                   else "due" end)} ] as $all
    | { status: "ok", deploy_at: $deploy, now: $now,
        due: [$all[] | select(.state == "due")],
        later: ([$all[] | select(.state == "later")] | sort_by(.due_at)),
        done: [$all[] | select(.state == "done") | {key, when}],
        ops_left: [$all[] | select(.how == "ops" and .state != "done") | .key],
        next_at: ([$all[] | select(.state == "later") | .due_at] | min) }' \
    "$WORK/valid.json" > "$WORK/due.json" 2>&1 || die "due" "could not read the schedule: $(head -c 400 "$WORK/due.json")"
}

cmd_due() {
  ops_load due
  ops_schedule
  cat "$WORK/due.json"
}

cmd_ops_run() {
  ops_load ops-run
  ops_runner ops-run
  ops_gate ops-run
  ops_schedule
  local bl="$RUN_DIR/ops/baseline.json" runs="$RUN_DIR/ops/runs.json"
  if [[ -f "$bl" ]] && jq -e 'type == "object"' "$bl" >/dev/null 2>&1; then cp "$bl" "$WORK/bl.json"; else echo '{}' > "$WORK/bl.json"; fi
  # The ops checks to run now: due, and not run yet (or all due with --rerun).
  # shellcheck disable=SC2016
  jq -c --arg deploy "$DEPLOY_AT" --arg now "$NOW" --argjson rerun "$RERUN" --slurpfile runs "$WORK/runs.json" --slurpfile bl "$WORK/bl.json" --slurpfile said "$WORK/answered.json" --slurpfile crow "$WORK/crow-due.json" "$OPS"'
    ($deploy | fromdateiso8601) as $dep | ($now | fromdateiso8601) as $n
    | ($runs[0].checks // {}) as $done
    | ops_checks($dep)[]
    | select(.key as $k | $said[0] | index([$k]) == null)
    | (if ($crow[0][.key] | iso_ok) then .due = ($crow[0][.key] | fromdateiso8601) else . end)
    | select(.due != null and .due <= $n and ($rerun == 1 or ($done[.key] // null) == null))
    | . as $k
    | ({expect, query, log_groups, baseline: "\(.days)d"} | base_for($bl[0]; $k.case; $deploy)) as $b
    | . + {base: $b, from: $deploy, to: $now, secs: ($n - $dep)}' \
    "$WORK/valid.json" > "$WORK/due-ops.jsonl" || die "ops-run" "could not list the due ops checks"
  # Only those whose case the card lets run, and that no other session has. The
  # rest are named, never queried.
  # shellcheck disable=SC2016
  jq -c --slurpfile g "$WORK/gate.json" --slurpfile l "$WORK/gate-later.json" 'select($g[0][.case] == null and $l[0][.key] == null)' "$WORK/due-ops.jsonl" > "$WORK/run.jsonl" \
    && jq -c -n --slurpfile g "$WORK/gate.json" --slurpfile l "$WORK/gate-later.json" --slurpfile ops "$WORK/due-ops.jsonl" --slurpfile d "$WORK/due.json" '
      [($ops[] | {case, key, how: "ops"}), ($d[0].due[] | select(.how != "ops") | {case, key, how})
       | {key, how, why: ($g[0][.case].why // $l[0][.key])} | select(.why != null)]' > "$WORK/not-allowed.json" \
    || die "ops-run" "could not tell which checks may run"

  : > "$WORK/ran.jsonl"; : > "$WORK/fails.jsonl"
  local line access=""
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ -n "$access" ]]; then
      jq -c --arg m "$access" '{key, case, expect, kind: "access", message: $m}' <<<"$line" >> "$WORK/fails.jsonl"; continue
    fi
    # drops, rises and steady compare with the baseline: without one, take it first.
    if [[ "$(jq -r '.base == null and .trend != "present"' <<<"$line")" == "true" ]]; then
      jq -c '{key, case, expect, kind: "baseline", message: "no current baseline for this query: run ops-baseline, then ops-run again"}' \
        <<<"$line" >> "$WORK/fails.jsonl"; continue
    fi
    run_query "$(jq -r '.query' <<<"$line")" "$DEPLOY_AT" "$NOW" "$(jq -c '.log_groups' <<<"$line")"
    case "$RQ_KIND" in
      ok)
        # shellcheck disable=SC2016
        jq -c --argjson c "$RQ_COUNT" --arg now "$NOW" "$OPS"'
          per_day($c; .secs) as $pd
          | (.base // {}) as $b | ($b.per_day // 0) as $bpd
          | (.limit // (if .trend == "present" then 1 else 0 end)) as $lim
          | (if .trend == "drops" then $pd <= $lim
             elif .trend == "rises" then $pd > $bpd and $c >= ([$lim, 1] | max)
             elif .trend == "present" then $c >= ([$lim, 1] | max)
             else (if $bpd == 0 then $c == 0 else ($pd >= $bpd / 2 and $pd <= $bpd * 2) end) end) as $ok
          | (if .trend == "drops" then "at most \($lim) a day"
             elif .trend == "rises" then "more than the baseline"
             elif .trend == "present" then "at least \([$lim, 1] | max)"
             else "within a factor of 2 of the baseline" end) as $want
          | {key, case, expect, when, trend, from, to, count: $c, per_day: $pd,
             base_count: ($b.count // null), base_per_day: ($b.per_day // null), base_days: ($b.days // null),
             verdict: (if $ok then "pass" else "fail" end), date: ($now | .[0:10]), at: $now,
             sentence: ("expected[\(.expect)] (\(.when), \(.trend)): \($c) matches from \(.from) to \(.to) (\($pd) a day)"
                        + (if $b.count != null then " against \($b.count) in the \($b.days) days before the deploy (\($b.per_day) a day)" else "" end)
                        + "; expected \($want): " + (if $ok then "pass." else "FAIL." end))}' \
          <<<"$line" >> "$WORK/ran.jsonl" || die "ops-run" "could not judge $(jq -r '.key' <<<"$line")" ;;
      access) access="$RQ_MSG"
              jq -c --arg m "$RQ_MSG" '{key, case, expect, kind: "access", message: $m}' <<<"$line" >> "$WORK/fails.jsonl" ;;
      *)      jq -c --arg m "$RQ_MSG" '{key, case, expect, kind: "error", message: $m}' <<<"$line" >> "$WORK/fails.jsonl" ;;
    esac
  done < "$WORK/run.jsonl"

  # Record the runs, then write the day's source from every run of the day.
  # shellcheck disable=SC2016
  jq -n --slurpfile old "$WORK/runs.json" --slurpfile ran "$WORK/ran.jsonl" '
    {checks: (($old[0].checks // {}) + (reduce $ran[] as $r ({}; .[$r.key] = ($r | del(.key)))))}' > "$WORK/runs-new.json" \
    || die "ops-run" "could not assemble the runs"
  write_atomic "$runs" < "$WORK/runs-new.json" || die "ops-run" "could not write $runs"

  local date="${NOW:0:10}" src signin
  src="$RUN_DIR/auto/ops-$date.json"
  signin=$(ops_signin)
  # shellcheck disable=SC2016
  jq -c --arg deploy "$DEPLOY_AT" --arg now "$NOW" --arg date "$date" --arg signin "$signin" \
    --slurpfile runs "$WORK/runs-new.json" --slurpfile fails "$WORK/fails.jsonl" --slurpfile said "$WORK/answered.json" "$OPS"'
    ($deploy | fromdateiso8601) as $dep | ($now | fromdateiso8601) as $n
    | ([.cases[] | {key: .id, value: (.checks | arr)}] | from_entries) as $checks
    | [($runs[0].checks // {}) | to_entries[] | .value + {key} | select(.date == $date)] as $today
    | ([$today[].case] + [$fails[].case] | unique) as $ids
    | {prefix: "Runs (\($date), ops):", date: $date,
       results: (reduce $ids[] as $id ({};
         ([$today[] | select(.case == $id)] | sort_by(.expect)) as $ran
         | [$fails[] | select(.case == $id)] as $f
         # The checks still to run: every check but the ops checks already
         # run (on any day) and those the operator answered on the card. The
         # case waits on time only when none of those can run now, as merge
         # decides; otherwise this source says nothing about the wait and merge
         # picks it from the other sources.
         | [$checks[$id][] | select(type == "object") | select(okey($id; .expect) as $k | ($runs[0].checks // {})[$k] == null and ($said[0] | index([$k])) == null)] as $left
         | ($left | timing($dep; $n)) as $tm
         | (if ($f | map(.kind == "access") | any) then {waiting_on: "access", next: $signin}
            elif ($f | length) > 0 then {waiting_on: "agent", next: "expected[\($f[0].expect)]: \($f[0].message)"}
            elif $tm.runnable == 0 and ($tm.later | length) > 0 then {waiting_on: "time", next: ($tm.later[0] | time_next)}
            else null end) as $w
         | .[$id] = ({verdict: (if ($ran | map(.verdict == "fail") | any) then "fail" elif ($ran | length) > 0 then "pass" else "open" end),
                      covered: [$ran[].expect], changed: false,
                      evidence: [$ran[].sentence]}
                     + ($w // (if ($ran | length) == 0 then {waiting_on: "agent", next: "run ops-run again"} else {} end)))))}' \
    "$WORK/valid.json" > "$WORK/src.json" || die "ops-run" "could not write the day's source"
  local wrote=false
  if [[ "$(jq '.results | length' "$WORK/src.json")" != "0" ]]; then
    jq '.' "$WORK/src.json" | write_atomic "$src" || die "ops-run" "could not write $src"
    wrote=true
  fi

  ops_schedule
  # shellcheck disable=SC2016
  jq -c --arg src "$src" --argjson wrote "$wrote" --arg signin "$signin" --slurpfile ran "$WORK/ran.jsonl" --slurpfile fails "$WORK/fails.jsonl" \
    --slurpfile no "$WORK/not-allowed.json" '
    ([$fails[] | select(.kind == "access")]) as $acc
    | {status: "ok", now, deploy_at, ran: ($ran | length),
       pass: [$ran[] | select(.verdict == "pass") | .key], fail: [$ran[] | select(.verdict == "fail") | {key, sentence}],
       access: (if ($acc | length) > 0 then {message: $acc[0].message, next: $signin, waiting: [$acc[].key]} else null end),
       needs_baseline: [$fails[] | select(.kind == "baseline") | .key],
       errors: [$fails[] | select(.kind == "error") | "\(.key): \(.message)"],
       source: (if $wrote then $src else null end),
       not_allowed: $no[0],
       due_other: [.due[] | select(.how != "ops" and (.key | IN($no[0][].key) | not)) | {key, how, needs, when}],
       later: [.later[] | {key, how, when, due_at}], ops_left: .ops_left, next_at}' "$WORK/due.json"
}

# An older version of this skill had a daily job run the later checks of a
# release, and deleted it here. Crow keeps their clock now, and removes such a
# job once ops/left.json says that nothing is left for it (crow#2021).
cmd_ops_left() {
  ops_load ops-left
  ops_gate ops-left
  ops_schedule
  # A check that has not run is left, whatever runs it: one that is later, and
  # one that is due and waits for approval, a sign-in or a person. One that no
  # approval lets run any more, or whose result the operator set, is not: it
  # would start a Manager every day for nothing. It is named, never called run.
  # shellcheck disable=SC2016
  jq --slurpfile g "$WORK/gate.json" --slurpfile page "$WORK/page.json" --arg now "$NOW" '.next_at as $next | [.later[], .due[] | $page[0][.case] as $p
      | ($g[0][.case] // (if .state != "due" or .how == "ops" then null
           elif $p.operator and ($p.status == "pass" or $p.status == "fail") then {why: "the operator set its case to \($p.status) on the page", ended: true}
           elif .how == "human" then {why: "a person does it, and the page has no result yet", ended: false}
           else null end)) as $no
      | {key, how, when, due_at, ended: ($no.ended == true)} + (if $no != null then {why: $no.why} else {} end)]
      | {status: "ok", at: $now, left: map(select(.ended | not) | del(.ended)), left_out: map(select(.ended) | {key, why}), next_at: $next}' "$WORK/due.json" > "$WORK/left.json" \
    || die "ops-left" "could not tell which checks are left"
  write_atomic "$RUN_DIR/ops/left.json" < "$WORK/left.json" || die "ops-left" "could not write $RUN_DIR/ops/left.json"
  jq -c '. + {note: (if (.left | length) > 0 then "checks are still to run: the daily job stays"
    elif (.left_out | length) > 0 then "what is in left_out ended without a run, and nothing else is left: Crow removes the daily job"
    else "every check has run: Crow removes the daily job" end)}' "$WORK/left.json"
}

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
  sources)     parse_args "$@"; cmd_sources ;;
  fixes)       parse_args "$@"; cmd_fixes ;;
  check-cases) parse_args "$@"; cmd_check_cases ;;
  page-data)   parse_args "$@"; cmd_page_data ;;
  card)        parse_args "$@"; cmd_card ;;
  merge)       parse_args "$@"; cmd_merge ;;
  tally)       parse_args "$@"; cmd_tally ;;
  mirror)      parse_args "$@"; cmd_mirror ;;
  gaps)        parse_args "$@"; cmd_gaps ;;
  sign-in)     parse_args "$@"; cmd_sign_in ;;
  sign-out)    parse_args "$@"; cmd_sign_out ;;
  loopback-probe) parse_args "$@"; cmd_loopback_probe ;;
  ops-baseline) parse_args "$@"; cmd_ops_baseline ;;
  due)         parse_args "$@"; cmd_due ;;
  ops-run)     parse_args "$@"; cmd_ops_run ;;
  ops-left)    parse_args "$@"; cmd_ops_left ;;
  --help|-h|"") usage ;;
  *) die "parse_args" "unknown subcommand: $sub (expected sources, fixes, check-cases, page-data, card, merge, tally, mirror, gaps, sign-in, sign-out, loopback-probe, ops-baseline, due, ops-run or ops-left)" ;;
esac
