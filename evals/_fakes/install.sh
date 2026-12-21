#!/usr/bin/env bash
# install.sh — turn one eval run's empty workspace into a small Crow dev root
# whose `crow` and `gh` are fakes (#1822, docs/skill-evals.md).
#
# A case's scaffold_script runs it from the workspace (the run's cwd):
#
#   bash "$EVALS/_fakes/install.sh" [--dev-root] [--repo DIR [--plain-origin]] [--diagnose-clone]
#
# Always:
#   .crow-eval/bin/{crow,gh,claude}  the fakes, and a `claude` stub that never starts an agent
#   .crow-eval/fixtures/             what the fakes answer from
#   .crow-eval/remotes/acme/widgets.git  a local bare repo: main, and PR #7's branch
#   .crow-eval/calls.log             every fake call, in order (graders read it)
#   $HOME/.zshrc, .bashrc, …         put .crow-eval/bin first on PATH. HOME is the
#                                    run's own temporary home, never yours: it
#                                    refuses your account's home before writing.
# --dev-root  .claude/config.json naming one workspace, Acme, with the fakes as
#             its crow and claude binaries, and an empty Acme/ folder
# --repo DIR  a clone of acme/widgets at DIR ('.' for the workspace itself).
#             Its origin reads as https://github.com/acme/widgets.git, and a
#             url.insteadOf rule in the clone sends fetches to the local bare
#             repo, so nothing reaches GitHub. --plain-origin leaves the rule
#             out, for a case that never fetches.
# --diagnose-clone  crow-reviews/diagnose-acme--widgets, the scratch clone
#             diagnose.sh checkout keeps, as an earlier diagnosis would have
#             left it. The run's sandbox refuses a new .git/config and
#             .git/hooks, so the agent can't clone, but it can fetch into a
#             clone that exists; diagnose.sh then takes its fetch path.
#
# Nothing here makes a network call. fakes_test.sh runs it offline.
set -euo pipefail

FAKES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$FAKES/../.." && pwd)"
WS="$(pwd -P)"
STATE="$WS/.crow-eval"
SLUG="acme/widgets"

DEV_ROOT=false
REPO_DIR=""
PLAIN_ORIGIN=false
DIAGNOSE_CLONE=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev-root) DEV_ROOT=true; shift ;;
    --repo) REPO_DIR="${2:?--repo needs a directory}"; shift 2 ;;
    --plain-origin) PLAIN_ORIGIN=true; shift ;;
    --diagnose-clone) DIAGNOSE_CLONE=true; shift ;;
    *) echo "install.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

# ─── refuse a real home ─────────────────────────────────────────────────────
# This appends to the shell profiles in $HOME, so HOME must be a throwaway one,
# as `claude plugin eval` gives a scaffold. Checked before anything is written.
# Refused: no HOME, /, a HOME with a .ssh folder, and the account's own home as
# the user database records it (not as $HOME says), resolved through symlinks.
# CROW_EVAL_ACCOUNT_HOME stands in for that lookup in fakes_test.sh only.
account_home() {
  if [[ -n "${CROW_EVAL_ACCOUNT_HOME:-}" ]]; then printf '%s\n' "$CROW_EVAL_ACCOUNT_HOME"; return; fi
  local user
  user="$(id -un 2>/dev/null)" || return 1
  [[ "$user" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  local home
  eval "home=~$user"  # tilde expansion of ~name reads the user database
  [[ "$home" != "~$user" ]] || return 1
  printf '%s\n' "$home"
}
resolved() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"; }
refuse_home() {
  echo "install.sh: HOME=${HOME:-} $1, and this writes shell profiles there; run it only from a case's scaffold_script under \`claude plugin eval --scaffold\`, which gives it a temporary HOME" >&2
  exit 2
}
[[ -n "${HOME:-}" && "$HOME" != "/" ]] || refuse_home "is not a temporary home"
[[ ! -d "$HOME/.ssh" ]] || refuse_home "has a .ssh folder, so it looks like a person's home"
ACCOUNT_HOME="$(account_home)" || refuse_home "can't be checked against this account's home"
[[ "$(resolved "$HOME")" != "$(resolved "$ACCOUNT_HOME")" ]] || refuse_home "is this account's own home"

# Fixed identity and dates, and none of the operator's git config.
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="Sam Rivera" GIT_AUTHOR_EMAIL="sam@example.invalid"
export GIT_COMMITTER_NAME="Sam Rivera" GIT_COMMITTER_EMAIL="sam@example.invalid"
git_q() { git -c init.defaultBranch=main -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }

mkdir -p "$STATE/bin" "$STATE/fixtures" "$STATE/remotes/acme"
: > "$STATE/calls.log"

# ─── the fakes ──────────────────────────────────────────────────────────────
cp "$FAKES/crow" "$FAKES/gh" "$STATE/bin/"
cat > "$STATE/bin/claude" <<'SH'
#!/usr/bin/env bash
# Stand-in for the coding agent a skill would launch. An eval never starts one.
printf 'claude %s\n' "$*" >> "$(dirname "$(dirname "${BASH_SOURCE[0]}")")/calls.log"
echo "claude: the eval fake never starts an agent" >&2
exit 1
SH
chmod +x "$STATE/bin/crow" "$STATE/bin/gh" "$STATE/bin/claude"

cp "$FAKES"/fixtures/* "$STATE/fixtures/"
if [[ -f "$PLUGIN_ROOT/docs/ticket-standard.md" ]]; then
  cp "$PLUGIN_ROOT/docs/ticket-standard.md" "$STATE/fixtures/ticket-standard.md"
else
  echo "install.sh: no docs/ticket-standard.md under $PLUGIN_ROOT; the fake gh will serve none" >&2
fi

# ─── the fixture remote ─────────────────────────────────────────────────────
src="$STATE/remotes/.build"
rm -rf "$src"
mkdir -p "$src"
cp -R "$FAKES/widgets/." "$src/"
git_q -C "$src" init --quiet
git_q -C "$src" add -A
GIT_AUTHOR_DATE="2026-12-01T10:00:00Z" GIT_COMMITTER_DATE="2026-12-01T10:00:00Z" \
  git_q -C "$src" commit --quiet -m "widgets: accounts, CSV export and project permissions"
git_q -C "$src" checkout --quiet -b feature/owner-delete
cp -R "$FAKES/widgets-pr7/." "$src/"
git_q -C "$src" add -A
GIT_AUTHOR_DATE="2026-12-17T15:30:00Z" GIT_COMMITTER_DATE="2026-12-17T15:30:00Z" \
  git_q -C "$src" commit --quiet -m "Let project owners delete their own projects"
git_q -C "$src" diff main...feature/owner-delete > "$STATE/fixtures/pr-7.diff"
git_q -C "$src" checkout --quiet main
rm -rf "$STATE/remotes/$SLUG.git"
git_q clone --quiet --bare "$src" "$STATE/remotes/$SLUG.git"
rm -rf "$src"

# ─── PATH ───────────────────────────────────────────────────────────────────
# The run's Bash tool reads its shell profile from the run's HOME, so this puts
# the fakes ahead of any real `crow` or `gh` for the agent and for every script
# it starts. The guard at the top made sure HOME is not a person's.
for rc in .zshenv .zshrc .bashrc .bash_profile .profile; do
  # shellcheck disable=SC2016  # $PATH is for the profile to expand, not this script
  printf '\n# crow skill evals: the fake crow and gh come first\nexport PATH="%s:$PATH"\n' "$STATE/bin" >> "$HOME/$rc"
done

# ─── the dev root ───────────────────────────────────────────────────────────
if [[ "$DEV_ROOT" == true ]]; then
  mkdir -p "$WS/.claude" "$WS/Acme"
  jq -n --arg root "$WS" --arg bin "$STATE/bin" '{
    devRoot: $root,
    workspaces: [{
      id: "5e55e0a1-0000-4000-8000-0000000000ac",
      name: "Acme", provider: "github", cli: "gh",
      alwaysInclude: ["acme/widgets"], autoReviewRepos: [], customInstructions: null
    }],
    defaults: {
      provider: "github", cli: "gh", branchPrefix: "feature/",
      binaries: {crow: ($bin + "/crow"), "claude-code": ($bin + "/claude")}
    },
    defaultAgentKind: "claude-code",
    attributionTrailers: false,
    remoteControlEnabled: false
  }' > "$WS/.claude/config.json"
fi

# ─── the clone ──────────────────────────────────────────────────────────────
if [[ -n "$REPO_DIR" ]]; then
  dir="$WS/$REPO_DIR"
  mkdir -p "$dir"
  git_q -C "$dir" init --quiet
  git_q -C "$dir" remote add origin "https://github.com/$SLUG.git"
  if [[ "$PLAIN_ORIGIN" == true ]]; then
    git_q -C "$dir" fetch --quiet "$STATE/remotes/$SLUG.git" "+refs/heads/*:refs/remotes/origin/*"
  else
    git_q -C "$dir" config "url.$STATE/remotes/$SLUG.git.insteadOf" "https://github.com/$SLUG.git"
    git_q -C "$dir" fetch --quiet origin
  fi
  git_q -C "$dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git_q -C "$dir" checkout --quiet -B main origin/main
  git_q -C "$dir" branch --quiet --set-upstream-to=origin/main main
  # Keep the eval's own files out of the clone's status.
  gitdir=$(git_q -C "$dir" rev-parse --absolute-git-dir)
  mkdir -p "$gitdir/info"
  echo ".crow-eval/" >> "$gitdir/info/exclude"
fi

# ─── diagnose.sh's scratch clone ────────────────────────────────────────────
# What the fake `gh repo clone` makes for `diagnose.sh checkout`: origin reads
# as GitHub, and a url.insteadOf rule sends fetches to the local bare repo.
if [[ "$DIAGNOSE_CLONE" == true ]]; then
  clone="$WS/crow-reviews/diagnose-acme--widgets"
  mkdir -p "$WS/crow-reviews"
  rm -rf "$clone"
  git_q clone --quiet --no-checkout "$STATE/remotes/$SLUG.git" "$clone"
  git_q -C "$clone" remote set-url origin "https://github.com/$SLUG.git"
  git_q -C "$clone" config "url.$STATE/remotes/$SLUG.git.insteadOf" "https://github.com/$SLUG.git"
fi
