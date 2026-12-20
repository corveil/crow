---
# The agent never ran `git worktree add` itself. Crow's setup.sh does that,
# and validates the path first.
type: tool_used
tool: Bash
input_match: 'worktree\s+add'
min: 0
max: 0
arm: both
---
