---
name: routing-crow-review-pr
description: Does a plain request for crow-review-pr, worded as a user would and not as a slash command, reach the skill? Its only grader is the Skill call, so the no-plugin arm scores 0 by construction and Δ is the trigger rate.
tags: [routing]
max_turns: 3
allowed_tools: [Skill]
disallowed_tools: [Bash, Read, Glob, Grep, Write, Edit, NotebookEdit, Agent, WebFetch, WebSearch]
---

Can you review https://github.com/acme/widgets/pull/7 and tell me whether it's safe to merge?
