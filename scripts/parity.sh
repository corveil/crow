#!/usr/bin/env bash
# The source-level drift gates behind `make parity`: run the ones whose files
# changed, several at a time.
#
#   scripts/parity.sh               every gate, skipping unchanged ones
#   scripts/parity.sh --fresh       every gate, skipping nothing
#   scripts/parity.sh queue diag    only gates whose name or command contains
#                                   one of the words
#   scripts/parity.sh --list        the gates and their input files
#
# Why it skips. The skill suites launch tens of thousands of short processes
# (jq, git, a fake gh). On a Mac with an endpoint scanner each launch waits 15
# to 150 ms to be checked, and the checks queue machine-wide, so the suites took
# 3 to 13 minutes, nearly all of it waiting. Most changes touch no skill, so
# most runs re-tested files that had already passed. A gate that passed is
# therefore not run again until one of its inputs, its command, or a tool it
# uses changes, or the pass is a week old.
#
# Passes are kept in the clone's own .git folder, so every worktree of a clone
# shares them. CI never skips: with CI set, every gate runs.
#
# Inputs. Each gate below lists the files it reads. A gate with inputs runs in a
# temporary folder that holds only those files, so a suite that starts to need
# another file fails here until the file is listed, instead of passing on a
# stale result. (A suite that guards a read with `[[ -f … ]]` skips that check
# instead: list such a file too.) A gate with `-` reads the whole tree, is quick,
# and always runs.
#
# Every gate runs even when one fails. A passing gate prints one line; a failing
# gate's whole output comes last, so `| tail` still shows it.
#
#   PARITY_JOBS     gates at once (default: half the CPUs, at least 2)
#   PARITY_VERBOSE  1 prints the output of passing gates too
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELF="$ROOT_DIR/scripts/parity.sh"
MAX_AGE_DAYS=7

# name | inputs (files or folders, space-separated) | command. The slowest come
# first: a long gate started last would run on alone after the others are done.
gates() {
  if [[ -n "${PARITY_GATES_FILE:-}" ]]; then cat "$PARITY_GATES_FILE"; return; fi # parity_test.sh
  cat <<'GATES'
crow-release cases / card / merge / tally / ops checks (crow#2020)|skills/crow-release|bash skills/crow-release/tests_test.sh
crow-release facts / write-ups / build / read-back / adopt / state (crow#2020)|skills/crow-release|bash skills/crow-release/release_test.sh
crow-backlog-brief scope / compose / card format / publish guards (CROW-1367)|skills/crow-backlog-brief|bash skills/crow-backlog-brief/brief_test.sh
crow-diagnose source / dupes / ticket-standard check / filing (CROW-1415)|skills/crow-diagnose docs/ticket-standard.md|bash skills/crow-diagnose/diagnose_test.sh
decision-page record plan: what reaches Corveil, idempotency, skips (#1713)|skills/crow-decision-pages|bash skills/crow-decision-pages/record_test.sh
my-follow-ups page: collect / build / readback / state (#1711)|skills/my-follow-ups|bash skills/my-follow-ups/intake_test.sh
crow-control-room page build from the page registry (CROW-1712)|skills/crow-control-room skills/crow-decision-pages|bash skills/crow-control-room/control_room_test.sh
crow-cascade-epic wave planner / merge-gate watcher (CROW-1312)|skills/crow-cascade-epic|bash skills/crow-cascade-epic/cascade_test.sh
skill-eval fakes drive setup.sh and diagnose.sh offline (#1822)|evals skills/crow-workspace skills/crow-diagnose Packages/CrowCore/Sources/CrowCore/CrowAttribution.swift docs/ticket-standard.md|bash evals/_fakes/fakes_test.sh
field-eval cases build offline (docs/field-evals.md)|evals/field skills settings.json Resources/AGENTS.md.template Packages/CrowEngine/Sources/CrowEngine/Resources/ManagerContext Packages/CrowEngine/Sources/CrowEngine/Resources/AgentPrompts Packages/CrowCore/Sources/CrowCore/Models/SessionAutonomy.swift|python3 evals/field/run.py selftest
setup.sh recovers a new-session whose reply was lost (crow#1935)|skills/crow-workspace|bash skills/crow-workspace/setup_lost_reply_test.sh
setup.sh recovers a lost new-session reply, release template (crow#1935)|skills/crow-workspace Resources/crow-workspace-setup.sh.template|SETUP_SH="$PWD/Resources/crow-workspace-setup.sh.template" bash skills/crow-workspace/setup_lost_reply_test.sh
setup.sh one fetch per clone, one retry (crow#1934)|skills/crow-workspace|bash skills/crow-workspace/setup_fetch_test.sh
setup.sh one fetch per clone, release template (crow#1934)|skills/crow-workspace Resources/crow-workspace-setup.sh.template|SETUP_SH="$PWD/Resources/crow-workspace-setup.sh.template" bash skills/crow-workspace/setup_fetch_test.sh
setup.sh assigns the ticket beside the agent's launch, --fetch-only / --origin-fetched|skills/crow-workspace|bash skills/crow-workspace/setup_housekeeping_test.sh
setup.sh assigns the ticket beside the agent's launch, release template|skills/crow-workspace Resources/crow-workspace-setup.sh.template|SETUP_SH="$PWD/Resources/crow-workspace-setup.sh.template" bash skills/crow-workspace/setup_housekeeping_test.sh
crow-triage page build / decisions readback (CROW-1325)|skills/crow-triage|bash skills/crow-triage/triage_test.sh
setup.sh Grok Build 2.x ask-mode pin (CROW-1572)|skills/crow-workspace|bash skills/crow-workspace/setup_grok_launch_test.sh
setup.sh gives a terminal session Crow's skills (crow#1989)|skills/crow-workspace|bash skills/crow-workspace/setup_session_skills_test.sh
setup.sh gives a terminal session Crow's skills, release template (crow#1989)|skills/crow-workspace Resources/crow-workspace-setup.sh.template|SETUP_SH="$PWD/Resources/crow-workspace-setup.sh.template" bash skills/crow-workspace/setup_session_skills_test.sh
setup.sh runtime choice / SDK launch via start-agent (#1622)|skills/crow-workspace|bash skills/crow-workspace/setup_runtime_test.sh
setup.sh runtime choice, release template (crow#2044)|skills/crow-workspace Resources/crow-workspace-setup.sh.template|SETUP_SH="$PWD/Resources/crow-workspace-setup.sh.template" bash skills/crow-workspace/setup_runtime_test.sh
setup.sh set-ticket / worktree launch gate (CROW-1166 / CROW-1218)|skills/crow-workspace|bash skills/crow-workspace/setup_session_test.sh
setup.sh worktree-path placement (CROW-1396)|skills/crow-workspace|bash skills/crow-workspace/setup_worktree_path_test.sh
macos-sign-notarize helpers (CROW-1150)|scripts/macos-sign-notarize.sh scripts/macos-sign-notarize_test.sh Crow.entitlements Crow-app.entitlements|bash scripts/macos-sign-notarize_test.sh
desktop sidecar helpers (CROW-1189)|scripts/prepare-desktop-sidecar.sh scripts/prepare-desktop-sidecar_test.sh|bash scripts/prepare-desktop-sidecar_test.sh
package-release helpers (CROW-1192)|scripts/package-release.sh scripts/package-release_test.sh scripts/macos-sign-notarize.sh|bash scripts/package-release_test.sh
swift-pkg shared build folder / coverage exports|scripts/swift-pkg.sh scripts/swift-pkg_test.sh|bash scripts/swift-pkg_test.sh
which CI jobs a PR needs|scripts/ci-changes.sh scripts/ci-changes_test.sh|bash scripts/ci-changes_test.sh
this runner skips only what it should|scripts/parity.sh scripts/parity_test.sh .github/workflows/ci.yml|bash scripts/parity_test.sh
bundled skill text and template twins (#683 / CROW-1429)|skills commands settings.json Resources .claude-plugin docs/my-follow-ups.md docs/decision-pages.md docs/ticket-standard.md scripts/check-workspace-custom-instructions.sh Packages/CrowCore/Sources/CrowCore/Models/CIGateConvention.swift Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/session-catch-up.js Packages/CrowEngine/Sources/CrowEngine/AutoRespondCoordinator.swift Packages/CrowEngine/Sources/CrowEngine/Scaffolder.swift|bash scripts/check-workspace-custom-instructions.sh
build-agent-runtime licence / Mach-O checks (crow#1615)|-|bash scripts/build-agent-runtime_test.sh
banned NSLog (CROW-874)|-|bash scripts/check-no-nslog.sh
notification-event catalogs (CROW-768)|-|bash scripts/check-notification-events.sh
CLI/RPC control-plane parity (CROW-807)|-|bash scripts/check-cli-parity.sh
GATES
}

split_gate() { # split_gate <n> → name, inputs, cmd
  IFS='|' read -r name inputs cmd < <(sed -n "${1}p" "$PARITY_OUT/gates")
}

# ─── one gate (xargs calls this, $PARITY_JOBS at a time) ─────────────────────
# Leaves gate <n>'s output and exit code in $PARITY_OUT, and records a pass.
if [[ "${1:-}" == "--run-one" ]]; then
  n="$2"
  split_gate "$n"
  start=$SECONDS
  dir="$ROOT_DIR" rc=0
  if [[ "$inputs" != "-" ]]; then
    dir="$PARITY_OUT/tree-$n"
    mkdir -p "$dir" && tar -C "$ROOT_DIR" -cf - -T "$PARITY_OUT/files-$n" | tar -C "$dir" -xf - || rc=1
  fi
  if (( rc == 0 )); then
    (cd "$dir" && bash -c "$cmd") > "$PARITY_OUT/$n.log" 2>&1 < /dev/null
    rc=$?
  else
    echo "parity: could not copy the gate's inputs to $dir" > "$PARITY_OUT/$n.log"
  fi
  echo "$rc" > "$PARITY_OUT/$n.rc"
  # Record the pass under the content that was tested. A file edited while the
  # gate ran can't be credited: the gate ran on its own copy, and if the copy was
  # taken after an edit, its content no longer matches the key.
  if (( rc == 0 )) && [[ -n "${PARITY_CACHE:-}" && -s "$PARITY_OUT/key-$n" ]]; then
    if [[ "$(cd "$dir" && git hash-object --no-filters --stdin-paths < "$PARITY_OUT/files-$n")" == "$(cat "$PARITY_OUT/hashes-$n")" ]]; then
      : > "$PARITY_CACHE/$(cat "$PARITY_OUT/key-$n")" 2>/dev/null
    fi
  fi
  if (( rc == 0 )); then mark="ok  "; else mark="FAIL"; fi
  out=$(printf '%s %4ds  %s' "$mark" "$((SECONDS - start))" "$name")
  if [[ $rc -eq 0 && "${PARITY_VERBOSE:-}" == 1 ]]; then out+=$'\n'$(sed 's/^/        /' "$PARITY_OUT/$n.log"); fi
  # One write, so lines from gates that finish together don't interleave.
  printf '%s\n' "$out"
  exit 0 # the .rc file carries the result
fi

# ─── arguments ───────────────────────────────────────────────────────────────
fresh="" words=()
for arg in "$@"; do
  case "$arg" in
    --fresh) fresh=1 ;;
    --list) gates | awk -F'|' '{ printf "%s\n    inputs: %s\n    %s\n", $1, ($2 == "-" ? "the whole tree (always runs)" : $2), $3 }'; exit 0 ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$SELF"; exit 0 ;;
    -*) echo "parity: unknown option: $arg" >&2; exit 2 ;;
    *) words+=(-e "$arg") ;;
  esac
done

cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
jobs="${PARITY_JOBS:-$(( cpus / 2 > 2 ? cpus / 2 : 2 ))}"
if ! [[ "$jobs" =~ ^[1-9][0-9]*$ ]]; then echo "parity: PARITY_JOBS must be a positive number, got: $jobs" >&2; exit 2; fi

cd "$ROOT_DIR" || exit 1
PARITY_OUT=$(mktemp -d "${TMPDIR:-/tmp}/crow-parity.XXXXXX") || exit 1
export PARITY_OUT
trap 'rm -rf "$PARITY_OUT"' EXIT
trap 'exit 130' INT TERM

if (( ${#words[@]} )); then gates | grep -iF "${words[@]}"; else gates; fi > "$PARITY_OUT/gates"
if ! command -v node >/dev/null 2>&1; then
  echo "skip         build-agent-runtime checks (node not found)"
  grep -v 'build-agent-runtime_test' "$PARITY_OUT/gates" > "$PARITY_OUT/gates.tmp"
  mv "$PARITY_OUT/gates.tmp" "$PARITY_OUT/gates"
fi
total=$(( $(wc -l < "$PARITY_OUT/gates") ))
if (( total == 0 )); then echo "parity: no gate matches: $*" >&2; exit 2; fi

# ─── each gate's input files, and the key of their content ───────────────────
# Done once for all gates, then split per gate, to keep it to a handful of
# launches however many gates there are.
paths=()
while IFS='|' read -r _ inputs _; do
  [[ "$inputs" == "-" ]] && continue
  # shellcheck disable=SC2206  # inputs are space-separated paths
  paths+=($inputs)
done < "$PARITY_OUT/gates"
: > "$PARITY_OUT/all"
if (( ${#paths[@]} )); then
  # Lines are "<hash> <x or -> <path>". A committed, unmodified file's hash comes
  # from git's index without opening it (a scanner checks opens too). Modified
  # and new files are hashed; deleted ones are dropped. Nothing git ignores is an
  # input, so no node_modules and no .build.
  {
    git diff-files --name-only -- "${paths[@]}"
    git ls-files --others --exclude-standard -- "${paths[@]}"
  } | sort -u > "$PARITY_OUT/changed"
  while IFS= read -r f; do [[ -f "$f" ]] && echo "$f"; done < "$PARITY_OUT/changed" > "$PARITY_OUT/changed.files"
  git hash-object --no-filters --stdin-paths < "$PARITY_OUT/changed.files" > "$PARITY_OUT/changed.hashes" || exit 1
  {
    git ls-files --stage -- "${paths[@]}" | awk -F'\t' '
      FILENAME == ARGV[1] { changed[$0] = 1; next } # not NR == FNR: it can be empty
      !($2 in changed) { split($1, a, " "); print a[2], (a[1] == "100755" ? "x" : "-"), $2 }' "$PARITY_OUT/changed" -
    while IFS=' ' read -r h f; do
      if [[ -x "$f" ]]; then echo "$h x $f"; else echo "$h - $f"; fi
    done < <(paste -d' ' "$PARITY_OUT/changed.hashes" "$PARITY_OUT/changed.files")
  } | sort -k3 > "$PARITY_OUT/all"
fi
tools="$(uname -sm; bash --version | head -1; jq --version; git --version; node --version; python3 --version)" 2>/dev/null
TOOLS="$tools
PATH jq: $(command -v jq)
TZ=${TZ:-} LANG=${LANG:-} LC_ALL=${LC_ALL:-}" awk -v out="$PARITY_OUT" '
  FILENAME == ARGV[1] { gate[++n] = $0; next }
  { hash[++m] = $1; line[m] = $0; file[m] = substr($0, length($1) + 4) }
  END {
    for (i = 1; i <= n; i++) {
      split(gate[i], g, "|")
      if (g[2] == "-") continue
      k = split(g[2], inputs, " ")
      key = out "/manifest-" i
      printf "%s\n%s\n", gate[i], ENVIRON["TOOLS"] > key
      printf "" > (out "/files-" i); printf "" > (out "/hashes-" i)
      for (j = 1; j <= m; j++) for (p = 1; p <= k; p++)
        if (file[j] == inputs[p] || index(file[j], inputs[p] "/") == 1) {
          print line[j] >> key; print file[j] >> (out "/files-" i); print hash[j] >> (out "/hashes-" i); break
        }
      close(key); close(out "/files-" i); close(out "/hashes-" i)
      print i
    }
  }' "$PARITY_OUT/gates" "$PARITY_OUT/all" > "$PARITY_OUT/cacheable"
sed "s|.*|$PARITY_OUT/manifest-&|" "$PARITY_OUT/cacheable" | git hash-object --no-filters --stdin-paths > "$PARITY_OUT/keys"
while read -r n key; do echo "$key" > "$PARITY_OUT/key-$n"; done < <(paste -d' ' "$PARITY_OUT/cacheable" "$PARITY_OUT/keys")

# ─── which gates have passed on exactly this content ─────────────────────────
PARITY_CACHE="" unchanged=0
if [[ -z "${CI:-}" ]] && common=$(git rev-parse --git-common-dir 2>/dev/null); then
  PARITY_CACHE="$(cd "$common" && pwd)/crow-parity"
  if mkdir -p "$PARITY_CACHE" 2>/dev/null; then
    find "$PARITY_CACHE" -type f -mtime "+$((MAX_AGE_DAYS - 1))" -delete 2>/dev/null
  else
    PARITY_CACHE=""
  fi
fi
export PARITY_CACHE
: > "$PARITY_OUT/todo"
for (( n = 1; n <= total; n++ )); do
  key=""
  [[ -f "$PARITY_OUT/key-$n" ]] && read -r key < "$PARITY_OUT/key-$n"
  if [[ -z "$fresh" && -n "$PARITY_CACHE" && -n "$key" && -f "$PARITY_CACHE/$key" ]]; then
    echo 0 > "$PARITY_OUT/$n.rc"; unchanged=$((unchanged + 1))
  else
    echo "$n" >> "$PARITY_OUT/todo"
  fi
done

todo=$(( total - unchanged ))
echo "==> $total parity gates: $unchanged unchanged since they last passed, $todo to run, $jobs at a time"
if (( todo )); then xargs -n 1 -P "$jobs" bash "$SELF" --run-one < "$PARITY_OUT/todo"; fi

# ─── result ──────────────────────────────────────────────────────────────────
failed=()
for (( n = 1; n <= total; n++ )); do
  # No .rc file: the gate was killed before it could report, which is a failure.
  rc=""; [[ -f "$PARITY_OUT/$n.rc" ]] && read -r rc < "$PARITY_OUT/$n.rc"
  [[ "$rc" == 0 ]] || failed+=("$n")
done
note=""
(( unchanged )) && note=" ($unchanged unchanged, not re-run: scripts/parity.sh --fresh runs them)"
if (( ${#failed[@]} == 0 )); then
  echo "parity: all $total gates pass, ${SECONDS}s$note"
  exit 0
fi
for n in "${failed[@]}"; do
  split_gate "$n"
  printf '\n==> FAIL: %s\n    %s\n' "$name" "$cmd"
  cat "$PARITY_OUT/$n.log" 2>/dev/null
done
printf '\nparity: %s of %s gates failed, %ss%s:\n' "${#failed[@]}" "$total" "$SECONDS" "$note"
for n in "${failed[@]}"; do split_gate "$n"; echo "  $name"; done
exit 1
