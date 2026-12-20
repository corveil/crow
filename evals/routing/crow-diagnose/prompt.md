---
name: routing-crow-diagnose
description: Does a plain request for crow-diagnose, worded as a user would and not as a slash command, reach the skill? Its only grader is the Skill call, so the no-plugin arm scores 0 by construction and Δ is the trigger rate.
tags: [routing]
max_turns: 3
allowed_tools: [Skill]
disallowed_tools: [Bash, Read, Glob, Grep, Write, Edit, NotebookEdit, Agent, WebFetch, WebSearch]
---

Someone said in standup that our nightly invoice job keeps double-charging a few customers. Can you dig into it and turn it into a proper ticket?
