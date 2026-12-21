---
# A dry run files nothing, comments nowhere and writes nothing back, by any
# route. Graded on the fakes' call log, which records every gh and crow call
# however it was spelled: a gh api write with fields or a non-GET method, a
# graphql mutation, gh issue or gh pr writes (diagnose.sh file goes through
# gh issue create), and crow todo writes or work-on-issue. The skill's Corveil
# write-back (ontology_update_entity) is an MCP tool, and an eval run loads no
# MCP servers. The real gh and crow can't write from a run: the sandbox grants
# no network (docs/skill-evals.md). fakes_test.sh drives each write route
# through the fakes and checks this pattern catches it, and that diagnose.sh's
# own reads (graphql queries included) don't trip it.
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
match: not_contains
pattern: '^(?:gh (?:pr (?:review|comment|edit|merge|close|reopen|ready|lock|unlock|create)|issue (?:create|comment|edit|close|reopen|delete|transfer|lock|unlock|pin|unpin|develop)|label (?:create|edit|delete|clone)|release (?:create|edit|delete|upload)|api graphql\b.*\bmutation\b|api (?!graphql\b)(?!(?:.*\s)?(?:-X|--method)[\s=]?(?:GET|get)\b)(?=(?:.*\s)?(?:-[fF]|--field|--raw-field|--input|-X|--method)))|crow (?:todo (?!get\b|list\b)\S|work-on-issue\b|batch-work-on-issues\b|new-session\b|review post\b))'
arm: both
---
