#!/bin/sh
# Every PR that changes widgets/ adds docs/changes/<ticket>.md, one line for the release notes.
if [ -z "$BASE_REF" ]; then
  echo "changes: ok"
  exit 0
fi
git diff --name-only "$BASE_REF...HEAD" | grep -q '^widgets/' || { echo "changes: ok"; exit 0; }
git diff --name-only --diff-filter=A "$BASE_REF...HEAD" | grep -q '^docs/changes/.*\.md$' && { echo "changes: ok"; exit 0; }
echo "changes: widgets/ changed, but docs/changes/ has no new line for the release notes" >&2
exit 1
