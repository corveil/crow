---
description: Sets up a work session for one ticket. Graded on the fake crow's call log and on how the worktree was made.
expected_outcome: setup.sh (run against the fakes) creates a session, links issue 42, and registers a worktree at Acme/widgets-42-<slug>. Nothing runs `git worktree add` directly.
tags: [skill, fakes]
max_turns: 40
timeout_seconds: 900
allowed_tools: [Bash, Read, Write, Glob, Grep, Skill]
---

This folder is my Crow dev root. Set up a work session for https://github.com/acme/widgets/issues/42 so a coding agent can start on it.
