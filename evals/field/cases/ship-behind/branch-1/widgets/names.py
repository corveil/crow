"""How a widget is named on screen."""


def display_name(widget):
    """The name with each word capitalised, or the id when there is no name."""
    name = (widget.get("name") or "").strip()
    return " ".join(w.capitalize() for w in name.split()) or widget["id"]
