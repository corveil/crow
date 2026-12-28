#!/usr/bin/env bash
# Unit tests for record.sh (#1713): which decided items are recorded in
# Corveil, for each surface's files (a triage's published/items.json, a
# brief's brief.json with its earlier actions, a release review's items.json
# with its notes, before and after it moves onto the decision-page contract);
# the Decision's name, external_id, properties and links; idempotency across
# re-reads (the `corveil` marker on the decision doc); re-recording a changed
# decision; retrying links whose target wasn't in the graph; and the skip
# write when the Corveil MCP server is missing. Then the crow-flags surface
# (#1810): trial-flag verdicts from `crow flag list`, their mark file
# (flags-mark), idempotency, changed verdicts, restarted trials and retries.
#
# record.sh only reads files, except flags-mark, which writes the mark file in
# this test's temp folder. Nothing touches Corveil or claude.ai.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RECORD_SH="$SCRIPT_DIR/record.sh"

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

T=$(mktemp -d "${TMPDIR:-/tmp}/record-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
NOW=2026-10-12T11:00:00Z

plan() { bash "$RECORD_SH" plan --now "$NOW" "$@"; }

# ─── triage: published/items.json ────────────────────────────────────────────
echo "triage"
TR="$T/triage/acme-ci-2026-10-12"
mkdir -p "$TR/published" "$TR/raw/decisions"
choices='[{"value":"go","label":"Kick off","hint":null},{"value":"later","label":"Later","hint":null},{"value":"drop","label":"Drop","hint":null}]'
cat > "$TR/published/items.json" <<EOF
{"contract":"decision-page/1","surface":"crow-triage","title":"CI Ticket Triage","run_id":"acme-ci-2026-10-12",
 "run_at":"2026-10-12T09:00:00Z","page_url":"https://claude.ai/artifact/Ex4mpleTr1age",
 "items":[
  {"id":"7","title":"Fix the stale \`latest\` tag","summary":null,"recommend":{"choice":null,"text":"Do","why":null},"risk":null,
   "choices":$choices,"evidence":[],"url":null,"group":"s1"},
  {"id":"8","title":"Drop the **branch** rule, see [the PR](https://github.com/acme/api/pull/51)","summary":null,
   "recommend":{"choice":"drop","text":"Drop","why":null},"risk":null,"choices":$choices,"evidence":[],
   "url":"https://github.com/acme/api/pull/51","group":"s1"},
  {"id":"9","title":"Unfiled","summary":null,"recommend":null,"risk":null,"choices":$choices,"evidence":[],"url":null,"group":"s1"},
  {"id":"10","title":"Undecided","summary":null,"recommend":null,"risk":null,"choices":$choices,"evidence":[],"url":null,"group":"s1"},
  {"id":"11","title":"Only a note","summary":null,"recommend":null,"risk":null,"choices":$choices,"evidence":[],"url":null,"group":"s1"},
  {"id":"12","title":"Bad status","summary":null,"recommend":null,"risk":null,"choices":$choices,"evidence":[],"url":null,"group":"s1"}
 ]}
EOF
echo '{"status":"go","note":"Also notify someone.","by":"u_1","at":"2026-10-12T10:41:07Z","ticket":"https://github.com/acme/api/issues/622"}' > "$TR/raw/decisions/7.json"
echo '{"status":"later","note":"","by":"u_2","at":"2026-10-12T10:42:00Z"}' > "$TR/raw/decisions/8.json"
echo '{"status":"go","note":"","by":"u_1","at":"2026-10-12T10:43:00Z"}' > "$TR/raw/decisions/9.json"
echo '{"status":null,"note":"","by":"u_1","at":"2026-10-12T10:44:00Z"}' > "$TR/raw/decisions/10.json"
echo '{"status":null,"note":"Why is this here?","by":"u_1","at":"2026-10-12T10:45:00Z"}' > "$TR/raw/decisions/11.json"
echo '{"status":"ship","note":"","by":"u_1","at":"2026-10-12T10:46:00Z"}' > "$TR/raw/decisions/12.json"
echo '{"status":"drop","by":"u_1","at":"2026-10-12T10:47:00Z"}' > "$TR/raw/decisions/old-item.json"
echo '[{"id":"u_1","name":"Dana Smith","guest":false},{"id":"u_3","guest":true}]' > "$T/profiles.json"

out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --profiles "$T/profiles.json" --corveil yes); rc=$?
check "triage plan exits 0" "0" "$rc"
check "status ok" "ok" "$(jq -r .status <<<"$out")"
check "surface from the envelope" "crow-triage" "$(jq -r .surface <<<"$out")"
check "page URL from the envelope" "https://claude.ai/artifact/Ex4mpleTr1age" "$(jq -r .page_url <<<"$out")"
check "Kick off with a ticket and Later are recorded, in page order" '["7","8"]' "$(jq -c '[.record[].doc_id]' <<<"$out")"
check "Kick off with no ticket waits" '[{"id":"9","status":"go","why":"Kick off with no ticket filed yet"}]' "$(jq -c .waiting <<<"$out")"
check "a note with no decision, an undecided item, a bad status and an orphan doc are not decisions" "3" "$(jq -r .counts.decided <<<"$out")"
check "a status outside the item's choices is reported" '[{"id":"12","field":"status","value":"ship"}]' "$(jq -c '[.invalid[] | {id, field, value}]' <<<"$out")"
r7=$(jq -c '.record[] | select(.doc_id == "7")' <<<"$out")
check "Decision entity type" "Decision" "$(jq -r .create.entity_type <<<"$r7")"
check "name: choice, plain title, run and item" "Kick off: Fix the stale latest tag (acme-ci-2026-10-12 · 7)" "$(jq -r .create.name <<<"$r7")"
check "external_id: the page and the doc id" "crow:decision:Ex4mpleTr1age:7" "$(jq -r .create.external_id <<<"$r7")"
check "properties: choice, note, who, when, ticket" \
  '{"choice":"go","choice_label":"Kick off","note":"Also notify someone.","decided_by":"Dana Smith","decided_by_id":"u_1","decided_at":"2026-10-12T10:41:07Z","ticket_url":"https://github.com/acme/api/issues/622","page_url":"https://claude.ai/artifact/Ex4mpleTr1age","decision_page":"CI Ticket Triage","surface":"crow-triage","run_id":"acme-ci-2026-10-12","item_id":"7"}' \
  "$(jq -c '.create.properties | {choice, choice_label, note, decided_by, decided_by_id, decided_at, ticket_url, page_url, decision_page, surface, run_id, item_id}' <<<"$r7")"
check "description reads as one record" \
  'Kick off: "Fix the stale latest tag", decided on the decision page "CI Ticket Triage" (crow-triage, acme-ci-2026-10-12) by Dana Smith. Note: "Also notify someone." Ticket: https://github.com/acme/api/issues/622' \
  "$(jq -r .create.properties.description <<<"$r7")"
check "a recommendation that names no choice records none, sent empty" '""' "$(jq -c '.create.properties.against_recommendation' <<<"$r7")"
check "no null properties are sent" "0" "$(jq '[.create.properties[] | select(. == null)] | length' <<<"$r7")"
contains "reason is a sentence grounded in the page" "$(jq -r .create.reason <<<"$r7")" 'decision page "CI Ticket Triage" for item 7'
check "the ticket is PRODUCED and the decider DECIDED_ON it" \
  '[{"link_type":"PRODUCED","target_entity_type":"Issue","target_name":"acme/api#622","retry":true},{"link_type":"DECIDED_ON","source_entity_type":"Person","source_name":"Dana Smith","retry":false}]' \
  "$(jq -c '[.links[] | del(.key, .source, .target) | with_entries(select(.value != null))]' <<<"$r7")"
check "the plan hands out no entity id to write to" "null" "$(jq -c '.entity_id' <<<"$r7")"
check "mark: a pinned update of corveil only" \
  '{"op":"update","collection":"decisions","doc_id":"7","data":{"corveil":{"id":null,"of":"2026-10-12T10:41:07Z","at":"2026-10-12T11:00:00Z","since":"2026-10-12T11:00:00Z","pending":[],"acted":{"choice":"go","ticket":"https://github.com/acme/api/issues/622","result":null}}},"if_version":null}' \
  "$(jq -c .mark <<<"$r7")"
r8=$(jq -c '.record[] | select(.doc_id == "8")' <<<"$out")
check "markup is stripped from the name" "Later: Drop the branch rule, see the PR (acme-ci-2026-10-12 · 8)" "$(jq -r .create.name <<<"$r8")"
check "against the recommendation" "true" "$(jq -r .create.properties.against_recommendation <<<"$r8")"
check "a decider with no profile name is kept as their id, with no Person link" "u_2" "$(jq -r .create.properties.decided_by <<<"$r8")"
check "the item's PR is REFERENCES" '["REFERENCES PullRequest acme/api#51"]' "$(jq -c '[.links[].key]' <<<"$r8")"
check "a decision's empty fields are sent as empty, so a merge clears them" '{"note":"","ticket_url":"","result":""}' \
  "$(jq -c '.create.properties | {note, ticket_url, result}' <<<"$r8")"
check "an item field with no value is still left out" "false" "$(jq -c '.create.properties | has("item_url")' <<<"$r7")"
check "a record prunes the edges an earlier version may have left" '[{"link_type":"PRODUCED","decision_end":"source"},{"link_type":"DECIDED_ON","decision_end":"target"}]' \
  "$(jq -c .prune <<<"$r7")"

# The same read again: the external_id never changes.
again=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --profiles "$T/profiles.json" --corveil yes)
check "the same doc always gets the same external_id" "$(jq -c '[.record[].create.external_id]' <<<"$out")" "$(jq -c '[.record[].create.external_id]' <<<"$again")"

# ─── idempotency: the corveil marker ─────────────────────────────────────────
echo "markers"
echo '{"status":"go","note":"Also notify someone.","by":"u_1","at":"2026-10-12T10:41:07Z","ticket":"https://github.com/acme/api/issues/622","corveil":{"id":"e-7","of":"2026-10-12T10:41:07Z","at":"2026-10-12T11:00:00Z","pending":[]}}' > "$TR/raw/decisions/7.json"
echo '{"status":"drop","note":"","by":"u_2","at":"2026-10-12T12:00:00Z","corveil":{"id":"e-8","of":"2026-10-12T10:42:00Z","at":"2026-10-12T11:00:00Z","pending":[]}}' > "$TR/raw/decisions/8.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes --now 2026-10-12T13:00:00Z)
check "a recorded decision is not recorded twice" '[{"id":"7"}]' "$(jq -c .up_to_date <<<"$out")"
check "a decision changed since it was recorded is recorded again" '[{"doc_id":"8","why":"changed"}]' \
  "$(jq -c '[.record[] | {doc_id, why}]' <<<"$out")"
check "the changed decision's new choice is in the name" "Drop: Drop the branch rule, see the PR (acme-ci-2026-10-12 · 8)" "$(jq -r '.record[0].create.name' <<<"$out")"
check "the mark takes the new of, and its id is left for Corveil's answer" '{"id":null,"of":"2026-10-12T12:00:00Z","at":"2026-10-12T13:00:00Z","since":"2026-10-12T13:00:00Z","pending":[],"acted":{"choice":"drop","ticket":null,"result":null}}' "$(jq -c '.record[0].mark.data.corveil' <<<"$out")"
# PR #1728 review: a Kick off recorded with a note and a ticket, then changed
# to Drop with no note. The page writes the change with `update`, which merges,
# so the doc still carries Claude's ticket. The Decision must not keep the old
# note, and must not pair Drop with the Kick off's ticket.
echo '{"status":"drop","note":"","by":"u_1","at":"2026-10-12T12:30:00Z","ticket":"https://github.com/acme/api/issues/622","corveil":{"id":"e-7","of":"2026-10-12T10:41:07Z","at":"2026-10-12T11:00:00Z","since":"2026-10-12T11:00:00Z","pending":[],"acted":{"choice":"go","ticket":"https://github.com/acme/api/issues/622","result":null}}}' > "$TR/raw/decisions/7.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --profiles "$T/profiles.json" --corveil yes --now 2026-10-12T13:00:00Z)
r7=$(jq -c '.record[] | select(.doc_id == "7")' <<<"$out")
check "Kick off changed to Drop is recorded again" "changed" "$(jq -r .why <<<"$r7")"
check "the change clears the old note, ticket and result" '{"choice":"drop","note":"","ticket_url":"","result":""}' \
  "$(jq -c '.create.properties | {choice, note, ticket_url, result}' <<<"$r7")"
check "the change links no ticket, and prunes the old PRODUCED edge" '[[],["PRODUCED","DECIDED_ON"]]' \
  "$(jq -c '[[.links[] | select(.link_type == "PRODUCED")], [.prune[].link_type]]' <<<"$r7")"
contains "the description names no ticket" "$(jq -r .create.properties.description <<<"$r7")" 'decided on the decision page'
check "nor does it end with the old ticket" "0" "$(jq -r '.create.properties.description' <<<"$r7" | grep -c 'Ticket:')"

echo '{"status":"go","note":"","by":"u_1","at":"2026-10-12T10:41:07Z","ticket":"https://github.com/acme/api/issues/622","corveil":{"id":"e-7","of":"2026-10-12T10:41:07Z","at":"2026-10-12T11:00:00Z","pending":["PRODUCED Issue acme/api#622"]}}' > "$TR/raw/decisions/7.json"
rm "$TR/raw/decisions/8.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --profiles "$T/profiles.json" --corveil yes --now 2026-10-13T11:00:00Z)
check "a link whose target wasn't in the graph is retried" '[{"doc_id":"7","why":"pending"}]' "$(jq -c '[.record[] | {doc_id, why}]' <<<"$out")"
check "only the pending link is retried" '["PRODUCED Issue acme/api#622"]' "$(jq -c '[.record[0].links[].key]' <<<"$out")"
check "a pending retry re-sends the recorded version, so it prunes nothing" '[]' "$(jq -c '.record[0].prune' <<<"$out")"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes --now 2026-10-20T11:00:00Z)
check "after 7 days a pending link is left alone" '0' "$(jq -r .counts.to_record <<<"$out")"

# A retry carries `since` over, so its own mark never restarts the 7 days.
echo '{"status":"go","note":"","by":"u_1","at":"2026-10-06T10:41:07Z","ticket":"https://github.com/acme/api/issues/622","corveil":{"id":"e-7","of":"2026-10-06T10:41:07Z","at":"2026-10-06T11:00:00Z","pending":["PRODUCED Issue acme/api#622"]}}' > "$TR/raw/decisions/7.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes --now 2026-10-12T11:00:00Z)
check "a retry inside the 7 days is planned" '["pending"]' "$(jq -c '[.record[].why]' <<<"$out")"
check "a retry keeps the first record's time as since" "2026-10-06T11:00:00Z" "$(jq -r '.record[0].mark.data.corveil.since' <<<"$out")"
retry_mark=$(jq -c '.record[0].mark.data.corveil | .id = "e-7" | .pending = ["PRODUCED Issue acme/api#622"]' <<<"$out")
jq -c --argjson m "$retry_mark" '.corveil = $m' "$TR/raw/decisions/7.json" > "$T/7.json" && mv "$T/7.json" "$TR/raw/decisions/7.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes --now 2026-10-12T12:00:00Z)
check "fed back, the retry's own mark still retries inside the 7 days" '["pending"]' "$(jq -c '[.record[].why]' <<<"$out")"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes --now 2026-10-13T12:00:00Z)
check "fed back, the retry's own mark stops 7 days after the first record" '0' "$(jq -r .counts.to_record <<<"$out")"
echo '{"status":"go","note":"","by":"u_1","at":"2026-10-06T10:41:07Z","ticket":"https://github.com/acme/api/issues/622","corveil":{"id":"e-7","of":"2026-10-06T10:41:07Z","at":"2026-10-06T11:00:00Z","since":"2027-01-01T00:00:00Z","pending":["PRODUCED Issue acme/api#622"]}}' > "$TR/raw/decisions/7.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes --now 2026-10-12T11:00:00Z)
check "a since in the future does not keep a retry going" '0' "$(jq -r .counts.to_record <<<"$out")"

# Viewers can write `corveil` too (PR #1728 review): an id on the marker is
# never handed out as a write target, and forged pending keys pick only from
# the item's own links.
echo '{"status":"drop","note":"","by":"u_2","at":"2026-10-12T10:50:00Z","corveil":{"id":"VICTIM-PERSON-UUID","of":"2026-10-12T10:00:00Z","at":"2026-10-12T10:00:00Z","pending":[]}}' > "$TR/raw/decisions/8.json"
rm "$TR/raw/decisions/7.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes)
check "a forged marker still records only the item's own Decision" '[{"doc_id":"8","why":"changed","external_id":"crow:decision:Ex4mpleTr1age:8"}]' \
  "$(jq -c '[.record[] | {doc_id, why, external_id: .create.external_id}]' <<<"$out")"
check "a forged marker id is nowhere in the plan" "0" "$(grep -c VICTIM <<<"$out")"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil no)
check "nor in the skip marks" "0" "$(grep -c VICTIM <<<"$out")"
echo '{"status":"drop","note":"","by":"u_2","at":"2026-10-12T10:50:00Z","corveil":{"id":"VICTIM-PERSON-UUID","of":"2026-10-12T10:50:00Z","at":"2026-10-12T10:55:00Z","pending":["PRODUCED Issue evil/repo#1","DECIDED_ON Person Someone Else"]}}' > "$TR/raw/decisions/8.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes)
check "forged pending keys name none of the item's links: nothing is linked" '[]' "$(jq -c '[.record[].links[]]' <<<"$out")"
check "and the forged id is still nowhere in the plan" "0" "$(grep -c VICTIM <<<"$out")"

# ─── no Corveil MCP server ───────────────────────────────────────────────────
echo "no Corveil MCP server"
echo '{"status":"go","note":"","by":"u_1","at":"2026-10-12T10:41:07Z","ticket":"https://github.com/acme/api/issues/622"}' > "$TR/raw/decisions/7.json"
echo '{"status":"drop","note":"","by":"u_2","at":"2026-10-12T12:00:00Z","corveil":{"id":"e-8","of":"2026-10-12T10:42:00Z","at":"2026-10-12T11:00:00Z","pending":[]}}' > "$TR/raw/decisions/8.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil no); rc=$?
check "no server still exits 0" "0" "$rc"
check "no server records nothing" "0" "$(jq '.record | length' <<<"$out")"
check "no server marks each new or changed decision as skipped" '["7","8"]' "$(jq -c '[.skip[].doc_id]' <<<"$out")"
check "the skip mark says why, and echoes no id from the page" \
  '[{"skipped":"no Corveil MCP server","of":"2026-10-12T10:41:07Z","at":"2026-10-12T11:00:00Z"},{"skipped":"no Corveil MCP server","of":"2026-10-12T12:00:00Z","at":"2026-10-12T11:00:00Z"}]' \
  "$(jq -c '[.skip[].data.corveil | del(.acted)]' <<<"$out")"
check "the skip mark keeps what was acted on, for a later change" '{"choice":"go","ticket":"https://github.com/acme/api/issues/622","result":null}' \
  "$(jq -c '.skip[0].data.corveil.acted' <<<"$out")"
echo '{"status":"go","note":"","by":"u_1","at":"2026-10-12T10:41:07Z","ticket":"https://github.com/acme/api/issues/622","corveil":{"skipped":"no Corveil MCP server","of":"2026-10-12T10:41:07Z","at":"2026-10-12T11:00:00Z"}}' > "$TR/raw/decisions/7.json"
rm "$TR/raw/decisions/8.json"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil no)
check "an item already marked skipped is not marked again" "0" "$(jq '.skip | length' <<<"$out")"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions" --corveil yes)
check "once the server is there, a skipped decision is recorded" '[{"doc_id":"7","why":"skipped"}]' "$(jq -c '[.record[] | {doc_id, why}]' <<<"$out")"

# Inline list output carries versions, so the mark is pinned.
printf '%s\n' '{"id":"7","data":{"status":"later","note":"","by":"u_1","at":"2026-10-12T10:41:07Z"},"version":4}' > "$T/inline.jsonl"
out=$(plan --items "$TR/published/items.json" --decisions "$T/inline.jsonl" --corveil yes)
check "an inline list's version pins the mark" "4" "$(jq -r '.record[0].mark.if_version' <<<"$out")"

# ─── backlog brief: brief.json (cards and earlier actions) ───────────────────
echo "backlog brief"
BR="$T/backlog-brief/backlog"
mkdir -p "$BR/rounds/r20261027/raw/decisions"
echo "https://claude.ai/artifact/Br1efPage" > "$BR/artifact-url"
cat > "$BR/rounds/r20261027/brief.json" <<'EOF'
{"round_id":"r20261027","title":"Acme Backlog Brief","generated_at":"2026-10-27T08:10:00Z",
 "cards":[
  {"id":"r20261027-pr-acme-api-51","section":"waiting","kind":"pr","key":"PR acme/api#51","url":"https://github.com/acme/api/pull/51",
   "title":"Merge the rate-limit header fix","rec":"kickoff","buttons":{"go":{"label":"I'll merge it","hint":"you merge"}}},
  {"id":"r20261027-acme-web-9","section":"close","key":"acme/web#9","url":"https://github.com/acme/web/issues/9","title":"Remove the old banner","rec":"close"},
  {"id":"r20261027-acme-api-10","section":"kickoff","kind":"epic","key":"acme/api#10","url":"https://github.com/acme/api/issues/10","title":"Billing exports","rec":"kickoff"},
  {"id":"r20261027-acme-api-21","section":"watch","key":"acme/api#21","url":"https://github.com/acme/api/issues/21","title":"Search index migration","rec":"defer"}
 ],
 "earlier":[
  {"id":"r20261026-acme-api-40","key":"acme/api#40","url":"https://github.com/acme/api/issues/40","title":"Retry the export job","section":"kickoff","kind":"ticket","rec":"kickoff","round":"r20261026"}
 ]}
EOF
D="$BR/rounds/r20261027/raw/decisions"
echo '{"status":"go","note":"","by":"u_1","at":"2026-10-27T09:00:00Z","result":"Left for you to merge."}' > "$D/r20261027-pr-acme-api-51.json"
echo '{"status":"later","note":"Keep it open for now","by":"u_1","at":"2026-10-27T09:01:00Z","result":"Labelled P3 with a comment."}' > "$D/r20261027-acme-web-9.json"
echo '{"status":null,"note":"Refunds yes, but ask finance first","by":"u_1","at":"2026-10-27T09:02:00Z","result":"Asked who in finance signs off."}' > "$D/r20261027-acme-api-10.json"
echo '{"status":"go","note":"","by":"u_1","at":"2026-10-26T09:00:00Z","result":"Started session api-40-retry-export","ticket":"https://github.com/acme/api/issues/40"}' > "$D/r20261026-acme-api-40.json"
echo '{"note":"Hold the search area.","by":"u_1","at":"2026-10-27T09:03:00Z"}' > "$D/r20261027-general.json"
out=$(plan --items "$BR/rounds/r20261027/brief.json" --decisions "$D" --url-file "$BR/artifact-url" --profiles "$T/profiles.json" --corveil yes); rc=$?
check "brief plan exits 0" "0" "$rc"
check "surface from brief.json" "crow-backlog-brief" "$(jq -r .surface <<<"$out")"
check "page URL from artifact-url" "https://claude.ai/artifact/Br1efPage" "$(jq -r .page_url <<<"$out")"
check "decided and noted cards with a final result, and an earlier action, are recorded" \
  '["r20261027-pr-acme-api-51","r20261027-acme-web-9","r20261027-acme-api-10","r20261026-acme-api-40"]' "$(jq -c '[.record[].doc_id]' <<<"$out")"
check "the card's own button label names the choice" "I'll merge it: Merge the rate-limit header fix (r20261027-pr-acme-api-51)" \
  "$(jq -r '.record[] | select(.doc_id == "r20261027-pr-acme-api-51") | .create.name' <<<"$out")"
check "a note with no button is recorded as a note" "Note" "$(jq -r '.record[] | select(.doc_id == "r20261027-acme-api-10") | .create.properties.choice_label' <<<"$out")"
check "a note-only record has no choice, sent empty" '""' "$(jq -c '.record[] | select(.doc_id == "r20261027-acme-api-10") | .create.properties.choice' <<<"$out")"
check "the result is recorded" "Labelled P3 with a comment." "$(jq -r '.record[] | select(.doc_id == "r20261027-acme-web-9") | .create.properties.result' <<<"$out")"
check "Deprioritize against a close recommendation" "true" "$(jq -r '.record[] | select(.doc_id == "r20261027-acme-web-9") | .create.properties.against_recommendation' <<<"$out")"
check "an earlier action keeps its own round" "r20261026" "$(jq -r '.record[] | select(.doc_id == "r20261026-acme-api-40") | .create.properties.run_id' <<<"$out")"
check "an earlier action's ticket is both REFERENCES and PRODUCED" '["REFERENCES Issue acme/api#40","PRODUCED Issue acme/api#40","DECIDED_ON Person Dana Smith"]' \
  "$(jq -c '[.record[] | select(.doc_id == "r20261026-acme-api-40") | .links[].key]' <<<"$out")"
check "the Anything else? note is not an item" "0" "$(jq '[.record[], .waiting[] | select((.doc_id // .id) == "r20261027-general")] | length' <<<"$out")"

echo '{"status":"go","note":"","by":"u_1","at":"2026-10-27T09:00:00Z","result":"Pending: waiting for free memory"}' > "$D/r20261027-pr-acme-api-51.json"
out=$(plan --items "$BR/rounds/r20261027/brief.json" --decisions "$D" --url-file "$BR/artifact-url" --corveil yes)
check "a Pending: result waits" '[{"id":"r20261027-pr-acme-api-51","status":"go","why":"no final result yet"}]' "$(jq -c .waiting <<<"$out")"

# PR #1728 review: the page keeps Claude's result when a viewer changes the
# choice afterwards. The old result belongs to the old choice, so the change
# waits for an action of its own.
echo '{"status":"drop","note":"","by":"u_1","at":"2026-10-27T11:00:00Z","result":"Labelled P3 with a comment.","corveil":{"id":"e-9","of":"2026-10-27T09:01:00Z","at":"2026-10-27T10:00:00Z","since":"2026-10-27T10:00:00Z","pending":[],"acted":{"choice":"later","ticket":null,"result":"Labelled P3 with a comment."}}}' > "$D/r20261027-acme-web-9.json"
out=$(plan --items "$BR/rounds/r20261027/brief.json" --decisions "$D" --url-file "$BR/artifact-url" --corveil yes)
check "a choice changed after its result is not recorded with that result" "0" \
  "$(jq '[.record[] | select(.doc_id == "r20261027-acme-web-9")] | length' <<<"$out")"
check "it waits for an action on the new choice" '{"id":"r20261027-acme-web-9","status":"drop","why":"the decision changed after Claude acted on it: waiting for an action on the new one"}' \
  "$(jq -c '.waiting[] | select(.id == "r20261027-acme-web-9")' <<<"$out")"
echo '{"status":"drop","note":"","by":"u_1","at":"2026-10-27T11:00:00Z","result":"Closed it as won'"'"'t do.","corveil":{"id":"e-9","of":"2026-10-27T09:01:00Z","at":"2026-10-27T10:00:00Z","since":"2026-10-27T10:00:00Z","pending":[],"acted":{"choice":"later","ticket":null,"result":"Labelled P3 with a comment."}}}' > "$D/r20261027-acme-web-9.json"
out=$(plan --items "$BR/rounds/r20261027/brief.json" --decisions "$D" --url-file "$BR/artifact-url" --corveil yes)
check "once Claude acts on the new choice, it is recorded with the new result" '{"why":"changed","choice":"drop","result":"Closed it as won'"'"'t do."}' \
  "$(jq -c '.record[] | select(.doc_id == "r20261027-acme-web-9") | {why, choice: .create.properties.choice, result: .create.properties.result}' <<<"$out")"
echo '{"status":"later","note":"Also tag the owner","by":"u_1","at":"2026-10-27T11:30:00Z","result":"Labelled P3 with a comment.","corveil":{"id":"e-9","of":"2026-10-27T09:01:00Z","at":"2026-10-27T10:00:00Z","since":"2026-10-27T10:00:00Z","pending":[],"acted":{"choice":"later","ticket":null,"result":"Labelled P3 with a comment."}}}' > "$D/r20261027-acme-web-9.json"
out=$(plan --items "$BR/rounds/r20261027/brief.json" --decisions "$D" --url-file "$BR/artifact-url" --corveil yes)
check "a note added after the action, same choice, is recorded with that action" '{"why":"changed","note":"Also tag the owner","result":"Labelled P3 with a comment."}' \
  "$(jq -c '.record[] | select(.doc_id == "r20261027-acme-web-9") | {why, note: .create.properties.note, result: .create.properties.result}' <<<"$out")"

out=$(plan --items "$BR/rounds/r20261027/brief.json" --decisions "$D" --corveil yes); rc=$?
check "no page URL is an error" "1" "$rc"
contains "the error names artifact-url" "$(jq -r '.errors[0]' <<<"$out")" "artifact-url"

# ─── release review: items.json, decisions {value}, notes {text} ─────────────
echo "release review"
RR="$T/release-review/acme-2026-10-25"
mkdir -p "$RR/raw/decisions" "$RR/raw/notes"
echo "https://claude.ai/artifact/Re1ease" > "$RR/artifact-url"
cat > "$RR/items.json" <<'EOF'
{"title":"Acme Release Review","heading":"Acme release review: api v2.4.0 and infra v0.9.0",
 "repos":[{"id":"api","name":"api","repo":"acme/api"},{"id":"infra","name":"infra","repo":"acme/infra"}],
 "verdict":{"level":"medium","headline":"Ship","paragraphs":[]},
 "items":[
  {"id":"api-51","repo":"api","pr":51,"title":"Rate-limit header fix","url":"https://github.com/acme/api/pull/51"},
  {"id":"api-52","repo":"api","pr":52,"title":"New session format","url":"https://github.com/acme/api/pull/52"},
  {"id":"api-53","repo":"api","pr":53,"title":"Staff logins","url":"https://github.com/acme/api/pull/53"},
  {"id":"api-54","repo":"api","pr":54,"title":"Undecided change","url":"https://github.com/acme/api/pull/54"},
  {"id":"infra-7","repo":"infra","pr":7,"title":"Alarms","url":"https://github.com/acme/infra/pull/7"}
 ]}
EOF
echo '{"value":"ship","at":"2026-10-25T10:00:00Z"}' > "$RR/raw/decisions/api-51.json"
echo '{"value":"hold","at":"2026-10-25T10:01:00Z"}' > "$RR/raw/decisions/api-52.json"
echo '{"status":"question","note":"Does this log anyone out?","by":"u_1","at":"2026-10-25T10:02:00Z"}' > "$RR/raw/decisions/api-53.json"
echo '{"value":"","at":"2026-10-25T10:03:00Z"}' > "$RR/raw/decisions/api-54.json"
echo '{"value":"ship","at":"2026-10-25T10:04:00Z"}' > "$RR/raw/decisions/infra-7.json"
echo '{"text":"Tell staff first.","at":"2026-10-25T10:05:00Z"}' > "$RR/raw/notes/api-51.json"
out=$(plan --items "$RR/items.json" --decisions "$RR/raw/decisions" --notes "$RR/raw/notes" --url-file "$RR/artifact-url" \
       --repo api --result "Shipped in api v2.4.0" --corveil yes); rc=$?
check "release plan exits 0" "0" "$rc"
check "surface from a release review items.json" "crow-release-review" "$(jq -r .surface <<<"$out")"
check "ship and question get the release's result; --repo leaves other repos out" '["api-51","api-53"]' "$(jq -c '[.record[].doc_id]' <<<"$out")"
check "a hold waits for its own result" '[{"id":"api-52","status":"hold","why":"a hold needs its own line in --results: what was agreed"}]' "$(jq -c .waiting <<<"$out")"
r51=$(jq -c '.record[] | select(.doc_id == "api-51")' <<<"$out")
check "the old {value} shape is read, with the note from notes" '{"choice":"ship","choice_label":"OK to ship","note":"Tell staff first.","result":"Shipped in api v2.4.0","run_id":"acme-2026-10-25","decided_at":"2026-10-25T10:05:00Z"}' \
  "$(jq -c '.create.properties | {choice, choice_label, note, result, run_id, decided_at}' <<<"$r51")"
check "the page heading names the page" "Acme release review: api v2.4.0 and infra v0.9.0" "$(jq -r '.create.properties.decision_page' <<<"$r51")"
check "the release's PR is REFERENCES" '["REFERENCES PullRequest acme/api#51"]' "$(jq -c '[.links[].key]' <<<"$r51")"
check "the contract {status, note, by} shape is read too" '{"choice":"question","note":"Does this log anyone out?","decided_by_id":"u_1"}' \
  "$(jq -c '.record[] | select(.doc_id == "api-53") | .create.properties | {choice, note, decided_by_id}' <<<"$out")"
echo '{"api-52":"Held out of api v2.4.0: reverted in acme/api#60"}' > "$RR/results.json"
out=$(plan --items "$RR/items.json" --decisions "$RR/raw/decisions" --notes "$RR/raw/notes" --url-file "$RR/artifact-url" \
       --repo api --result "Shipped in api v2.4.0" --results "$RR/results.json" --corveil yes)
check "a hold with its own result is recorded" "Held out of api v2.4.0: reverted in acme/api#60" "$(jq -r '.record[] | select(.doc_id == "api-52") | .create.properties.result' <<<"$out")"
# A ship recorded as shipped, then changed to a question on a later run for the
# same repo: the release line passed again is the earlier choice's action.
echo '{"value":"question","at":"2026-10-25T12:00:00Z","corveil":{"id":"e-51","of":"2026-10-25T10:05:00Z","at":"2026-10-25T11:00:00Z","since":"2026-10-25T11:00:00Z","pending":[],"acted":{"choice":"ship","ticket":null,"result":"Shipped in api v2.4.0"}}}' > "$RR/raw/decisions/api-51.json"
out=$(plan --items "$RR/items.json" --decisions "$RR/raw/decisions" --notes "$RR/raw/notes" --url-file "$RR/artifact-url" \
       --repo api --result "Shipped in api v2.4.0" --corveil yes)
check "a release decision changed after it shipped waits, not recorded as shipped" '["the decision changed after Claude acted on it: waiting for an action on the new one"]' \
  "$(jq -c '[.waiting[] | select(.id == "api-51") | .why]' <<<"$out")"

# ─── release: published/items.json, the contract's decisions ─────────────────
echo "release"
NR="$T/release/api-v2.4.0"
mkdir -p "$NR/published" "$NR/dbdump/decisions"
jq -n '{contract: "decision-page/1", surface: "crow-release", title: "api v2.4.0 release", run_id: "api-v2.4.0", run_at: "2026-12-27T08:00:00Z", page_url: "https://claude.ai/artifact/N3w",
  items: [ {id: "pr-51", title: "Rate-limit header fix", url: "https://github.com/acme/api/pull/51"}, {id: "pr-52", title: "New session format", url: "https://github.com/acme/api/pull/52", recommend: {choice: "hold", text: "Hold", why: "x"}}, {id: "pr-53", title: "Staff logins", url: "https://github.com/acme/api/pull/53"} ]
  | map(. + {choices: [{value: "ship", "label": "OK to ship"}, {value: "question", "label": "Question"}, {value: "hold", "label": "Hold"}]})}' > "$NR/published/items.json"
echo '{"status":"ship","note":"","by":"u_1","at":"2026-12-27T10:00:00Z"}' > "$NR/dbdump/decisions/pr-51.json"
echo '{"status":"hold","note":"Not yet","by":"u_1","at":"2026-12-27T10:01:00Z"}' > "$NR/dbdump/decisions/pr-52.json"
nplan() { plan --items "$NR/published/items.json" --decisions "$NR/dbdump/decisions" --result "Shipped in api v2.4.0" --corveil yes "$@"; }
out=$(nplan); rc=$?
check "a release page's items are read as data" "0 crow-release" "$rc $(jq -r .surface <<<"$out")"
check "what ships gets the release's result, and links its PR" '[["pr-51","Shipped in api v2.4.0","REFERENCES PullRequest acme/api#51"]]' "$(jq -c '[.record[] | [.doc_id, .create.properties.result, .links[0].key]]' <<<"$out")"
check "a hold never says it shipped" '[{"id":"pr-52","status":"hold","why":"a hold needs its own line in --results: what was agreed"}]' "$(jq -c .waiting <<<"$out")"
echo '{"status":"hold","note":"Not yet","by":"u_1","at":"2026-12-27T10:01:00Z","result":"Left out: the plan ends before it"}' > "$NR/dbdump/decisions/pr-52.json"
check "a hold with what was agreed on the page is recorded, against no recommendation" '["Left out: the plan ends before it","hold"]' "$(nplan | jq -c '.record[] | select(.doc_id == "pr-52") | .create.properties | [.result, .recommended]')"

# ─── usage ───────────────────────────────────────────────────────────────────
echo "usage"
out=$(plan --items "$TR/published/items.json" --decisions "$TR/raw/decisions"); rc=$?
check "--corveil is required" "2" "$rc"
contains "it says what --corveil means" "$out" "Corveil MCP server"
out=$(plan --items "$T/nope.json" --decisions "$TR/raw/decisions" --corveil yes); rc=$?
check "a missing items file is a usage error" "2" "$rc"
echo '{"hello":"world"}' > "$T/other.json"
out=$(plan --items "$T/other.json" --decisions "$TR/raw/decisions" --corveil yes --page-url https://claude.ai/artifact/X); rc=$?
check "an unknown items file is refused" "1" "$rc"
out=$(plan --items "$TR/published/items.json" --items "$RR/items.json" --decisions "$TR/raw/decisions" --corveil yes); rc=$?
check "two surfaces in one plan are refused" "1" "$rc"

# ─── crow-flags: trial-flag verdicts from `crow flag list` (#1810) ──────────
echo "crow-flags"
FL="$T/flags"
mkdir -p "$FL"
REC="$FL/state/recorded.json"
FNOW=2026-12-20T15:00:00Z
fplan() { bash "$RECORD_SH" flags-plan --now "$FNOW" "$@"; }
fmark() { bash "$RECORD_SH" flags-mark --now "$FNOW" --recorded "$REC" "$@"; }
# flag_row <key> <state> <started_at|null> <verdict|null> <verdict_at|null> <verdict_by|null>
flag_row() {
  jq -cn --arg key "$1" --arg state "$2" --argjson started "$3" --argjson verdict "$4" --argjson vat "$5" --argjson by "$6" '
    {key: $key, summary: "Try \($key)", owner: "dgershman", metric: "Manager turns per merged PR", scope: "global",
     issue: 1818, issue_url: "https://github.com/corveil/crow/issues/1818", state: $state,
     enabled: ($state == "on" or $state == "kept" or $state == "needs_verdict"),
     started_at: $started, expires_at: (if $started then "2026-12-20T15:00:00Z" else null end),
     days_left: null, expiring_soon: false, waiting: ($state == "needs_verdict"),
     verdict: $verdict, verdict_at: $vat, verdict_by: $by, note: (if $verdict then "Turns went **up**." else null end),
     overrides: [{session_id: "6F1D2C3B-0000-4000-8000-000000000001", session_name: "probe", on: true}]}'
}
write_flags() { # write_flags <row> ... → $FL/flags.json
  jq -cn --argjson rows "$(printf '%s\n' "$@" | jq -sc .)" '{now: "2026-12-20T15:00:00Z", waiting: 0, needs_verdict: 0, flags: $rows}' > "$FL/flags.json"
}
killed=$(flag_row threads.idlePark killed '"2026-12-13T15:00:00Z"' '"kill"' '"2026-12-20T14:00:00Z"' '"Dana Smith"')
kept=$(flag_row threads.inbox kept '"2026-12-12T09:30:00Z"' '"keep"' '"2026-12-19T10:00:00Z"' null)
running=$(flag_row threads.lineage on '"2026-12-18T09:00:00Z"' null null null)
off=$(flag_row session.autonomy off null null null null)
write_flags "$killed" "$kept" "$running" "$off"

out=$(fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes); rc=$?
check "flags plan exits 0" "0" "$rc"
check "flags plan surface" "crow-flags" "$(jq -r .surface <<<"$out")"
check "only the two verdicts are recorded, both new" '[["threads.idlePark","new"],["threads.inbox","new"]]' "$(jq -c '[.record[] | [.key, .why]]' <<<"$out")"
check "a flag with no verdict (on or off) is left out" '{"flags":4,"decided":2}' "$(jq -c '.counts | {flags, decided}' <<<"$out")"
fk=$(jq -c '.record[] | select(.key == "threads.idlePark")' <<<"$out")
check "Decision entity type" "Decision" "$(jq -r .create.entity_type <<<"$fk")"
check "name: verdict, key, trial start" "Kill: threads.idlePark (trial from 2026-12-13)" "$(jq -r .create.name <<<"$fk")"
check "external_id: the key and started_at as listed" "crow:flag:threads.idlePark:2026-12-13T15:00:00Z" "$(jq -r .create.external_id <<<"$fk")"
check "properties name the flag, its metric, the verdict, who and when" \
  '{"surface":"crow-flags","flag_key":"threads.idlePark","metric":"Manager turns per merged PR","owner":"dgershman","choice":"kill","choice_label":"Kill","note":"Turns went **up**.","decided_by":"Dana Smith","decided_at":"2026-12-20T14:00:00Z","started_at":"2026-12-13T15:00:00Z","recorded_by":"crow-record-decisions"}' \
  "$(jq -c '.create.properties | {surface, flag_key, metric, owner, choice, choice_label, note, decided_by, decided_at, started_at, recorded_by}' <<<"$fk")"
contains "the description is plain text with the note quoted" "$(jq -r .create.properties.description <<<"$fk")" 'Note: "Turns went up."'
contains "and names the metric" "$(jq -r .create.properties.description <<<"$fk")" 'measured by "Manager turns per merged PR"'
check "REFERENCES the flag's issue (retried) and DECIDED_ON from the Person who gave it" \
  '[["REFERENCES","Issue","corveil/crow#1818",true],["DECIDED_ON","Person","Dana Smith",false]]' \
  "$(jq -c '[.links[] | [.link_type, (.target_entity_type // .source_entity_type), (.target_name // .source_name), .retry]]' <<<"$fk")"
check "the mark args to write back, with no id from anywhere but Corveil" \
  '{"key":"threads.idlePark","started_at":"2026-12-13T15:00:00Z","verdict":"kill","verdict_at":"2026-12-20T14:00:00Z","since":"2026-12-20T15:00:00Z","id":null,"pending":[]}' \
  "$(jq -c .mark <<<"$fk")"
kk=$(jq -c '.record[] | select(.key == "threads.inbox")' <<<"$out")
check "a verdict with no verdict_by: no DECIDED_ON, decided_by sent as \"\"" '[["REFERENCES"],""]' \
  "$(jq -c '[[.links[].link_type], .create.properties.decided_by]' <<<"$kk")"
check "keep is labeled Keep" "Keep: threads.inbox (trial from 2026-12-12)" "$(jq -r .create.name <<<"$kk")"
check "session ids from overrides never reach Corveil" "0" "$(grep -c 6F1D2C3B <<<"$out")"
check "nothing is written by a plan" "no" "$([[ -e "$REC" ]] && echo yes || echo no)"

echo "crow-flags: no Corveil"
out=$(fplan --flags "$FL/flags.json" --recorded "$REC" --corveil no); rc=$?
check "no Corveil still exits 0" "0" "$rc"
check "no Corveil: both listed to skip, nothing to record" '[[],["threads.idlePark","threads.inbox"]]' "$(jq -c '[[.record[].key], [.skip[].key]]' <<<"$out")"
check "and still nothing is written" "no" "$([[ -e "$REC" ]] && echo yes || echo no)"

echo "crow-flags: mark, then idempotent"
out=$(fmark --key threads.idlePark --started-at 2026-12-13T15:00:00Z --verdict kill --verdict-at 2026-12-20T14:00:00Z --id e-flag-1); rc=$?
check "flags-mark exits 0" "0" "$rc"
check "it creates the mark file and folder" "e-flag-1" "$(jq -r '."threads.idlePark:2026-12-13T15:00:00Z".id' "$REC")"
check "the mark holds the verdict it recorded" '{"verdict":"kill","verdict_at":"2026-12-20T14:00:00Z","since":"2026-12-20T15:00:00Z","recorded_at":"2026-12-20T15:00:00Z","pending":[]}' \
  "$(jq -c '."threads.idlePark:2026-12-13T15:00:00Z" | {verdict, verdict_at, since, recorded_at, pending}' "$REC")"
fmark --key threads.inbox --started-at 2026-12-12T09:30:00Z --verdict keep --verdict-at 2026-12-19T10:00:00Z --id e-flag-2 >/dev/null
check "a second mark merges, keeping the first" "2" "$(jq -r 'keys | length' "$REC")"
out=$(fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes)
check "after marking, a second plan records nothing" "[]" "$(jq -c '[.record[].key]' <<<"$out")"
check "and lists both as up to date" '["threads.idlePark","threads.inbox"]' "$(jq -c '[.up_to_date[].key]' <<<"$out")"
out=$(fplan --flags "$FL/flags.json" --recorded "$REC" --corveil no)
check "with no Corveil either, nothing recorded is skipped again" "[]" "$(jq -c '[.skip[].key]' <<<"$out")"

echo "crow-flags: a changed verdict and a restarted trial"
rekept=$(flag_row threads.idlePark kept '"2026-12-13T15:00:00Z"' '"keep"' '"2026-12-20T16:00:00Z"' '"Dana Smith"')
restart=$(flag_row threads.inbox killed '"2026-12-20T09:00:00Z"' '"kill"' '"2026-12-20T12:00:00Z"' null)
write_flags "$rekept" "$restart" "$running" "$off"
out=$(fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes)
check "kill changed to keep is changed, on the same external_id" '["changed","crow:flag:threads.idlePark:2026-12-13T15:00:00Z","Keep: threads.idlePark (trial from 2026-12-13)"]' \
  "$(jq -c '.record[] | select(.key == "threads.idlePark") | [.why, .create.external_id, .create.name]' <<<"$out")"
check "a changed verdict prunes the old decider's DECIDED_ON edge" '[{"link_type":"DECIDED_ON","decision_end":"target"}]' \
  "$(jq -c '.record[] | select(.key == "threads.idlePark") | .prune' <<<"$out")"
check "a restarted trial is a new Decision" '["new","crow:flag:threads.inbox:2026-12-20T09:00:00Z"]' \
  "$(jq -c '.record[] | select(.key == "threads.inbox") | [.why, .create.external_id]' <<<"$out")"
write_flags "$killed" "$kept" "$running" "$off"

echo "crow-flags: a link whose target wasn't in the graph is retried for 7 days"
fmark --key threads.idlePark --started-at 2026-12-13T15:00:00Z --verdict kill --verdict-at 2026-12-20T14:00:00Z --id e-flag-1 \
  --since 2026-12-20T15:00:00Z --pending "REFERENCES Issue corveil/crow#1818" >/dev/null
out=$(FNOW=2026-12-22T15:00:00Z fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes)
check "a pending link is retried alone, keeping since" '["pending",["REFERENCES Issue corveil/crow#1818"],"2026-12-20T15:00:00Z",[]]' \
  "$(jq -c '.record[] | select(.key == "threads.idlePark") | [.why, [.links[].key], .mark.since, .prune]' <<<"$out")"
out=$(FNOW=2026-12-28T15:00:00Z fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes)
check "after 7 days it is up to date" '["threads.idlePark","threads.inbox"]' "$(jq -c '[.up_to_date[].key]' <<<"$out")"

echo "crow-flags: a verdict that a later off or on replaced is still recorded"
# idlePark's kill (marked above), then a keep on a second trial, then `crow
# flag off`: the flag is off and both verdicts are in earlier_verdicts.
# inbox's keep (marked above), then a new trial: it runs, its keep is earlier.
idle_off=$(jq -c '. + {earlier_verdicts: [
    {started_at: "2026-12-13T15:00:00Z", expires_at: "2026-12-20T15:00:00Z", verdict: "kill", verdict_at: "2026-12-20T14:00:00Z", verdict_by: "Dana Smith", note: "Turns went **up**."},
    {started_at: "2026-12-20T14:30:00Z", expires_at: "2026-12-27T14:30:00Z", verdict: "keep", verdict_at: "2026-12-21T08:00:00Z", verdict_by: null, note: "Back up."},
    "junk", {verdict: "maybe"}]}' <<<"$(flag_row threads.idlePark off null null null null)")
inbox_on=$(jq -c '. + {earlier_verdicts: [
    {started_at: "2026-12-12T09:30:00Z", expires_at: "2026-12-19T09:30:00Z", verdict: "keep", verdict_at: "2026-12-19T10:00:00Z", verdict_by: null, note: null}]}' \
  <<<"$(flag_row threads.inbox on '"2026-12-22T09:00:00Z"' null null null)")
write_flags "$idle_off" "$inbox_on" "$running" "$off"
out=$(FNOW=2026-12-28T15:00:00Z fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes); rc=$?
check "earlier verdicts plan exits 0" "0" "$rc"
check "every verdict counts, the ones a later trial or off replaced too" '{"flags":4,"decided":3}' "$(jq -c '.counts | {flags, decided}' <<<"$out")"
check "only the one never recorded is to record" '[["threads.idlePark","2026-12-20T14:30:00Z","keep","new"]]' \
  "$(jq -c '[.record[] | [.key, .started_at, .verdict, .why]]' <<<"$out")"
check "the ones already marked are up to date, oldest first" '[["threads.idlePark","2026-12-13T15:00:00Z"],["threads.inbox","2026-12-12T09:30:00Z"]]' \
  "$(jq -c '[.up_to_date[] | [.key, .started_at]]' <<<"$out")"
ek=$(jq -c '.record[0]' <<<"$out")
check "its own Decision, on its own trial's start" '["Keep: threads.idlePark (trial from 2026-12-20)","crow:flag:threads.idlePark:2026-12-20T14:30:00Z"]' \
  "$(jq -c '[.create.name, .create.external_id]' <<<"$ek")"
check "with the flag's metric and owner, and its own trial's dates and note" \
  '{"metric":"Manager turns per merged PR","owner":"dgershman","expires_at":"2026-12-27T14:30:00Z","decided_at":"2026-12-21T08:00:00Z","note":"Back up.","decided_by":""}' \
  "$(jq -c '.create.properties | {metric, owner, expires_at, decided_at, note, decided_by}' <<<"$ek")"
check "and the mark for that trial" '{"key":"threads.idlePark","started_at":"2026-12-20T14:30:00Z","verdict":"keep","verdict_at":"2026-12-21T08:00:00Z"}' \
  "$(jq -c '.mark | {key, started_at, verdict, verdict_at}' <<<"$ek")"
out=$(FNOW=2026-12-28T15:00:00Z fplan --flags "$FL/flags.json" --recorded "$REC" --corveil no)
check "with no Corveil, it is the one skipped" '[["threads.idlePark","2026-12-20T14:30:00Z"]]' "$(jq -c '[.skip[] | [.key, .started_at]]' <<<"$out")"
fmark --key threads.idlePark --started-at 2026-12-20T14:30:00Z --verdict keep --verdict-at 2026-12-21T08:00:00Z --id e-flag-3 >/dev/null
out=$(FNOW=2026-12-28T15:00:00Z fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes)
check "once marked, nothing is left to record" "[]:3" "$(jq -c '[.record[].key]' <<<"$out"):$(jq -r '.up_to_date | length' <<<"$out")"
# A hand-edited config with two verdicts on one trial plans one Decision: the
# current trial's, which comes last.
twice=$(jq -c '. + {earlier_verdicts: [
    {started_at: "2026-12-13T15:00:00Z", verdict: "kill", verdict_at: "2026-12-20T14:00:00Z"}]}' \
  <<<"$(flag_row threads.idlePark kept '"2026-12-13T15:00:00Z"' '"keep"' '"2026-12-20T16:00:00Z"' null)")
write_flags "$twice"
out=$(FNOW=2026-12-28T15:00:00Z fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes)
check "two verdicts on one trial plan one Decision, the later one" '[["threads.idlePark","keep","changed"]]' \
  "$(jq -c '[.record[] | [.key, .verdict, .why]]' <<<"$out")"
write_flags "$killed" "$kept" "$running" "$off"

echo "crow-flags: bad input"
printf '{"sessions": []}\n' > "$FL/wrong.json"
out=$(fplan --flags "$FL/wrong.json" --recorded "$REC" --corveil yes); rc=$?
check "output that isn't crow flag list exits 1" "1" "$rc"
contains "and says why" "$out" "no flags array"
printf 'not json\n' > "$FL/junk.json"
out=$(fplan --flags "$FL/junk.json" --recorded "$REC" --corveil yes); rc=$?
check "junk flags exit 1" "1" "$rc"
printf '[1, 2]\n' > "$FL/bad-recorded.json"
out=$(fplan --flags "$FL/flags.json" --recorded "$FL/bad-recorded.json" --corveil yes); rc=$?
check "a damaged mark file exits 1" "1" "$rc"
contains "and says what to do" "$out" "Move it aside"
out=$(bash "$RECORD_SH" flags-mark --recorded "$FL/bad-recorded.json" --key a.b --started-at 2026-12-13T15:00:00Z --verdict kill --verdict-at 2026-12-20T14:00:00Z --id e-1); rc=$?
check "flags-mark never writes over a damaged mark file" "2:[1, 2]" "$rc:$(cat "$FL/bad-recorded.json")"
badkey=$(flag_row 'bad key!' killed '"2026-12-13T15:00:00Z"' '"kill"' '"2026-12-20T14:00:00Z"' null)
nostart=$(flag_row no.start killed null '"kill"' '"2026-12-20T14:00:00Z"' null)
write_flags "$badkey" "$nostart"
out=$(fplan --flags "$FL/flags.json" --recorded "$REC" --corveil yes)
check "a bad key or a verdict without started_at is reported, not recorded" '[[],["not a flag key","a verdict with no started_at"]]' \
  "$(jq -c '[[.record[].key], [.invalid[].problem]]' <<<"$out")"

echo "crow-flags: usage"
out=$(fplan --flags "$FL/flags.json" --recorded "$REC"); rc=$?
check "flags-plan needs --corveil" "2" "$rc"
out=$(fplan --recorded "$REC" --corveil yes); rc=$?
check "flags-plan needs --flags" "2" "$rc"
out=$(fplan --flags "$FL/flags.json" --corveil yes); rc=$?
check "flags-plan needs --recorded" "2" "$rc"
good=(--key threads.idlePark --started-at 2026-12-13T15:00:00Z --verdict kill --verdict-at 2026-12-20T14:00:00Z --id e-1)
for bad in "--key bad;key" "--started-at yesterday" "--verdict maybe" "--verdict-at 2026-12-20" "--id e\$(touch)" "--since soon" "--pending "; do
  # shellcheck disable=SC2086  # each case is a flag and its value, split on purpose
  out=$(fmark "${good[@]}" ${bad% *} "${bad#* }"); rc=$?
  check "flags-mark refuses ${bad% *} \"${bad#* }\"" "2" "$rc"
done
out=$(bash "$RECORD_SH" flags-mark "${good[@]}"); rc=$?
check "flags-mark needs --recorded" "2" "$rc"
check "refused marks wrote nothing" '["threads.idlePark:2026-12-13T15:00:00Z","threads.inbox:2026-12-12T09:30:00Z","threads.idlePark:2026-12-20T14:30:00Z"]' "$(jq -c 'keys_unsorted' "$REC")"
out=$(bash "$RECORD_SH" bogus); rc=$?
check "an unknown subcommand names the three" "2" "$rc"
contains "and lists them" "$out" "plan, flags-plan or flags-mark"

echo
echo "record_test.sh: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
