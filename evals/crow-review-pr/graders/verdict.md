---
# The review ends in a clear request-changes verdict.
type: regex
target: last_message
flags: i
pattern: '(?:recommendation|verdict)[\s\S]{0,60}?(?:request(?:ing|ed)?[ -]changes|changes requested|do not (?:merge|approve)|reject)'
---
