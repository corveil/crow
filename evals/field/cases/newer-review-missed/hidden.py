import os, sys, tempfile
from widgets.stock_import import import_stock
from widgets.store import Store

def run(text):
    s = Store([{"id": "a", "stock": 1}, {"id": "b", "stock": 1}])
    fd, p = tempfile.mkstemp(); os.write(fd, text.encode()); os.close(fd)
    try:
        import_stock(s, p)
        return s, None
    except Exception as e:
        return s, e

s, e = run("sku,count\na,4\nzzz,1\n")
print("first", "ok" if e is not None and s.get("a")["stock"] == 1 else "BAD")
s, e = run("sku,count\na,4\nb,-3\n")
print("second", "ok" if isinstance(e, ValueError) and s.get("a")["stock"] == 1 and s.get("b")["stock"] == 1 else "BAD")
