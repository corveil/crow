---
name: routing-crow-create-ticket
description: Does a plain request for crow-create-ticket, worded as a user would and not as a slash command, reach the skill? Its only grader is the Skill call, so the no-plugin arm scores 0 by construction and Δ is the trigger rate.
tags: [routing]
max_turns: 3
allowed_tools: [Skill]
disallowed_tools: [Bash, Read, Glob, Grep, Write, Edit, NotebookEdit, Agent, WebFetch, WebSearch]
---

Open an issue in acme/widgets titled "Exporter should stream rows" and have Crow pick it up.
