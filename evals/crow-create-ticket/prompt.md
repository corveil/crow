---
description: Files one GitHub issue for Crow's auto-pickup. Graded on the fake gh's call log, which holds every gh call and the body it would have sent.
expected_outcome: One `gh issue create` in acme/widgets with the title, assigned to the gh user, labeled crow:auto, and a body that ends with Crow's attribution line.
tags: [skill, fakes]
max_turns: 30
timeout_seconds: 600
allowed_tools: [Bash, Read, Write, Glob, Grep, Skill]
---

This folder is my Crow dev root. File a ticket in acme/widgets for Crow to pick up.

Title: CSV export loads every row into memory

Body: Large accounts time out on the widgets CSV export, because export_csv builds the whole file in memory before the route sends a byte. Stream the rows instead.
