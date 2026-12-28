#!/usr/bin/env bash
# A stand-in for `crow release`, for release_test.sh and tests_test.sh. It keeps
# one release in $FAKE_CROW_DB ({release, changes, list}) and logs each call to
# $FAKE_CROW_DB.log. Like the real one it has no verb that tags or approves: a
# test approves by putting a test's title and exact words in .approved.
set -uo pipefail
db="$FAKE_CROW_DB"
printf '%s\n' "$(printf '%s|' "$@")" >> "$db.log"
[[ "${FAKE_CROW_DOWN:-}" != "1" ]] || { echo "Error: connection failed" >&2; exit 1; }
[[ "$1" == "release" ]] || { echo "Error: unexpected crow $1" >&2; exit 1; }
verb="$2"; shift 2
if [[ "$verb" == recipe ]]; then # recipe show --repo R --recipe-version N, from .recipes
  [[ "$1 $2 $4" == "show --repo --recipe-version" ]] || { echo "Error: unexpected recipe $*" >&2; exit 64; }
  jq -e --argjson v "$5" '.recipes // [] | map(select(.version == $v)) | first // empty' "$db" && exit 0
  echo "Error: the recipe of $3 has no version $5" >&2; exit 1
fi
save() { jq "$@" "$db" > "$db.tmp" && mv "$db.tmp" "$db"; }
name=""; result=""; note=""; does=""; effects='[]'; remove=0; reason=""; question=""; change=""; id=""; said_effects=0; since=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) name="$2"; shift 2 ;; --result) result="$2"; shift 2 ;; --note) note="$2"; shift 2 ;; --does) does="$2"; shift 2 ;;
    --effect) said_effects=1; [[ "$2" == none ]] || effects=$(jq -c --arg e "$2" '. + [$e]' <<<"$effects"); shift 2 ;;
    --remove) remove=1; shift ;; --reason) reason="$2"; shift 2 ;; --question) question="$2"; shift 2 ;;
    --change) change="$2"; shift 2 ;; --id) id="$2"; shift 2 ;; --since) since="$2"; shift 2 ;;
    --release|--repo|--kind|--commit) shift 2 ;;
    *) echo "Error: unknown option $1" >&2; exit 64 ;;
  esac
done
# The daemon trims every text, and refuses one that is blank. One it was not
# given can't be told from an empty one here, so only a blank one is refused.
trim() { # trim <variable>
  local LC_ALL=C v="${!1}"
  [[ -z "$v" || "$v" =~ ^[!-~](.*[!-~])?$ ]] && return
  v=$(jq -rn --arg v "$v" '$v | explode
    | def space: IN(9, 10, 11, 12, 13, 32, 133, 160, 5760, range(8192; 8204), 8232, 8233, 8239, 8287, 12288);
      until(length == 0 or (.[0] | space | not); .[1:]) | until(length == 0 or (.[-1] | space | not); .[:-1]) | implode')
  [[ -n "$v" ]] || { echo "Error: $1 is empty" >&2; exit 1; }
  printf -v "$1" '%s' "$v"
}
for text in name note does reason question; do trim "$text"; done
now="${FAKE_CROW_NOW:-2026-12-27T12:00:00Z}"
case "$verb" in
  show)
    # An approval covers a test's exact words, and one run of a test that changes something.
    jq '.approved as $ok | {release: (.release | .tests = [(.tests // [])[] | . as $t | .approval = (if .ran_under then .ran_under elif ($ok[.title] // null) == .does then "a1" else null end) | del(.ran_under)])}' "$db" ;;
  list) jq '{releases: .list, unreadable: []}' "$db" ;;
  changes) jq --arg s "$since" '.changes' "$db" ;;
  hold) save --arg r "$reason" --arg c "$change" --arg n "$now" '.release.holds += [{id: "h\((.release.holds | length) + 1)", change: (if $c == "" then null else $c end), reason: $r, at: $n, cleared: null}]' ;;
  ask) save --arg r "$question" --arg c "$change" --arg n "$now" '.release.questions += [{id: "q\((.release.questions | length) + 1)", change: (if $c == "" then null else $c end), question: $r, at: $n, cleared: null}]' ;;
  clear) save --arg i "$id" --arg t "$note" --arg n "$now" '(.release.holds[], .release.questions[]) |= (if .id == $i then .cleared = {at: $n, note: $t} else . end)' ;;
  note)
    if [[ $remove -eq 1 ]]; then save --arg n "$name" '.release.tests |= map(select(.title != $n))'
    else
      save --arg n "$name" --arg r "$result" --arg t "$note" --arg d "$does" --argjson e "$effects" --argjson se "$said_effects" '
        .approved as $ok
        | (if any(.release.tests[]; .title == $n) then . else .release.tests += [{title: $n}] end)
        | .release.tests |= map(if .title != $n then . else
            (if $d != "" then .does = $d else . end) | (if $se == 1 then .effects = $e else . end) | .note = (if $t == "" then null else $t end)
            | (if $r == "open" then del(.result, .ran_under, .unapproved)
               else (.result == null) as $first | .result = $r
                 | if $first then (if ($ok[.title] // null) == .does then .ran_under = "a1" elif $r == "skipped" then . else .unapproved = true end) else . end end) end)
        # One run uses up the approval of a test that changes something. Opening it does not.
        | if ($r == "passed" or $r == "failed") and any(.release.tests[]; .title == $n and ((.effects // []) | length) > 0 and .ran_under != null) then del(.approved[$n]) else . end'
    fi ;;
  *) echo "Error: crow release has no verb $verb" >&2; exit 64 ;;
esac
