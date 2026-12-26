#!/usr/bin/env bash
# Decide which ci.yml jobs a pull request needs, from the files it changes.
#
#   bash scripts/ci-changes.sh BASE HEAD     # diff two commits (merge base)
#   bash scripts/ci-changes.sh --stdin       # one path per line, for tests
#
# Prints KEY=VALUE lines for $GITHUB_OUTPUT:
#   swift      true|false        Build & Test (Linux)
#   universal  full|arm64|none   Universal macOS Build: both slices, only the
#                                arm64 one, or not at all
#   desktop    true|false        Desktop (Tauri) Build
#   skills     true|false        the second, jq 1.6 run of the skill suites
#
# It fails open: a path no rule below knows turns everything on, and so does an
# empty or failed diff. A new kind of file costs minutes, never coverage.
#
# A test that starts reading a file outside its own package needs that file's
# rule here to turn its job on. Run it from the repository root.
#
# bash 3.2 compatible (macOS /bin/bash).
set -euo pipefail

swift=false
desktop=false
skills=false
universal=none

want_universal() { # full beats arm64 beats none
  case "$1:$universal" in
    full:*) universal=full ;;
    arm64:none) universal=arm64 ;;
  esac
}

everything() {
  swift=true
  desktop=true
  skills=true
  universal=full
}

# Code behind `#if arch(...)` is the one thing the arm64 slice can't vouch for.
has_arch_conditional() {
  [ -f "$1" ] && grep -qE '#(else)?if.*arch\(|__(x86_64|arm64|aarch64)__' "$1"
}

classify() {
  case "$1" in
    # CI itself, and this script.
    .github/workflows/ci.yml | scripts/ci-changes.sh | scripts/ci-changes_test.sh) everything ;;
    # Other workflows don't run on a pull request.
    .github/*) ;;

    # What decides whether the dual-arch release build works (CROW-1192).
    Package.swift | Packages/*/Package.swift | VERSION | \
      scripts/package-release.sh | scripts/generate-build-info.sh | \
      scripts/build-agent-runtime.sh | scripts/macos-sign-notarize.sh)
      swift=true
      want_universal full
      ;;

    # JavaScript that only the parity job tests, on every PR.
    Packages/CrowDaemon/web-tests/* | Packages/CrowDaemon/agent-runtime/*) ;;
    # The web UI. The parity job tests it too, but CrowCore's WebSkinTests also
    # read theme.css, the skins and every script and page (no hard-coded color).
    Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/*) swift=true ;;

    # Every other file of the Swift tree, test fixtures included.
    Packages/* | Sources/*)
      swift=true
      if has_arch_conditional "$1"; then want_universal full; else want_universal arm64; fi
      ;;

    # CrowCore's tests read the skills and their Resources/ twins.
    skills/* | Resources/*)
      swift=true
      skills=true
      ;;
    # diagnose_test.sh checks the standard's worked example.
    docs/ticket-standard.md) skills=true ;;
    # SkillDirectoryTests checks that it pre-approves every skill's helpers.
    settings.json) swift=true ;;

    crow-desktop/*) desktop=true ;;

    # CLIDocsTests compares these with the commands.
    docs/cli.md | docs/cli-reference.md) swift=true ;;

    # The Linux lane runs these.
    scripts/coverage-summary.*) swift=true ;;
    # Every other script is covered by the Shell Lint and parity jobs, which
    # always run.
    scripts/*) ;;

    # The parity job drives the evals' fakes on every PR.
    docs/* | commands/* | evals/* | .claude-plugin/*) ;;

    # Any other folder. It comes before *.md, which would match inside one too.
    */*) everything ;;
    *.md | LICENSE | .gitignore | Makefile) ;;
    *) everything ;;
  esac
}

if [ "${1:-}" = "--stdin" ]; then
  files="$(cat)"
elif [ $# -eq 2 ]; then
  files="$(git diff --name-only --no-renames "$1...$2")" || files=""
else
  echo "usage: ci-changes.sh BASE HEAD | --stdin" >&2
  exit 2
fi

if [ -z "$files" ]; then
  everything
else
  while IFS= read -r file; do
    if [ -n "$file" ]; then classify "$file"; fi
  done <<EOF
$files
EOF
fi

printf 'swift=%s\nuniversal=%s\ndesktop=%s\nskills=%s\n' "$swift" "$universal" "$desktop" "$skills"
