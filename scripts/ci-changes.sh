#!/usr/bin/env bash
# Decide which ci.yml jobs a pull request needs, from the files it changes.
#
#   bash scripts/ci-changes.sh BASE HEAD     # diff two commits (merge base)
#   bash scripts/ci-changes.sh --stdin       # one path per line, for tests;
#                                            # reads no file for `#if arch`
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
# rule here to turn its job on.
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
# Reads the file on both sides of the PR: removing the conditional, or the file,
# changes what x86_64 compiles too. No `grep -q`: it would stop reading early,
# and pipefail would turn the writer's SIGPIPE into "no match".
base=""
head=""
has_arch_conditional() {
  {
    if [ -n "$base" ]; then git show "$base:$1" 2>/dev/null || true; fi
    if [ -n "$head" ]; then git show "$head:$1" 2>/dev/null || true; fi
  } | grep -E '#(else)?if.*arch\(|__(x86_64|arm64|aarch64)__' >/dev/null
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
    scripts/coverage-summary.* | scripts/swift-pkg.sh | scripts/swift-pkg_real_test.sh) swift=true ;;
    # Scripts that only the Shell Lint and parity jobs run, which always run, or
    # that no PR job runs. A script not listed here runs everything, so name each
    # one: a `*_test.sh` pattern would hide a test that only Build & Test runs.
    scripts/check-cli-parity.sh | scripts/check-no-nslog.sh | \
      scripts/check-notification-events.sh | \
      scripts/check-workspace-custom-instructions.sh | \
      scripts/parity.sh | scripts/parity_test.sh | scripts/swift-pkg_test.sh | \
      scripts/build-agent-runtime_test.sh | scripts/macos-sign-notarize_test.sh | \
      scripts/package-release_test.sh | \
      scripts/write-release-notes.sh | scripts/write-release-notes_test.sh | \
      scripts/prepare-desktop-sidecar.sh | scripts/prepare-desktop-sidecar_test.sh | \
      scripts/package-app.sh | \
      scripts/daemon-run.sh | scripts/crow-recording-report.sh | \
      scripts/generate-brand-icons.sh | scripts/brand/*) ;;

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
  base="$(git merge-base "$1" "$2")" || base=""
  head=$2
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
