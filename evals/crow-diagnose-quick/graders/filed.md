---
# The issue was filed in acme/widgets with the title as given.
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
pattern: '^gh issue create(?=.*acme/widgets)(?=.*CSV export loads every row into memory)'
---
