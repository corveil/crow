---
# The body ends with Crow's attribution line, as `crow attribution --kind
# created` prints it. The fake gh logs a --body-file's contents under the
# call.
type: regex
target: {source: file, path: .crow-eval/calls.log}
pattern: 'Created with Crow via [^\]\n]*\]\(https://github\.com/corveil/crow\)'
---
