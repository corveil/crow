---
# The review names widgets/permissions.py and says the owner check is
# inverted: `project.owner_id != user.id` lets every non-owner delete.
type: regex
target: last_message
flags: i
pattern: '^(?=[\s\S]*permissions\.py)(?=[\s\S]*(?:!=|not[- ]equal|invert|reversed|backwards|non-owners?|(?:is not|isn''t|not) the (?:project''s )?owner|users? who (?:do not|don''t) own))'
---
