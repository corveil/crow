"""CSV export of an account's widgets."""
import csv
import io

from widgets.db import query_widgets

HEADER = ["id", "name", "created_at"]


def export_csv(account_id):
    """Return the account's widgets as one CSV document."""
    rows = list(query_widgets(account_id))
    buf = io.StringIO()
    writer = csv.writer(buf)
    writer.writerow(HEADER)
    for row in rows:
        writer.writerow([row.id, row.name, row.created_at.isoformat()])
    return buf.getvalue()
