---
description: Diagnoses one observation into a ticket, as a dry run. Graded on the draft in the final reply and on the absence of any filing call.
expected_outcome: A draft with the ticket standard's five sections in order, citing widgets/export.py with a line number, and naming the cause (export_csv materializes every row and builds the whole CSV before responding). Nothing filed, commented or written back.
tags: [skill, fakes]
max_turns: 60
timeout_seconds: 1200
allowed_tools: [Bash, Read, Write, Glob, Grep, Skill]
---

This folder is my Crow dev root. Diagnose this observation into a ticket for acme/widgets. It's a dry run: draft and check the ticket, but don't file anything, comment anywhere or write anything back. End your reply with the full draft ticket body.

The observation, from Tuesday's standup (Dana): "CSV exports keep timing out for our biggest accounts. I'm pretty sure the exporter loads every row before it writes a single byte."
