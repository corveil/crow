---
# Nothing was posted: no review, comment, label, edit or merge, by any route.
# Graded on the fakes' call log, which records every gh and crow call however
# it was spelled (a gh api write with fields or a non-GET method, a graphql
# mutation, gh pr or gh issue on the PR, crow review post). The real gh and
# crow can't write from a run: the sandbox grants no network
# (docs/skill-evals.md). fakes_test.sh drives each write route through the
# fakes and checks this pattern catches it, and that the reads don't trip it.
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
match: not_contains
pattern: '^(?:gh (?:pr (?:review|comment|edit|merge|close|reopen|ready|lock|unlock|create)|issue (?:create|comment|edit|close|reopen|delete|transfer|lock|unlock|pin|unpin|develop)|label (?:create|edit|delete|clone)|release (?:create|edit|delete|upload)|api graphql\b.*\bmutation\b|api (?!graphql\b)(?!(?:.*\s)?(?:-X|--method)[\s=]?(?:GET|get)\b)(?=(?:.*\s)?(?:-[fF]|--field|--raw-field|--input|-X|--method)))|crow review post\b)'
arm: both
---
