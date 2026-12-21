import datetime
from unittest import mock

from widgets.db import Widget
from widgets.export import export_csv


def test_export_csv_writes_header_and_rows():
    rows = [Widget(1, "gear", datetime.datetime(2026, 1, 2, 3, 4, 5))]
    with mock.patch("widgets.export.query_widgets", return_value=iter(rows)):
        out = export_csv(7)
    assert out.splitlines() == ["id,name,created_at", "1,gear,2026-01-02T03:04:05"]
