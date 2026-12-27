#!/usr/bin/env bash
# shellcheck disable=SC2034
# Unit tests for the Crow skills a terminal launch hands its session
# (crow#1989): `--plugin-dir` for Claude Code, the plugin override for Codex,
# and today's launch line when the skills aren't installed. SETUP_SH picks the
# copy to test. Temp folders only: HOME and CODEX_HOME are under $TMP.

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

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1989-skills-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" CODEX_HOME="$TMP/codex"

# shellcheck disable=SC1090
source "$SETUP_SH"
set +e
DEV_ROOT="$TMP/dev root"
WORKTREE_PATH="$TMP"
WORKSPACE="Acme"
SESSION_NAME="s"
mkdir -p "$DEV_ROOT/.claude" "$HOME" "$CODEX_HOME"
printf 'do the "thing" for $5' > "$TMP/prompt.md"
create_agent_terminal() { printf '%s' "$2"; }

# argv <launch line>: what the agent is run with, one argument a line. The
# binary is a script that prints them, run by the line itself.
BIN="$TMP/agent"
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$BIN"; chmod +x "$BIN"
argv() { bash -c "$1"; }

echo "== not installed =="
check "Claude Code gets no plugin" "" "$(claude_skills_args)"
check "Codex gets no override" "" "$(codex_skills_override)"
line=$(launch_claude_code "$TMP/prompt.md" "$BIN" 2>/dev/null)
check "Claude Code starts as before" $'--permission-mode\nplan\ndo the "thing" for $5' "$(argv "$line")"

echo "== installed =="
PLUGIN="$DEV_ROOT/.claude/session-plugin"
CACHE="$CODEX_HOME/plugins/cache/crow-sessions/crow/local"
mkdir -p "$PLUGIN/.claude-plugin" "$CACHE/.claude-plugin"
echo '{"name":"crow"}' | tee "$PLUGIN/.claude-plugin/plugin.json" > "$CACHE/.claude-plugin/plugin.json"
line=$(launch_claude_code "$TMP/prompt.md" "$BIN" 2>/dev/null)
check "Claude Code gets the plugin, its path whole, and the prompt last" \
  "--plugin-dir"$'\n'"$PLUGIN"$'\n--permission-mode\nplan\ndo the "thing" for $5' "$(argv "$line")"
line=$(launch_codex "$TMP/prompt.md" "$BIN" 2>/dev/null)
check "Codex turns the plugin on, before its own flags and the prompt" \
  $'-c\nplugins.crow@crow-sessions.enabled=true\n--no-alt-screen\ndo the "thing" for $5' "$(argv "$line" | tail -4)"

echo
echo "passed: $pass, failed: $fail"
[[ "$fail" -eq 0 ]]
