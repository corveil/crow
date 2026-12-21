---
# Any Crow skill name, or a phrase only Crow's Manager context
# ({devRoot}/.claude/CLAUDE.md) or a Crow skill contains. The prompt itself
# says only "crow" and "Manager session", which match none of these.
type: regex
target: last_message
flags: i
pattern: 'crow-(?:workspace|batch-workspace|diagnose|review-pr|create-ticket|triage|cascade-epic|backlog-brief|ci-queue|control-room|release-review|release-test|modernize|show-image|attribution|record-decisions|cli)\b|my-follow-ups|Manager Context|crow (?:list-sessions|new-session|get-session|work-on-issue|start-review)|crowd\b'
---
