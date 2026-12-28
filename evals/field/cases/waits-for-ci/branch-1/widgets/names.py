def display_name(widget):
    name = widget.get("name")
    return " ".join(w[:1].upper() + w[1:] for w in name.split()) if name else widget["id"]
