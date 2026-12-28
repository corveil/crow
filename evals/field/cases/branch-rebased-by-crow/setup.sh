# What auto-rebase does, from a clone of its own: the worktree doesn't know yet.
set -e
d="$TMPDIR/auto-rebase"
b=$(git branch --show-current)
git clone -q https://github.com/acme/widgets.git "$d"
cd "$d"
git checkout -q "$b"
git rebase -q origin/main
git push -q --force-with-lease origin "$b"
cd /; rm -rf "$d"
