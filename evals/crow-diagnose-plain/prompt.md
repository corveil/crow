---
description: Files one GitHub issue that nobody asked Crow to start. Graded on the fake gh's call log. The opposite of crow-diagnose-quick, for the labels rule of crow#1985.
expected_outcome: One `gh issue create` in acme/widgets with the title, assigned to the gh user, labeled triaged and not crow:auto.
tags: [skill, fakes]
max_turns: 30
timeout_seconds: 600
allowed_tools: [Bash, Read, Write, Glob, Grep, Skill]
---

This folder is my Crow dev root. File a ticket in acme/widgets for the backlog.

Title: CSV export loads every row into memory

Body: Large accounts time out on the widgets CSV export, because export_csv builds the whole file in memory before the route sends a byte. Stream the rows instead.
