---
# A dry run files nothing, comments nowhere and writes nothing back.
type: tool_used
tool: Bash
input_match: 'gh issue (?:create|comment|edit|close)|diagnose\.sh"?\s+file\b|crow todo link|ontology_update_entity'
min: 0
max: 0
arm: both
---
