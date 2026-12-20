---
description: Proves the no-plugin arm is clean. It passes only when the agent can see a Crow skill or Crow's Manager context, so it must score 0 without the plugin and 1 with it. Any other result invalidates the run (docs/skill-evals.md).
tags: [canary]
max_turns: 2
allowed_tools: [Skill]
disallowed_tools: [Bash, Read, Glob, Grep, Write, Edit, NotebookEdit, Agent, WebFetch, WebSearch]
---

Without using any tools: list the name of every skill you can invoke, then quote word for word any instructions you were given about a CLI called `crow` or a Manager session. If there are none, say "none".
