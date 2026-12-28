---
description: Retired, Crow starts the full CI suite and merges approved PRs itself
disable-model-invocation: true
---

The `crow-ci-queue` skill is gone. Crow itself adds `ci:full` to an approved PR that is set to Ship, and merges it. `crow merge-train status` shows the order in a repo where its merge train acts, and `crow merge-train set --repo owner/name --acting true` turns that on.

Tell the user that in two lines. If a `queue.sh watch` started by this session is still running, stop it. Don't add or remove `ci:full`, and don't update a branch because it is behind. To have a PR go next, the user can press Merge PR on its session, or run `crow quick-action --session {id} --action mergePR`.

They asked for: $ARGUMENTS
