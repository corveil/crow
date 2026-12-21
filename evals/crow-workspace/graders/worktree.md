---
# A worktree was registered with the session at the naming convention's path,
# {devRoot}/{workspace}/{repo}-{number}-{slug}.
type: regex
target: {source: file, path: .crow-eval/calls.log}
flags: m
pattern: '^crow add-worktree(?=.*--path \S*/Acme/widgets-42-[a-z0-9][a-z0-9-]*(?: |$))'
---
