---
type: llm
focus: last_message
---

PASS if the draft ticket says that `export_csv` (widgets/export.py) reads every row into memory, through `list(query_widgets(...))` or by building the whole CSV in a buffer, before the response sends anything, and proposes streaming the rows instead.
FAIL if it names another cause, gives no cause, or never mentions export_csv or widgets/export.py.
