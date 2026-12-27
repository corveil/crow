# keep.sh — sourced by run-simulator.sh and run-skills.sh: keep one eval result
# where the Scorecard reads it (docs/merge-numbers.md, #1982).

# keep_result FOLDER FILE NAME — copy FILE to FOLDER/<time>/NAME beside a
# meta.json with the time and commit, and set $kept to that folder. The meta is
# written last: a folder without one isn't a run yet.
keep_result() {
  local root commit uncommitted=false
  root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)" || return 1
  commit="$(git -C "$root" rev-parse HEAD)" || return 1
  if [[ -z "${KEEP_COMMITTED_ONLY:-}" && -n "$(git -C "$root" status --porcelain)" ]]; then
    uncommitted=true
  fi
  mkdir -p "$1" && kept="$(mktemp -d "$1/$(date -u +%Y%m%d-%H%M%S).XXXX")" || return 1
  cp "$2" "$kept/$3" || return 1
  printf '{"at": "%s", "commit": "%s", "uncommitted": %s}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$commit" "$uncommitted" > "$kept/meta.json" || return 1
  echo "Kept in $kept"
}
