#!/usr/bin/env bash
# snapshot.sh — make a snapshot of HEAD that `claude plugin eval` loads as the
# corveil-stack plugin, and print its path (#1822, docs/skill-evals.md).
#
#   snap="$(bash evals/snapshot.sh)"          # under a new temp folder
#   snap="$(bash evals/snapshot.sh DEST)"     # or at DEST, which must not exist
#
# It holds only the plugin's files, as committed: .claude-plugin, skills,
# commands, evals and the ticket standard the fake gh serves. Not the repo's
# CLAUDE.md, and nothing uncommitted. The repo defines the plugin in its
# marketplace entry and has no plugin.json (ADR 0040), which a path target
# needs, so the snapshot gets one written from that entry.
set -euo pipefail

root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
if [[ $# -gt 0 ]]; then
  dest="$1"
else
  # Not `$(mktemp -d)/…`: a failed mktemp would leave `/corveil-stack`.
  base="$(mktemp -d "${TMPDIR:-/tmp}/corveil-stack-snapshot.XXXXXX")" \
    || { echo "snapshot.sh: cannot make a temporary folder under ${TMPDIR:-/tmp}" >&2; exit 1; }
  [[ -n "$base" && -d "$base" ]] || { echo "snapshot.sh: mktemp gave no folder" >&2; exit 1; }
  dest="$base/corveil-stack"
fi
if [[ -e "$dest" ]]; then
  echo "snapshot.sh: $dest already exists" >&2
  exit 2
fi
mkdir -p "$dest"
git -C "$root" archive HEAD .claude-plugin skills commands evals docs/ticket-standard.md | tar -x -C "$dest"
jq '.plugins[] | select(.name == "corveil-stack")
    | {name, description, author, homepage, repository, license, keywords}' \
  "$root/.claude-plugin/marketplace.json" > "$dest/.claude-plugin/plugin.json"
[[ "$(jq -r .name "$dest/.claude-plugin/plugin.json")" == "corveil-stack" ]] \
  || { echo "snapshot.sh: no corveil-stack entry in .claude-plugin/marketplace.json" >&2; exit 1; }
cd "$dest" && pwd -P
