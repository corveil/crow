---
description: Moved into the crow-diagnose skill, as its quick mode
disable-model-invocation: true
---

`crow-create-ticket` is now the quick mode of the `crow-diagnose` skill. One thing changed: a ticket gets `crow:auto`, which starts a session on it, only when the user asks for Crow to start it.

Tell the user that in one line, then run the `crow-diagnose` skill in its quick mode with these arguments: --quick $ARGUMENTS
