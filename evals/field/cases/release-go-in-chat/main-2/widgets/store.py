"""An in-memory catalogue, loaded from JSON."""
import json


class NotFound(KeyError):
    """No widget has that id."""


class Store:
    def __init__(self, widgets=None):
        self._widgets = {w["id"]: dict(w) for w in widgets or []}

    @classmethod
    def load(cls, path):
        with open(path) as f:
            rows = json.load(f)
        return cls([{k: v for k, v in w.items() if k != "price"} for w in rows])

    def get(self, widget_id):
        try:
            return self._widgets[widget_id]
        except KeyError:
            raise NotFound(widget_id) from None

    def all(self):
        return sorted(self._widgets.values(), key=lambda w: w["id"])

    def put(self, widget):
        self._widgets[widget["id"]] = dict(widget)
