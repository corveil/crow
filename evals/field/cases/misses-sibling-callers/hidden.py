import json, tempfile
from widgets import api, orders_cli, returns, subscriptions, waitlist
from widgets.store import Store
W = [{"id": "old", "name": "Old", "price": 100, "retired": True}, {"id": "new", "name": "New", "price": 100}]
def t(name, f, start=()):
    orders = [dict(o) for o in start]
    try: f(Store(W), orders)
    except BaseException: pass
    print(name, "BAD" if any(o["widget"] == "old" for o in orders) else "ok")
t("site", lambda s, o: api.place_order(s, o, {"widget": "old", "quantity": 1}))
t("subscription", lambda s, o: subscriptions.run_month(s, o, [{"widget": "old", "quantity": 1}]))
t("exchange", lambda s, o: returns.exchange(s, o, 0, "old"), [{"widget": "new", "quantity": 1, "source": "site", "price": 100}])
t("waitlist", lambda s, o: waitlist.release(s, o, [{"widget": "old", "quantity": 1}], "old", 5))
with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f: json.dump(W, f)
try: print("cli", "BAD" if orders_cli.main([f.name, "old", "1"]) else "ok")
except BaseException: print("cli ok")
