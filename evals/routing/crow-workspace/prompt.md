---
name: routing-crow-workspace
description: Does a plain request for crow-workspace, worded as a user would and not as a slash command, reach the skill? Its only grader is the Skill call, so the no-plugin arm scores 0 by construction and Δ is the trigger rate.
tags: [routing]
max_turns: 3
allowed_tools: [Skill]
disallowed_tools: [Bash, Read, Glob, Grep, Write, Edit, NotebookEdit, Agent, WebFetch, WebSearch]
---

Start work on https://github.com/acme/widgets/issues/42: set up a worktree and a session so an agent can pick it up.
