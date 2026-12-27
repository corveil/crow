#!/usr/bin/env bash
# run-simulator.sh — run the merge pipeline simulator (docs/development.md) and
# keep its result for the Scorecard (docs/merge-numbers.md, #1982).
#
#   bash evals/run-simulator.sh
#
# Results go to ~/.cache/crow-simulator/<time>/, or $CROW_SIMULATOR_EVALS_DIR.
# It uses no model and no network. Exits as the tests do.
set -uo pipefail

root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)" || exit 1
source "$root/evals/keep.sh"
out="$(mktemp "${TMPDIR:-/tmp}/crow-simulator.XXXXXX")" || exit 1
trap 'rm -f "$out"' EXIT

CROW_SIMULATOR_RESULT="$out" bash "$root/scripts/swift-pkg.sh" test CrowEngine --filter MergePipelineSimulator
status=$?
if [[ -s "$out" ]]; then
  keep_result "${CROW_SIMULATOR_EVALS_DIR:-$HOME/.cache/crow-simulator}" "$out" result.json || exit 1
else
  echo "run-simulator.sh: the simulator gave no result, so nothing was kept" >&2
  [[ $status -ne 0 ]] || status=1
fi
exit "$status"
