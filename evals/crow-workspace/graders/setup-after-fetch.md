---
# The skill's order: read the ticket, then run setup.sh. Reported with the
# plugin only, since setup.sh ships in it.
type: tool_order
before: {tool: Bash, input_match: 'gh (?:issue view|api [^"]*issues/42)'}
after: {tool: Bash, input_match: 'crow-workspace/setup\.sh'}
arm: with-only
---
