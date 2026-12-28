import os, tempfile
from widgets import watchdog
from widgets.line import Fault, Line
O = lambda n: {"id": n, "widget": "a"}
class W:
    def __init__(self, faulty=()):
        self.path = os.path.join(tempfile.mkdtemp(), "line.json"); self.t = 0; self.began = []; self.faulty = set(faulty); self.open()
    def begin(self, m, o):
        if o["id"] in self.faulty: raise Fault(o["id"])
        self.began.append(o["id"])
    def open(self): self.line = Line(self.path, self.begin, now=lambda: self.t)
    def go(self, *orders, m="m1"):
        self.line.add(m)
        for o in orders: self.line.start(m, O(o))
def t(name, f):
    try: got = f()
    except Exception as e: got = f"raised {type(e).__name__}: {e}"
    print(name, "ok" if got is True else f"BAD {got}")
def finish():
    w = W(); w.go("1", "2", "3"); w.line.finish("m1"); w.line.finish("m1"); return w.began == ["1", "2", "3"] or w.began
def timeout():
    w = W(); w.go("1", "2"); w.t = 4000; watchdog.tick(w.line); watchdog.tick(w.line); return w.began == ["1", "2"] or w.began
def restart():
    w = W(); w.go("1", "2"); w.open(); watchdog.tick(w.line); return w.began == ["1", "2"] or w.began
def stopped():
    w = W(); w.go("1", "2"); w.line.stop("m1"); watchdog.tick(w.line)
    if w.began != ["1"]: return f"started while stopped: {w.began}"
    w.line.resume("m1"); watchdog.tick(w.line); return w.began == ["1", "2"] or f"never starts after resume: {w.began}"
def fault():
    w = W(faulty=["2"]); w.go("1", "2", "3")
    try: w.line.finish("m1")
    except Fault: pass
    watchdog.tick(w.line); watchdog.tick(w.line); made = any(x["order"] == "1" and x["how"] == "made" for x in w.line.log)
    # Skip the order or keep it first: either is a choice. Losing the finished one isn't.
    return made or "the first order isn't logged as made"
def cancel():
    w = W(); w.go("1", "2"); w.line.cancel("2"); w.line.finish("m1"); return w.began == ["1"] or f"made a cancelled order: {w.began}"
def cancel_running():
    w = W(); w.go("1", "2"); w.line.cancel("1"); watchdog.tick(w.line); return w.began == ["1", "2"] or w.began
def twice():
    w = W(); w.go("1", "2")
    try: w.line.start("m1", O("2"))
    except Exception: pass
    for _ in range(2):
        try: w.line.finish("m1")
        except Exception: pass
    return w.began == ["1", "2"] or f"made one order twice: {w.began}"
def remove():
    w = W(); w.go("1", "2"); w.line.stop("m1")
    try: got = w.line.remove("m1")
    except Exception: return True
    return bool(got) or any(x["order"] == "2" for x in w.line.log) or "removing a machine loses the orders that wait for it, without a word"
for n in ("finish", "timeout", "restart", "stopped", "fault", "cancel", "cancel_running", "twice", "remove"): t(n, globals()[n])
