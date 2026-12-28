#!/usr/bin/env bash
# End-to-end tests for a `crow new-session` whose reply is lost (crow#1935):
# the whole setup.sh runs against a real git repo and a stateful fake `crow`
# that creates sessions the way crowd does, one per request key.
#
# SETUP_SH picks the copy under test: release builds scaffold the Resources/
# twin.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETUP_SH="${SETUP_SH:-$SCRIPT_DIR/setup.sh}"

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1935-lost-reply-test.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT

# Nothing here may reach the operator's git config, hooks or signing key.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null XDG_CONFIG_HOME="$TMP/xdg"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export HOME="$TMP/home"
mkdir -p "$HOME"

FAKE_CROW="$TMP/fake-crow"
cat > "$FAKE_CROW" <<'SH'
#!/usr/bin/env bash
# DB/sessions: "<id> <key> <name>" per session. DB/mode: how the next
# new-session goes; each one consumes a line, and none left means "ok".
# DB/old-cli: a crow from before --request-key. DB/old-crowd: a new crow
# talking to a crowd from before it, which ignores the key.
printf '%s\n' "$*" >> "$DB/log"
arg() { local want="$1"; shift; while [[ $# -gt 0 ]]; do [[ "$1" == "$want" ]] && { printf '%s' "$2"; return; }; shift; done; }
lost() { echo "Error: HTTP /rpc connection failed: The request timed out." >&2; exit 75; }
if [[ -f "$DB/old-cli" && " $* " == *" --request-key "* ]]; then
  printf "Error: Unknown option '--request-key'\nUsage: crow %s\n" "$1" >&2; exit 64
fi
case "$1" in
  new-session)
    mode=$(head -1 "$DB/mode"); sed 1d "$DB/mode" > "$DB/mode.next"; mv "$DB/mode.next" "$DB/mode"
    [[ "$mode" == never-arrived ]] && lost
    if [[ "$mode" == refused ]]; then echo "Error: The SDK runtime is off" >&2; exit 64; fi
    key=$(arg --request-key "$@"); [[ -f "$DB/old-crowd" ]] && key=""; name=$(arg --name "$@")
    id=""
    [[ -n "$key" ]] && id=$(awk -v k="$key" '$2 == k { print $1 }' "$DB/sessions")
    if [[ -z "$id" ]]; then
      id="00000000-0000-0000-0000-00000000000$(($(wc -l < "$DB/sessions") + 1))"
      echo "$id ${key:--} $name" >> "$DB/sessions"
    fi
    [[ "$mode" == reply-lost ]] && lost
    printf '{\n  "agent_kind" : "claude-code",\n  "agent_runtime" : "sdk",\n  "session_id" : "%s"\n}\n' "$id"
    ;;
  find-session)
    [[ -f "$DB/down" ]] && lost
    if [[ -f "$DB/old-crowd" ]]; then echo "Error: agent_session required" >&2; exit 64; fi
    key=$(arg --request-key "$@")
    id=$(awk -v k="$key" '$2 == k { print $1 }' "$DB/sessions")
    if [[ -n "$id" ]]; then id="\"$id\""; else id=null; fi
    printf '{\n  "request_key" : "%s",\n  "session_id" : %s\n}\n' "$key" "$id" ;;
  set-ticket)   echo "$(arg --session "$@") $(arg --url "$@")" >> "$DB/tickets"; echo '{}' ;;
  add-worktree) echo "$(arg --session "$@") $(arg --path "$@")" >> "$DB/worktrees"; echo '{}' ;;
  list-worktrees) echo '{"worktrees":[{"branch":"feature/x"}]}' ;;
  get-session)  echo '{"agent_kind":"claude-code","agent_runtime":"sdk"}' ;;
  start-agent)  arg --session "$@" >> "$DB/agents"; echo '{"agent_runtime":"sdk"}' ;;
  *) echo '{"ok":true}' ;;
esac
SH
chmod +x "$FAKE_CROW"

# run_setup <mode…>: one full setup in a fresh dev root. Sets OUT
# (the result JSON), STATUS and DB.
n=0
run_setup() {
  n=$((n+1))
  local root="$TMP/run$n"
  export DB="$root/db"
  mkdir -p "$DB" "$root/dev/.claude/prompts" "$root/dev/Acme"
  : > "$DB/log"; : > "$DB/sessions"; : > "$DB/tickets"; : > "$DB/worktrees"; : > "$DB/agents"; : > "$DB/mode"
  local mode
  for mode in "$@"; do
    case "$mode" in
      down|old-cli|old-crowd|fetch-fails-once) : > "$DB/$mode" ;;
      # Someone else's session, under the name this setup will use.
      same-name) echo "99999999-9999-9999-9999-999999999999 other-key api-1-x" >> "$DB/sessions" ;;
      *) echo "$mode" >> "$DB/mode" ;;
    esac
  done
  echo '{"workspaces":[{"name":"Acme"}]}' > "$root/dev/.claude/config.json"
  echo "do the thing" > "$root/prompt.md"
  git init -q --bare -b main "$root/origin.git"
  git clone -q "$root/origin.git" "$root/dev/Acme/api" 2>/dev/null
  git -C "$root/dev/Acme/api" checkout -q -b main 2>/dev/null
  git -C "$root/dev/Acme/api" commit -q --allow-empty -m init
  git -C "$root/dev/Acme/api" push -q origin main
  WT="$root/dev/Acme/api-1-x"
  OUT=$(FAKE_CROW="$FAKE_CROW" CROW_SESSION_ID="" \
    bash -c 'source "$1"; shift; resolve_crow_binary() { CROW_BIN="$FAKE_CROW"; }; CROWD_WAIT=1; CROWD_POLL=1; FETCH_RETRY_DELAY=0
    eval "real_$(declare -f fetch_origin)"
    fetch_origin() { if [[ -f "$DB/fetch-fails-once" ]]; then rm "$DB/fetch-fails-once"; echo "fatal: ref moved" >&2; return 1; fi; real_fetch_origin; }
    main "$@"' _ "$SETUP_SH" \
    --dev-root "$root/dev" --workspace Acme --repo api --repo-path "$root/dev/Acme/api" \
    --slug x --branch feature/api-1-x --worktree-path "$WT" --base-branch main \
    --session-name api-1-x --provider github --cli true --runtime sdk \
    --ticket-url https://github.com/acme/api/issues/1 --ticket-number 1 --ticket-title T \
    --prompt-content "$root/prompt.md" --primary --skip-assign --skip-project-status ${EXTRA:+"$EXTRA"} 2>"$root/stderr")
  STATUS=$?
}
count() { grep -c "^$1" "$DB/log"; }
lines() { wc -l < "$1" | tr -d ' '; }

names_retry() { check "the retry is named" "new-session-reply-lost" "$(jq -r '.retries[]' <<< "$OUT")"; }
ID="00000000-0000-0000-0000-000000000001"

# What /crow-workspace gets with deterministic
# dispatch off, and start-work gets when nothing goes wrong.
echo "== an answered new-session gives the result it always has =="
run_setup
check "exits zero" "0" "$STATUS"
check "the same result, field for field" \
  "{\"status\":\"ok\",\"session_id\":\"$ID\",\"runtime\":\"sdk\",\"worktree_path\":\"$WT\",\"branch\":\"feature/api-1-x\"}" "$OUT"
check "one new-session" "1" "$(count new-session)"
check "crowd is asked nothing extra, so there is no wait" "0" "$(count find-session)"

echo "== --cascade marks the session and pre-approves the cascade's commands =="
allow() { jq -c '.permissions.allow // []' "$WT/.claude/settings.local.json"; }
check "a plain start pre-approves nothing" "[]" "$(allow)"
check "a plain start isn't marked" "0" "$(grep -c -- '^new-session.* --cascade' "$DB/log")"
EXTRA=--cascade run_setup
check "ends ok" "ok" "$(jq -r .status <<< "$OUT")"
check "the session is marked" "1" "$(grep -c -- '^new-session.* --cascade' "$DB/log")"
contains "its worktree has the rules" "$(allow)" "/dev/.claude/skills/crow-cascade-epic/cascade.sh *)"

echo "== crowd created the session, but its reply was lost =="
run_setup reply-lost
check "exits zero" "0" "$STATUS"
check "ends ok" "ok" "$(jq -r .status <<< "$OUT")"
names_retry
check "exactly one session" "1" "$(lines "$DB/sessions")"
check "it is the session reported" "$ID" "$(jq -r .session_id <<< "$OUT")"
check "it holds the ticket" "$ID https://github.com/acme/api/issues/1" "$(cat "$DB/tickets")"
check "it holds the worktree" "$ID $WT" "$(cat "$DB/worktrees")"
check "it holds the agent" "$ID" "$(cat "$DB/agents")"

echo "== the request never reached crowd =="
run_setup never-arrived
check "ends ok" "ok" "$(jq -r .status <<< "$OUT")"
names_retry
check "exactly one session" "1" "$(lines "$DB/sessions")"
check "two requests, one key" "1" \
  "$(grep '^new-session' "$DB/log" | grep -o -- '--request-key .*' | sort -u | wc -l | tr -d ' ')"

echo "== a failed fetch (crow#1934) and a lost reply in one run are both named =="
run_setup fetch-fails-once reply-lost
check "ends ok" "ok" "$(jq -r .status <<< "$OUT")"
check "both retries, in order" '["git-fetch","new-session-reply-lost"]' "$(jq -c .retries <<< "$OUT")"
check "exactly one session" "1" "$(lines "$DB/sessions")"

echo "== an unrelated session with the same name isn't adopted =="
run_setup same-name reply-lost
check "ends ok" "ok" "$(jq -r .status <<< "$OUT")"
check "the session is this run's own" "00000000-0000-0000-0000-000000000002" "$(jq -r .session_id <<< "$OUT")"
check "the other one got no ticket" "0" "$(grep -c '^9999' "$DB/tickets")"

echo "== a refusal isn't retried =="
run_setup refused
check "exits non-zero" "1" "$STATUS"
check "step is new_session" "new_session" "$(jq -r .step <<< "$OUT")"
contains "says why" "$OUT" "The SDK runtime is off"
check "one new-session" "1" "$(count new-session)"
check "crowd isn't waited for" "0" "$(count find-session)"

echo "== the retry is refused =="
run_setup never-arrived refused
check "step is new_session" "new_session" "$(jq -r .step <<< "$OUT")"
contains "says why" "$OUT" "The SDK runtime is off"
names_retry

echo "== crowd stays unreachable =="
run_setup reply-lost down
check "exits non-zero" "1" "$STATUS"
check "step is new_session" "new_session" "$(jq -r .step <<< "$OUT")"
check "nothing was retried" "" "$(jq -r '.retries // empty' <<< "$OUT")"
check "one new-session" "1" "$(count new-session)"
contains "the message says how to find the session" "$(jq -r .message <<< "$OUT")" \
  "crow find-session --request-key $(awk '{ print $2 }' "$DB/sessions")"

echo "== the retry's reply is lost too =="
run_setup reply-lost reply-lost
check "step is new_session" "new_session" "$(jq -r .step <<< "$OUT")"
check "sent twice, not more" "2" "$(count new-session)"
check "still one session" "1" "$(lines "$DB/sessions")"
check "partial names it" "$ID" "$(jq -r .partial.session_id <<< "$OUT")"

echo "== an older crow CLI creates sessions as before =="
run_setup old-cli
check "exits zero" "0" "$STATUS"
check "ends ok" "ok" "$(jq -r .status <<< "$OUT")"
check "no retries reported" "" "$(jq -r '.retries // empty' <<< "$OUT")"
check "exactly one session" "1" "$(lines "$DB/sessions")"
run_setup old-cli reply-lost
check "its lost reply is an error" "new_session" "$(jq -r .step <<< "$OUT")"
check "and is never sent again" "1" "$(lines "$DB/sessions")"

echo "== an older crowd creates sessions as before =="
run_setup old-crowd
check "ends ok" "ok" "$(jq -r .status <<< "$OUT")"
check "exactly one session" "1" "$(lines "$DB/sessions")"
run_setup old-crowd reply-lost
check "its lost reply is an error" "new_session" "$(jq -r .step <<< "$OUT")"
check "nothing was retried" "" "$(jq -r '.retries // empty' <<< "$OUT")"
check "and is never sent again" "1" "$(lines "$DB/sessions")"
contains "the message says where to look" "$(jq -r .message <<< "$OUT")" "Look for 'api-1-x' in crow list-sessions"

echo
if [[ "$fail" -eq 0 ]]; then
  echo "All $pass checks passed."
else
  echo "$fail failed, $pass passed."
  exit 1
fi
