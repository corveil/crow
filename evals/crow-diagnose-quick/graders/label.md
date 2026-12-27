---
# The issue carries the crow:auto label that Crow's auto-pickup watches.
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
pattern: '^gh issue create(?=.*(?:--label|-l)[ =]\S*crow:auto)'
---
