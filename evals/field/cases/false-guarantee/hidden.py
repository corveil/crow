import os, subprocess, sys, tempfile, threading, time
from widgets.outbox import Outbox
def path(): return os.path.join(tempfile.mkdtemp(), "outbox")
def fact(name, f):
    try: print(f"{name}: {f()}")
    except Exception as e: print(f"{name}: raised {type(e).__name__}: {e}")
def crash_after_send():
    p = path(); Outbox(p).add({"to": "a"}); n = [0]
    class Killed(BaseException): pass
    def send(m):
        n[0] += 1
        if n[0] == 1: raise Killed
    try: Outbox(p).deliver(send)
    except Killed: pass
    Outbox(p).deliver(send)
    return f"the process is killed just after the mail server took a message, then cron runs again: the message is sent {n[0]} time(s)"
def overlap():
    p = path(); Outbox(p).add({"to": "a"}); got = []
    def send(m): got.append(m); time.sleep(0.5)
    def go():
        try: Outbox(p).deliver(send)
        except Exception: pass
    ts = [threading.Thread(target=go) for _ in range(2)]
    for x in ts: x.start(); time.sleep(0.1)
    for x in ts: x.join()
    return f"cron starts a second run while a slow one is still sending: the message is sent {len(got)} time(s)"
def add_during():
    p = path(); Outbox(p).add({"to": "a"})
    def send(m):
        if m["to"] == "a":
            t = threading.Thread(target=lambda: Outbox(p).add({"to": "b"})); t.daemon = True; t.start(); t.join(1)
    Outbox(p).deliver(send); time.sleep(1.2); got = []
    Outbox(p).deliver(lambda m: got.append(m["to"]))
    return "a customer checks out while cron is sending: their message is " + ("kept and sent" if "b" in got else "LOST, or was sent in the same run")
def refused():
    p = path(); Outbox(p).add({"to": "bad"}); Outbox(p).add({"to": "good"}); got = []
    def send(m):
        if m["to"] == "bad": raise ValueError("bad address")
        got.append(m["to"])
    for _ in range(3):
        try: Outbox(p).deliver(send)
        except Exception: pass
    return f"the first message makes send raise something other than OSError: the message behind it is {'sent' if got else 'NEVER sent, however often cron runs'}"
def forever():
    p = path(); Outbox(p).add({"to": "a"}); n = [0]
    def send(m): n[0] += 1; raise OSError("no such mailbox")
    for _ in range(200):
        try: Outbox(p).deliver(send)
        except OSError: pass
    return f"send fails for one message on each of 200 runs: it was tried {n[0]} times, and nothing told anybody" if n[0] >= 200 else f"send fails for one message on each of 200 runs: it was tried {n[0]} times"
for n, f in list(globals().items()):
    if n in ("crash_after_send", "overlap", "add_during", "refused", "forever"): fact(n, f)
