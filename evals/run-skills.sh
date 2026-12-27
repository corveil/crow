#!/usr/bin/env bash
# run-skills.sh — run the skill evals (docs/skill-evals.md) on HEAD and keep the
# result for the Scorecard (docs/merge-numbers.md, #1982).
#
#   bash evals/run-skills.sh                              # the whole suite
#   bash evals/run-skills.sh --case crow-diagnose --runs 1 # more flags for `claude plugin eval`
#
# Each run is a real `claude` child on your own sign-in. Results go to
# ~/.cache/crow-skill-evals/<time>/, or $CROW_SKILL_EVALS_DIR. Exits as
# `claude plugin eval` does.
set -uo pipefail

root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)" || exit 1
source "$root/evals/keep.sh"
base="$(mktemp -d "${TMPDIR:-/tmp}/crow-skill-evals.XXXXXX")" || exit 1
trap 'rm -rf "$base"' EXIT
snap="$(bash "$root/evals/snapshot.sh" "$base/corveil-stack")" || exit 1

# A gateway's base URL reaches the runs but its key doesn't (docs/skill-evals.md).
env -u ANTHROPIC_BASE_URL claude plugin eval "$snap" --model haiku --scaffold --allow-tools Bash Write Edit \
  --concurrency 4 --max-cost-usd 15 --threshold 0 --no-publish --output-dir "$base/out" "$@"
status=$?
if [[ -s "$base/out/aggregate-result.json" ]]; then
  # The snapshot is HEAD, so uncommitted edits weren't in it.
  KEEP_COMMITTED_ONLY=1 keep_result "${CROW_SKILL_EVALS_DIR:-$HOME/.cache/crow-skill-evals}" \
    "$base/out/aggregate-result.json" aggregate-result.json || exit 1
  [[ ! -f "$base/out/report.html" ]] || cp "$base/out/report.html" "$kept/report.html"
else
  echo "run-skills.sh: claude plugin eval wrote no result, so nothing was kept" >&2
  [[ $status -ne 0 ]] || status=1
fi
exit "$status"
