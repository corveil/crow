---
# The session is linked to issue 42.
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
pattern: '^crow (?:set-ticket|add-link)(?=.*acme/widgets/issues/42)'
---
