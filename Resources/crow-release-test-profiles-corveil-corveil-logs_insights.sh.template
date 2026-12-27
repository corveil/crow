#!/usr/bin/env bash
# logs_insights.sh (CROW-1777): the Corveil profile's ops runner for
# /crow-release-test. It runs one CloudWatch Logs Insights query over a time
# window, waits for it, and prints only a count:
#
#   logs_insights.sh [--profile P] [--region R] [--timeout S]
#                    --start ISO --end ISO --query-file F --log-group G [--log-group G]...
#
#   {"status":"ok","count":N,"rows":R}       exit 0
#   {"status":"access","message":"…"}       exit 3: the sign-in has expired
#   {"status":"error","message":"…"}        exit 1 (the query failed) or 2 (usage)
#
# The count: a query with its own `stats … as n` gets n summed over its rows
# (so `stats count(*) as n by bin(1d)` works); any other query gets
# `| stats count(*) as n` appended. Rows are never printed, because a log line
# can hold a secret, and neither are credentials: the AWS CLI reads its own
# profile. Read-only: it calls only logs start-query, get-query-results and,
# when it gives up waiting, stop-query. release-test.sh ops-baseline and
# ops-run call it (release.json ops.runner); it needs the sandbox off, where
# the AWS profile is readable. AWS_BIN overrides the aws binary (the tests).

set -uo pipefail

AWS_BIN="${AWS_BIN:-aws}"
PROFILE="corveil-prod"
REGION="us-east-1"
TIMEOUT=300
START="" END="" QFILE=""
LOG_GROUPS=()

out() { # out <status> <message> <exit>
  jq -cn --arg s "$1" --arg m "$2" '{status: $s, message: $m}'
  exit "$3"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)    PROFILE="${2:-}"; shift 2 ;;
    --region)     REGION="${2:-}"; shift 2 ;;
    --timeout)    TIMEOUT="${2:-}"; shift 2 ;;
    --start)      START="${2:-}"; shift 2 ;;
    --end)        END="${2:-}"; shift 2 ;;
    --query-file) QFILE="${2:-}"; shift 2 ;;
    --log-group)  LOG_GROUPS+=("${2:-}"); shift 2 ;;
    *) out error "unknown argument: $1" 2 ;;
  esac
done

command -v jq >/dev/null 2>&1 || { echo '{"status":"error","message":"jq is required"}'; exit 2; }
command -v "$AWS_BIN" >/dev/null 2>&1 || out error "the aws CLI is required" 2
[[ ${#LOG_GROUPS[@]} -gt 0 ]] || out error "at least one --log-group is required (the profile's ops section names them)" 2
[[ -f "$QFILE" ]] || out error "--query-file is required: a file holding the Logs Insights query" 2
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] || out error "--timeout must be seconds" 2
iso='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
[[ "$START" =~ $iso && "$END" =~ $iso ]] || out error "--start and --end must be UTC times, YYYY-MM-DDTHH:MM:SSZ" 2
start_s=$(jq -rn --arg t "$START" '$t | fromdateiso8601')
end_s=$(jq -rn --arg t "$END" '$t | fromdateiso8601')
(( end_s > start_s )) || out error "--end must be after --start" 2

query=$(cat "$QFILE")
[[ -n "${query//[[:space:]]/}" ]] || out error "the query is empty" 2
if grep -qiE '(^|[|[:space:]])stats[[:space:]]' <<<"$query"; then
  grep -qE 'as[[:space:]]+n([[:space:],]|$)' <<<"$query" \
    || out error "a query with its own stats must name its count n (stats count(*) as n …)" 2
else
  query="$query | stats count(*) as n"
fi

ERR=$(mktemp "${TMPDIR:-/tmp}/logs-insights.XXXXXX") || out error "cannot create a temp file" 2
trap 'rm -f "$ERR"' EXIT

# An expired or missing sign-in is "access", never a failed query.
aws_call() { # aws_call <args…> → stdout; exits 3 on a sign-in problem, 1 on any other failure
  local o
  if o=$("$AWS_BIN" --profile "$PROFILE" --region "$REGION" --output json "$@" 2>"$ERR"); then
    printf '%s' "$o"; return 0
  fi
  if grep -qiE 'expired|sso session|sso login|Unable to locate credentials|InvalidClientTokenId|UnrecognizedClientException|could not be refreshed|Error loading SSO Token' "$ERR"; then
    out access "the $PROFILE sign-in has expired: wait for it with \`crow aws wait --profile $PROFILE\`, or run \`aws sso login --profile $PROFILE\` outside the sandbox, then run the check again" 3
  fi
  out error "aws logs $1 failed: $(tr '\n' ' ' < "$ERR" | head -c 300)" 1
}

args=()
for g in "${LOG_GROUPS[@]}"; do args+=(--log-group-names "$g"); done
# aws_call runs in a subshell: pass its JSON and exit code on when it fails.
started=$(aws_call logs start-query "${args[@]}" --start-time "$start_s" --end-time "$end_s" --query-string "$query")
rc=$?; [[ $rc -eq 0 ]] || { printf '%s\n' "$started"; exit "$rc"; }
qid=$(jq -r '.queryId // empty' <<<"$started" 2>/dev/null)
[[ -n "$qid" ]] || out error "start-query returned no queryId" 1

waited=0
while :; do
  res=$(aws_call logs get-query-results --query-id "$qid")
  rc=$?; [[ $rc -eq 0 ]] || { printf '%s\n' "$res"; exit "$rc"; }
  st=$(jq -r '.status // ""' <<<"$res" 2>/dev/null)
  case "$st" in
    Complete) break ;;
    Failed|Cancelled|Timeout|Unknown) out error "the query ended $st" 1 ;;
  esac
  if (( waited >= TIMEOUT )); then
    "$AWS_BIN" --profile "$PROFILE" --region "$REGION" logs stop-query --query-id "$qid" >/dev/null 2>&1 || true
    out error "the query was still running after ${TIMEOUT}s: it was stopped" 1
  fi
  sleep 2; waited=$((waited + 2))
done

# Only the n fields are read; nothing else from a row is printed.
jq -c '{status: "ok",
        count: ([(.results // [])[][] | select(.field == "n") | (.value | tonumber? // 0)] | add // 0),
        rows: ((.results // []) | length)}' <<<"$res" 2>/dev/null \
  || out error "could not read the query results" 1
