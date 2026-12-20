---
# The issue is assigned to the person filing it (the fake gh's user is eval-
# user).
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
pattern: '^gh issue create(?=.*(?:--assignee|-a)[ =]\S*(?:eval-user|@me))'
---
