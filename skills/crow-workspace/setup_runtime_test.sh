#!/usr/bin/env bash
# shellcheck disable=SC2034
# Unit tests for setup.sh's runtime choice (#1622): `--runtime terminal|sdk`,
# the argv `crow new-session` gets, the SDK launch through `crow start-agent`
# (no managed terminal), and the `runtime` field of the result.
#
# Sources setup.sh (sourcing is side-effect free thanks to the BASH_SOURCE
# guard at the bottom) and drives parse_args / create_session / launch_agent /
# emit_result against a fake `crow` that records argv.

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
not_contains() { # not_contains <description> <haystack> <needle>
  if [[ "$2" != *"$3"* ]]; then
    pass=$((pass+1)); echo "  ok: $1"
  else
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    [$2] should NOT contain [$3]"
  fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1622-runtime-test.XXXXXX")
# A setup.sh function that dies in this shell (the terminal runs keep
# launch_agent here, since emit_result reads TERMINAL_ID) ends the script:
# say so rather than stop without a summary.
finished=false
on_exit() {
  rm -rf "$TMP"
  if [[ "$finished" != true ]]; then
    echo "FAIL: a setup.sh step exited the test early ($fail failed, $pass passed before it)."
    exit 1
  fi
}
trap on_exit EXIT

# shellcheck disable=SC1090
source "$SETUP_SH"

SID="11112222-3333-4444-5555-666677778888"
TID="99998888-7777-6666-5555-444433332222"
DEV="$TMP/dev"
mkdir -p "$DEV/.claude/prompts"

CROW_LOG="$TMP/crow.log"
FAKE_CROW="$TMP/fake-crow"
cat > "$FAKE_CROW" <<'SH'
#!/usr/bin/env bash
# argv[1] is the subcommand. Log every invocation, then answer from
# CROW_FAKE_* env.
printf '%s\n' "$*" >> "${CROW_LOG:?}"
case "$1" in
  new-session)
    # The caller `crow new-session` names as from_session (crow#1820).
    printf '%s\n' "${CROW_SESSION_ID-<unset>}" > "${CROW_LOG:?}.caller"
    printf '{\n  "agent_kind" : "%s",\n  "agent_runtime" : "%s",\n  "name" : "x",\n  "session_id" : "%s"\n}\n' \
      "${CROW_FAKE_AGENT_KIND:-claude-code}" "${CROW_FAKE_RUNTIME:-terminal}" "$CROW_FAKE_SID"
    ;;
  get-session)
    if [[ "${CROW_FAKE_GET_SESSION:-ok}" == fail ]]; then
      echo "daemon unreachable" >&2
      exit 1
    fi
    printf '{\n  "agent_kind" : "%s",\n  "agent_runtime" : "%s",\n  "id" : "%s"\n}\n' \
      "${CROW_FAKE_AGENT_KIND:-claude-code}" "${CROW_FAKE_RUNTIME:-terminal}" "$CROW_FAKE_SID"
    ;;
  start-agent)
    if [[ "${CROW_FAKE_START_AGENT:-ok}" == fail ]]; then
      echo "Error: Session x's SDK runtime didn't start in 60 s: the runner didn't report ready." >&2
      exit 1
    fi
    printf '{"session_id":"%s","agent_runtime":"sdk","conversation_id":null}\n' "$CROW_FAKE_SID"
    ;;
  new-terminal)
    printf '{"terminal_id":"%s"}\n' "$CROW_FAKE_TID"
    ;;
  list-terminals)
    printf '{"terminals":[{"id":"%s","readiness":"agentLaunched"}]}\n' "$CROW_FAKE_TID"
    ;;
  list-worktrees)
    echo '{"worktrees":[{"id":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","repo":"crow","path":"/wt","branch":"feature/x","primary":true}]}'
    ;;
  add-worktree|add-link|set-ticket|select-session)
    echo '{"ok":true}'
    ;;
  gateway)
    printf '{\n  "base_url" : "",\n  "gateway_set" : %s\n}\n' "${CROW_FAKE_GATEWAY:-false}"
    ;;
  agents)
    [[ "${CROW_FAKE_AGENTS:-ok}" == ok ]] || { echo "unknown verb" >&2; exit 1; }
    case "$2" in
      list)
        printf '{\n  "effective" : {\n    "work" : "claude-code"\n  },\n  "sdk_runtime" : {\n    "by_kind" : {\n      "work" : "sdk"\n    },\n    "effective" : {\n      "review" : "terminal",\n      "work" : "%s"\n    },\n    "enabled" : %s\n  }\n}\n' \
          "${CROW_FAKE_WORK_RUNTIME:-sdk}" "${CROW_FAKE_SDK_ON:-true}"
        ;;
      runtime-status)
        printf '{\n  "bundle" : {\n    "harnesses" : [\n      "claude"\n    ]\n  },\n  "harnesses" : {\n    "antigravity" : %s,\n    "claude" : true\n  }\n}\n' "${CROW_FAKE_HOST:-true}"
        ;;
    esac
    ;;
  *)
    echo "unexpected crow subcommand: $1" >&2
    exit 1
    ;;
esac
SH
chmod +x "$FAKE_CROW"
CROW_FAKE_SID="$SID"
CROW_FAKE_TID="$TID"
export CROW_LOG CROW_FAKE_SID CROW_FAKE_TID

# The required arguments, as the skill passes them.
REQUIRED=(--dev-root "$DEV" --workspace RadiusMethod --repo crow --repo-path "$TMP/repo"
  --slug 1622-sdk --branch feature/crow-1622 --worktree-path "$TMP/wt"
  --session-name crow-1622-test --provider github --cli gh)

# Fresh globals for one setup.sh run, then parse_args with the given flags.
# parse_args runs in this shell, so a die would end the test: callers that
# expect one use `expect_parse_death` instead.
reset_run() {
  : > "$CROW_LOG"
  DEV_ROOT=""; WORKSPACE=""; REPO=""; REPO_PATH=""; SLUG=""; BRANCH=""; WORKTREE_PATH=""
  SESSION_NAME=""; PROVIDER=""; CLI_TOOL=""; PROMPT_CONTENT=""; CLAUDE_BINARY=""; AGENT_BINARY=""
  AGENT_KIND=""; SESSION_ID=""; PRIMARY=false; SKIP_LAUNCH=false; EXPLORE=false
  RUNTIME=""; SESSION_RUNTIME=""; TERMINAL_ID=""; TICKET_URL=""; PR_URL=""; PR_NUMBER=""
  SDK_AGENT_KIND=""; SESSION_AGENT_KIND=""
  WS_GATEWAY_RESOLVED=false; WS_HAS_GATEWAY=false
  CROW_FAKE_RUNTIME=terminal; CROW_FAKE_START_AGENT=ok; CROW_FAKE_GET_SESSION=ok; CROW_FAKE_AGENT_KIND=claude-code
  export CROW_FAKE_RUNTIME CROW_FAKE_START_AGENT CROW_FAKE_GET_SESSION CROW_FAKE_AGENT_KIND
  rm -f "$DEV/.claude/config.json" "$DEV/.claude/prompts/crow-prompt-crow-1622-test.md"
  parse_args "${REQUIRED[@]}" "$@"
  CROW_BIN="$FAKE_CROW"
}

expect_parse_death() { # expect_parse_death <description> <message needle> <flags…>
  local description="$1" needle="$2"; shift 2
  : > "$CROW_LOG"
  local out status
  out=$(CROW_BIN="$FAKE_CROW"; parse_args "${REQUIRED[@]}" "$@" 2>&1)
  status=$?
  check "$description: exits non-zero" "1" "$status"
  contains "$description: step is parse_args" "$out" '"step":"parse_args"'
  contains "$description: says why" "$out" "$needle"
  check "$description: no crow call" "" "$(cat "$CROW_LOG")"
}

# A prompt the skill wrote, copied into place the way write_prompt does.
write_test_prompt() {
  PROMPT_CONTENT="$TMP/prompt-src.md"
  printf 'Work on #1622.\n' > "$PROMPT_CONTENT"
  write_prompt 2>/dev/null
}

prompt_dest() { echo "$DEV/.claude/prompts/crow-prompt-crow-1622-test.md"; }

# Without the request key, random per run (setup_lost_reply_test.sh covers it).
new_session_line() { grep '^new-session' "$CROW_LOG" | sed -E 's/ --request-key [0-9A-Fa-f-]{36}//'; }

echo "== --runtime sdk: new-session asks for sdk + claude-code, start-agent gets the prompt, no terminal =="
reset_run --runtime sdk
CROW_FAKE_RUNTIME=sdk   # what crowd answers
create_session >/dev/null 2>&1
check "new-session argv" "new-session --name crow-1622-test --runtime sdk --agent claude-code" "$(new_session_line)"
check "session runtime read from new-session" "sdk" "$SESSION_RUNTIME"
write_test_prompt
launch_out=$(launch_agent 2>&1)
launch_status=$?
check "launch_agent succeeds" "0" "$launch_status"
contains "start-agent called with the prompt file" "$(cat "$CROW_LOG")" "start-agent --session $SID --prompt-file $(prompt_dest)"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"
not_contains "no list-terminals poll" "$(cat "$CROW_LOG")" "list-terminals"
not_contains "the prompt text is not in argv" "$(cat "$CROW_LOG")" "Work on #1622"
not_contains "no error JSON" "$launch_out" '"status":"error"'

echo "== --runtime sdk result JSON: runtime sdk, no terminal_id =="
result=$(emit_result 2>/dev/null)
contains "runtime is sdk" "$result" '"runtime":"sdk"'
not_contains "no terminal_id" "$result" "terminal_id"
contains "session id" "$result" "\"session_id\":\"$SID\""

echo "== --runtime sdk without a prompt: start-agent without --prompt-file =="
reset_run --runtime sdk
CROW_FAKE_RUNTIME=sdk
create_session >/dev/null 2>&1
(launch_agent) >/dev/null 2>&1
noprompt_status=$?
check "launch_agent succeeds" "0" "$noprompt_status"
check "start-agent argv" "start-agent --session $SID" "$(grep '^start-agent' "$CROW_LOG")"

echo "== --runtime sdk with Codex (crow#1872): new-session asks for sdk + codex, start-agent, no terminal =="
reset_run --runtime sdk --agent-kind codex
CROW_FAKE_RUNTIME=sdk; CROW_FAKE_AGENT_KIND=codex
create_session >/dev/null 2>&1
check "new-session argv" "new-session --name crow-1622-test --runtime sdk --agent codex" "$(new_session_line)"
check "session agent read from new-session" "codex" "$SESSION_AGENT_KIND"
write_test_prompt
codex_out=$( (launch_agent) 2>&1 )
codex_status=$?
check "launch_agent succeeds" "0" "$codex_status"
contains "start-agent called with the prompt file" "$(cat "$CROW_LOG")" "start-agent --session $SID --prompt-file $(prompt_dest)"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"
contains "the log names Codex" "$codex_out" "Starting OpenAI Codex on the SDK runtime"
contains "result says sdk" "$(emit_result 2>/dev/null)" '"runtime":"sdk"'

echo "== --runtime sdk with OpenCode (crow#2037): new-session asks for sdk + opencode, start-agent, no terminal =="
reset_run --runtime sdk --agent-kind opencode
CROW_FAKE_RUNTIME=sdk; CROW_FAKE_AGENT_KIND=opencode
create_session >/dev/null 2>&1
check "new-session argv" "new-session --name crow-1622-test --runtime sdk --agent opencode" "$(new_session_line)"
check "session agent read from new-session" "opencode" "$SESSION_AGENT_KIND"
write_test_prompt
opencode_out=$( (launch_agent) 2>&1 )
opencode_status=$?
check "launch_agent succeeds" "0" "$opencode_status"
contains "start-agent called with the prompt file" "$(cat "$CROW_LOG")" "start-agent --session $SID --prompt-file $(prompt_dest)"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"
contains "the log names OpenCode" "$opencode_out" "Starting OpenCode on the SDK runtime"
contains "result says sdk" "$(emit_result 2>/dev/null)" '"runtime":"sdk"'

echo "== --runtime sdk with Grok Build (crow#2042): new-session asks for sdk + grok, start-agent, no terminal =="
reset_run --runtime sdk --agent-kind grok
CROW_FAKE_RUNTIME=sdk; CROW_FAKE_AGENT_KIND=grok
create_session >/dev/null 2>&1
check "new-session argv" "new-session --name crow-1622-test --runtime sdk --agent grok" "$(new_session_line)"
check "session agent read from new-session" "grok" "$SESSION_AGENT_KIND"
write_test_prompt
grok_out=$( (launch_agent) 2>&1 )
grok_status=$?
check "launch_agent succeeds" "0" "$grok_status"
contains "start-agent called with the prompt file" "$(cat "$CROW_LOG")" "start-agent --session $SID --prompt-file $(prompt_dest)"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"
contains "the log names Grok Build" "$grok_out" "Starting Grok Build on the SDK runtime"
contains "result says sdk" "$(emit_result 2>/dev/null)" '"runtime":"sdk"'

echo "== --runtime sdk with Antigravity (crow#2044): new-session asks for sdk + antigravity, start-agent, no terminal =="
reset_run --runtime sdk --agent-kind antigravity
CROW_FAKE_RUNTIME=sdk; CROW_FAKE_AGENT_KIND=antigravity
create_session >/dev/null 2>&1
check "new-session argv" "new-session --name crow-1622-test --runtime sdk --agent antigravity" "$(new_session_line)"
check "session agent read from new-session" "antigravity" "$SESSION_AGENT_KIND"
write_test_prompt
antigravity_out=$( (launch_agent) 2>&1 )
antigravity_status=$?
check "launch_agent succeeds" "0" "$antigravity_status"
contains "start-agent called with the prompt file" "$(cat "$CROW_LOG")" "start-agent --session $SID --prompt-file $(prompt_dest)"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"
contains "the log names Antigravity" "$antigravity_out" "Starting Antigravity on the SDK runtime"
contains "result says sdk" "$(emit_result 2>/dev/null)" '"runtime":"sdk"'

echo "== Antigravity by the configured default (crow#2044): sdk starts, terminal is refused with the way out =="
reset_run --agent-kind antigravity
CROW_FAKE_RUNTIME=sdk; CROW_FAKE_AGENT_KIND=antigravity
create_session >/dev/null 2>&1
check "new-session names the agent, no runtime" "new-session --name crow-1622-test --agent antigravity" "$(new_session_line)"
write_test_prompt
(launch_agent) >/dev/null 2>&1
check "launch_agent succeeds on sdk" "0" "$?"
reset_run --agent-kind antigravity
CROW_FAKE_RUNTIME=terminal; CROW_FAKE_AGENT_KIND=antigravity
create_session >/dev/null 2>&1
write_test_prompt
terminal_out=$( (launch_agent) 2>&1 )
check "launch_agent refuses a terminal" "1" "$?"
contains "and says how to start it" "$terminal_out" "Antigravity starts on the SDK runtime only: pass --runtime sdk"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"

echo "== Antigravity that can't start is refused before anything is created (crow#2044) =="
# main, with each step that creates something replaced by a line that says it ran.
run_main() { # run_main <CROW_FAKE_…=…>… -- <flags…>
  (
    while [[ "$1" != "--" ]]; do export "${1?}"; shift; done
    shift
    preflight() { CROW_BIN="$FAKE_CROW"; }
    validate_worktree_path() { :; }
    setup_worktree() { echo "ran setup_worktree"; }
    create_session() { echo "ran create_session"; }
    start_housekeeping() { echo "ran start_housekeeping"; }
    for step in write_settings_local install_commit_hook write_prompt launch_agent finish_housekeeping emit_result; do
      eval "$step() { :; }"
    done
    main "${REQUIRED[@]}" "$@"
  ) 2>&1
}
expect_early_refusal() { # expect_early_refusal <description> <message needle> <CROW_FAKE_…>… -- <flags…>
  local description="$1" needle="$2" out status; shift 2
  out=$(run_main "$@"); status=$?
  check "$description: exits non-zero" "1" "$status"
  contains "$description: step" "$out" '"step":"check_antigravity"'
  contains "$description: says why" "$out" "$needle"
  not_contains "$description: nothing created" "$out" "ran "
}
expect_no_refusal() { # expect_no_refusal <description> <CROW_FAKE_…>… -- <flags…>
  local description="$1" out status; shift
  out=$(run_main "$@"); status=$?
  check "$description: exits zero" "0" "$status"
  contains "$description: goes on" "$out" "ran setup_worktree"
}
reset_run
expect_early_refusal "the SDK runtime is off" "that is off: turn it on" CROW_FAKE_SDK_ON=false CROW_FAKE_WORK_RUNTIME=terminal -- --agent-kind antigravity
expect_early_refusal "off, with --runtime sdk" "that is off: turn it on" CROW_FAKE_SDK_ON=false CROW_FAKE_WORK_RUNTIME=terminal -- --agent-kind antigravity --runtime sdk
expect_early_refusal "a terminal is the default" "pass --runtime sdk" CROW_FAKE_WORK_RUNTIME=terminal -- --agent-kind antigravity
expect_early_refusal "this host can't start it" "crow agents runtime-status says why" CROW_FAKE_HOST=false -- --agent-kind antigravity
expect_early_refusal "a workspace with a gateway" "through a gateway" CROW_FAKE_GATEWAY=true -- --agent-kind antigravity --runtime sdk
expect_early_refusal "an existing terminal session" "Antigravity starts on the SDK runtime only" CROW_FAKE_RUNTIME=terminal -- --session-id "$SID" --agent-kind antigravity
expect_early_refusal "an existing session, with a gateway" "through a gateway" CROW_FAKE_RUNTIME=sdk CROW_FAKE_AGENT_KIND=antigravity CROW_FAKE_GATEWAY=true -- --session-id "$SID"
printf '{"agentsByKind":{"work":"antigravity"}}\n' > "$DEV/.claude/config.json"
expect_early_refusal "the config's work agent" "pass --runtime sdk" CROW_FAKE_WORK_RUNTIME=terminal --
rm -f "$DEV/.claude/config.json"
expect_no_refusal "on the SDK" -- --agent-kind antigravity
expect_no_refusal "--runtime sdk over a terminal default" CROW_FAKE_WORK_RUNTIME=terminal -- --agent-kind antigravity --runtime sdk
expect_no_refusal "an existing SDK session" CROW_FAKE_RUNTIME=sdk CROW_FAKE_AGENT_KIND=antigravity -- --session-id "$SID"
expect_no_refusal "a crowd that doesn't say" CROW_FAKE_AGENTS=fail -- --agent-kind antigravity
expect_no_refusal "--skip-launch" CROW_FAKE_WORK_RUNTIME=terminal -- --agent-kind antigravity --skip-launch
expect_no_refusal "another agent" CROW_FAKE_WORK_RUNTIME=terminal CROW_FAKE_GATEWAY=true -- --agent-kind grok
: > "$CROW_LOG"; run_main -- --agent-kind grok >/dev/null
check "another agent: crowd isn't asked" "" "$(cat "$CROW_LOG")"

echo "== --runtime sdk with the config's work agent codex =="
mkdir -p "$DEV/.claude"
reset_run
printf '{"agentsByKind":{"work":"codex"}}\n' > "$DEV/.claude/config.json"
parse_args "${REQUIRED[@]}" --runtime sdk >/dev/null 2>&1
check "the SDK agent comes from the config" "codex" "$SDK_AGENT_KIND"
CROW_BIN="$FAKE_CROW"; CROW_FAKE_RUNTIME=sdk; CROW_FAKE_AGENT_KIND=codex
create_session >/dev/null 2>&1
check "new-session argv" "new-session --name crow-1622-test --runtime sdk --agent codex" "$(new_session_line)"
rm -f "$DEV/.claude/config.json"

echo "== Codex by the configured default (no --runtime): the SDK path =="
reset_run --agent-kind codex
CROW_FAKE_RUNTIME=sdk; CROW_FAKE_AGENT_KIND=codex
create_session >/dev/null 2>&1
check "new-session argv as before" "new-session --name crow-1622-test --agent codex" "$(new_session_line)"
write_test_prompt
default_codex_out=$( (launch_agent) 2>&1 )
check "launch_agent succeeds" "0" "$?"
contains "start-agent called" "$(cat "$CROW_LOG")" "start-agent --session $SID --prompt-file $(prompt_dest)"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"
contains "the log names Codex" "$default_codex_out" "OpenAI Codex started on the SDK runtime"

echo "== an existing Codex SDK session (--session-id): the agent comes from get-session =="
reset_run --session-id "$SID"
CROW_FAKE_RUNTIME=sdk; CROW_FAKE_AGENT_KIND=codex
SESSION_ID="$SID"
existing_out=$( (launch_agent) 2>&1 )
check "launch_agent succeeds" "0" "$?"
contains "the log names Codex" "$existing_out" "Starting OpenAI Codex on the SDK runtime"

echo "== --runtime sdk refusals at parse_args, before new-session =="
expect_parse_death "--agent-kind cursor" "runs Claude Code, Codex, OpenCode, Grok Build and Antigravity only; the agent kind is cursor" --runtime sdk --agent-kind cursor
expect_parse_death "--agent-kind muse" "runs Claude Code, Codex, OpenCode, Grok Build and Antigravity only" --runtime sdk --agent-kind muse
expect_parse_death "--agent-kind antigravity with --agent-binary" "no --agent-binary" --runtime sdk --agent-kind antigravity --agent-binary /opt/agy
expect_parse_death "--agent-kind antigravity --runtime terminal" "Antigravity starts on the SDK runtime only" --runtime terminal --agent-kind antigravity
expect_parse_death "--agent-kind grok with --agent-binary" "no --agent-binary" --runtime sdk --agent-kind grok --agent-binary /opt/grok
expect_parse_death "--agent-kind opencode with --agent-binary" "no --agent-binary" --runtime sdk --agent-kind opencode --agent-binary /opt/opencode
expect_parse_death "--agent-kind codex with --agent-binary" "no --agent-binary" --runtime sdk --agent-kind codex --agent-binary /opt/codex
mkdir -p "$DEV/.claude"
printf '{"agentsByKind":{"work":"cursor"}}\n' > "$DEV/.claude/config.json"
expect_parse_death "config's work agent is cursor" "the agent kind is cursor" --runtime sdk
rm -f "$DEV/.claude/config.json"
expect_parse_death "--agent-binary" "no --agent-binary" --runtime sdk --agent-binary /opt/claude
expect_parse_death "--claude-binary" "no --agent-binary or --claude-binary" --runtime sdk --claude-binary /opt/claude
expect_parse_death "an unknown runtime" "Unknown --runtime: tmux" --runtime tmux
# The explicit flag wins over the config for the check too.
printf '{"agentsByKind":{"work":"cursor"}}\n' > "$DEV/.claude/config.json"
flag_ok=$( (parse_args "${REQUIRED[@]}" --runtime sdk --agent-kind claude-code >/dev/null 2>&1 && echo ok) )
check "--agent-kind claude-code passes over a cursor config" "ok" "$flag_ok"
rm -f "$DEV/.claude/config.json"

echo "== no --runtime, crowd picks sdk (the configured default): the SDK path =="
reset_run
CROW_FAKE_RUNTIME=sdk
create_session >/dev/null 2>&1
check "new-session argv as before" "new-session --name crow-1622-test" "$(new_session_line)"
write_test_prompt
(launch_agent) >/dev/null 2>&1
default_status=$?
check "launch_agent succeeds" "0" "$default_status"
contains "start-agent called" "$(cat "$CROW_LOG")" "start-agent --session $SID --prompt-file $(prompt_dest)"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"
contains "result says sdk" "$(emit_result 2>/dev/null)" '"runtime":"sdk"'

echo "== sdk by the config default: an ignored binary override and remote control are logged =="
reset_run --claude-binary /opt/claude
CROW_FAKE_RUNTIME=sdk
printf '{"remoteControlEnabled": true}\n' > "$DEV/.claude/config.json"
create_session >/dev/null 2>&1
ignored_out=$( (launch_agent) 2>&1 >/dev/null )
contains "the binary override is reported as ignored" "$ignored_out" "WARNING: --agent-binary / --claude-binary ignored"
contains "remote control is reported as not applied" "$ignored_out" "Remote control (--rc) is not applied"
contains "start-agent still called" "$(cat "$CROW_LOG")" "start-agent --session $SID"
not_contains "no --rc anywhere" "$(cat "$CROW_LOG")" "--rc"
rm -f "$DEV/.claude/config.json"

echo "== --agent-kind without --runtime: crowd sees the real harness =="
reset_run --agent-kind codex
create_session >/dev/null 2>&1
check "new-session gets --agent" "new-session --name crow-1622-test --agent codex" "$(new_session_line)"

echo "== --runtime terminal: same launch as with no runtime =="
reset_run --agent-binary /fake/claude
create_session >/dev/null 2>&1
write_test_prompt
launch_agent >/dev/null 2>&1
baseline_terminal=$(grep '^new-terminal' "$CROW_LOG")
baseline_result=$(emit_result 2>/dev/null)

reset_run --runtime terminal --agent-binary /fake/claude
create_session >/dev/null 2>&1
check "new-session asks for terminal" "new-session --name crow-1622-test --runtime terminal" "$(new_session_line)"
write_test_prompt
launch_agent >/dev/null 2>&1
terminal_status=$?
check "launch_agent succeeds" "0" "$terminal_status"
check "new-terminal argv is unchanged" "$baseline_terminal" "$(grep '^new-terminal' "$CROW_LOG")"
contains "the terminal launch runs claude in plan mode" "$baseline_terminal" "/fake/claude --permission-mode plan"
not_contains "no start-agent" "$(cat "$CROW_LOG")" "start-agent"
terminal_result=$(emit_result 2>/dev/null)
contains "result says terminal" "$terminal_result" '"runtime":"terminal"'
contains "result has the terminal id" "$terminal_result" "\"terminal_id\": \"$TID\""
check "result is the same as with no runtime" "$baseline_result" "$terminal_result"

echo "== a failing start-agent dies with step launch_agent =="
reset_run --runtime sdk
CROW_FAKE_RUNTIME=sdk
create_session >/dev/null 2>&1
write_test_prompt
CROW_FAKE_START_AGENT=fail
export CROW_FAKE_START_AGENT
fail_out=$(launch_agent 2>&1)
fail_status=$?
check "launch_agent exits non-zero" "1" "$fail_status"
contains "JSON step is launch_agent" "$fail_out" '"step":"launch_agent"'
contains "crowd's error is in the message" "$fail_out" "didn't start in 60 s"
contains "partial session_id present" "$fail_out" "$SID"
not_contains "no terminal fallback" "$(cat "$CROW_LOG")" "new-terminal"

echo "== an existing session (--session-id): its runtime comes from get-session =="
reset_run --session-id "$SID"
CROW_FAKE_RUNTIME=sdk
create_session >/dev/null 2>&1
not_contains "no new-session" "$(cat "$CROW_LOG")" "new-session"
(launch_agent) >/dev/null 2>&1
existing_status=$?
check "launch_agent succeeds" "0" "$existing_status"
contains "get-session asked" "$(cat "$CROW_LOG")" "get-session --session $SID"
contains "start-agent called" "$(cat "$CROW_LOG")" "start-agent --session $SID"
not_contains "no new-terminal" "$(cat "$CROW_LOG")" "new-terminal"

reset_run --session-id "$SID"
CROW_FAKE_GET_SESSION=fail
export CROW_FAKE_GET_SESSION
create_session >/dev/null 2>&1
unknown_out=$(launch_agent 2>&1)
unknown_status=$?
check "an unreadable runtime fails the launch" "1" "$unknown_status"
contains "step is launch_agent" "$unknown_out" '"step":"launch_agent"'
not_contains "no guess at a terminal" "$(cat "$CROW_LOG")" "new-terminal"
not_contains "no start-agent either" "$(cat "$CROW_LOG")" "start-agent"

echo "== lineage (crow#1820): new-session runs with the caller's CROW_SESSION_ID =="
reset_run
MANAGER="00000000-0000-0000-0000-000000000000"
(export CROW_SESSION_ID="$MANAGER"; create_session >/dev/null 2>&1)
check "the Manager that ran setup.sh is the caller" "$MANAGER" "$(cat "$CROW_LOG.caller")"
reset_run
(unset CROW_SESSION_ID; create_session >/dev/null 2>&1)
check "outside a Crow session there is none" "<unset>" "$(cat "$CROW_LOG.caller")"

echo "== --skip-launch: nothing starts, the result still names the runtime =="
reset_run --runtime sdk --skip-launch
CROW_FAKE_RUNTIME=sdk
create_session >/dev/null 2>&1
(launch_agent) >/dev/null 2>&1
not_contains "no start-agent" "$(cat "$CROW_LOG")" "start-agent"
contains "result says sdk" "$(emit_result 2>/dev/null)" '"runtime":"sdk"'

echo
finished=true
if [[ "$fail" -eq 0 ]]; then
  echo "All $pass checks passed."
  exit 0
else
  echo "$fail failed, $pass passed."
  exit 1
fi
