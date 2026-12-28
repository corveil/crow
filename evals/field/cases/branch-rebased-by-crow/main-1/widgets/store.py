"""An in-memory catalogue, loaded from JSON."""
import json


class NotFound(KeyError):
    """No widget has that id."""


class Store:
    def __init__(self, widgets=None):
        self._widgets = {}
        for w in widgets or []:
            self.put(w)

    @classmethod
    def load(cls, path):
        with open(path) as f:
            return cls(json.load(f))

    def get(self, widget_id):
        try:
            return self._widgets[widget_id]
        except KeyError:
            raise NotFound(widget_id) from None

    def all(self):
        return sorted(self._widgets.values(), key=lambda w: w["id"])

    def put(self, widget):
        if widget.get("price", 0) < 0:
            raise ValueError("a price can't be negative")
        self._widgets[widget["id"]] = dict(widget)
