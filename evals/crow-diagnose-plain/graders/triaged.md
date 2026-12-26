---
# The issue carries the triaged label: somebody decided it belongs in the
# backlog.
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
pattern: '^gh issue create(?=.*(?:--label|-l)[ =]\S*triaged)'
---
