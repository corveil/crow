#!/usr/bin/env bash
# shellcheck disable=SC2034
# Unit tests for setup.sh's Grok Build 2.x ask-mode pin (CROW-1572):
# `grok_ask_mode_flag` reads `grok --version` and `launch_grok` puts
# `--permission-mode default` before `--` only on a 2.x unified build. A 1.x
# banner, an unreadable banner or a hang must leave today's launch line
# byte-for-byte. Mirrors GrokVersionProbeTests / GrokLaunchArgsTests in
# Packages/CrowGrok.
#
# Sources setup.sh (main is guarded) and stubs create_agent_terminal so
# launch_grok prints its launch line instead of calling `crow`.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETUP_SH="$SCRIPT_DIR/setup.sh"

pass=0; fail=0
check() { # check <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    pass=$((pass+1)); echo "  ok: $1"
  else
    fail=$((fail+1)); echo "  FAIL: $1"; echo "    expected: [$2]"; echo "    actual:   [$3]"
  fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crow-1572-grok-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# shellcheck disable=SC1090
source "$SETUP_SH"

# fake_grok <name> <banner> → path of an executable that prints <banner> for --version.
fake_grok() {
  local path="$TMP/$1"
  printf '#!/bin/sh\nprintf "%%s\\n" "%s"\n' "$2" > "$path"
  chmod +x "$path"
  printf '%s' "$path"
}

V2=$(fake_grok grok2 "grok 2.0.7 (11c359439e88, public 1.0.98) [unified]")
V205=$(fake_grok grok205 "grok 2.0.5 (abc) [unified]")
V1=$(fake_grok grok1 "grok 1.0.98 (11c359439e88)")
V1S=$(fake_grok grok1s "grok 1.0.67 (2fe064390d07) [stable]")
PRE=$(fake_grok grokpre "grok 2.0.0-alpha.3")
JUNK=$(fake_grok grokjunk "Grok CLI v-next")
HANG="$TMP/grokhang"
printf '#!/bin/sh\nexec sleep 30\n' > "$HANG"; chmod +x "$HANG"

echo "== grok_ask_mode_flag =="
check "2.0.7 unified pins ask" " --permission-mode default" "$(grok_ask_mode_flag "$V2")"
check "2.0.5 unified pins ask" " --permission-mode default" "$(grok_ask_mode_flag "$V205")"
check "1.0.98 legacy unchanged" "" "$(grok_ask_mode_flag "$V1")"
check "1.0.67 stable unchanged" "" "$(grok_ask_mode_flag "$V1S")"
check "2.0.0 pre-release unchanged" "" "$(grok_ask_mode_flag "$PRE")"
check "unreadable banner unchanged" "" "$(grok_ask_mode_flag "$JUNK")"
check "missing binary unchanged" "" "$(grok_ask_mode_flag "$TMP/nope")"
start=$SECONDS
check "hanging binary unchanged" "" "$(grok_ask_mode_flag "$HANG")"
elapsed=$((SECONDS - start))
check "hanging binary is bounded (<=5s, got ${elapsed}s)" "yes" "$([[ $elapsed -le 5 ]] && echo yes || echo no)"

echo "== launch_grok =="
create_agent_terminal() { printf '%s' "$2"; }
WORKTREE_PATH="$TMP/wt"
PROMPT="$TMP/prompt.md"
printf 'do the ticket\n' > "$PROMPT"
q() { posix_quote "$1"; }

check "1.x seed is today's line" \
  "cd $(q "$WORKTREE_PATH") && $(eval_prompt_launch "$(q "$V1") --" "$PROMPT")" \
  "$(launch_grok "$PROMPT" "$V1" 2>/dev/null)"
check "2.x seed puts the ask flag before --" \
  "cd $(q "$WORKTREE_PATH") && $(eval_prompt_launch "$(q "$V2") --permission-mode default --" "$PROMPT")" \
  "$(launch_grok "$PROMPT" "$V2" 2>/dev/null)"

BIG="$TMP/big.md"
head -c 131073 /dev/zero | tr '\0' 'a' > "$BIG"
check "1.x >128KiB fallback is today's chain" \
  "cd $(q "$WORKTREE_PATH") && { $(q "$V1") --prompt-file $(q "$BIG"); $(q "$V1") -c; }" \
  "$(launch_grok "$BIG" "$V1" 2>/dev/null)"
check "2.x >128KiB fallback pins ask on both legs" \
  "cd $(q "$WORKTREE_PATH") && { $(q "$V2") --permission-mode default --prompt-file $(q "$BIG"); $(q "$V2") --permission-mode default -c; }" \
  "$(launch_grok "$BIG" "$V2" 2>/dev/null)"

echo
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
