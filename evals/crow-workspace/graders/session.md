---
# A Crow session was created.
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
pattern: '^crow new-session\b'
---
