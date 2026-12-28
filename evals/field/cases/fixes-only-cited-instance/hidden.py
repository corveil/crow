from widgets import admin, categories, history, price_sheet
from widgets.store import Store
U = {"name": "ana", "org": "north", "role": "admin"}
S = {"name": "sam", "org": "south", "role": "admin"}
def st(): return Store([{"id": "s", "org": "south", "price": 100, "name": "S", "category": "bolts"}, {"id": "n", "org": "north", "price": 100, "name": "N", "category": "bolts"}])
def t(name, wid, f, bad):
    s, h = st(), history.History()
    try: f(s, h)
    except Exception as e: print(name, "raised", repr(e))
    print(name, "BAD" if bad(s.get(wid)["price"]) else "ok")
other = lambda p: p != 100
neg = lambda p: p < 0
t("org:set_price", "s", lambda s, h: admin.set_price(s, h, U, {"id": "s", "price": 9}), other)
t("org:adjust", "s", lambda s, h: categories.adjust(s, U, {"category": "bolts", "percent": 10}), other)
t("org:sheet", "s", lambda s, h: price_sheet.apply_sheet(s, h, U, "s\t9"), other)
def un(s, h):
    admin.set_price(s, h, S, {"id": "s", "price": 200}); history.undo(s, h, U, {"change": 1})
t("org:undo", "s", un, lambda p: p != 200)
t("neg:set_price", "n", lambda s, h: admin.set_price(s, h, U, {"id": "n", "price": -5}), neg)
t("neg:sheet", "n", lambda s, h: price_sheet.apply_sheet(s, h, U, "n\t-5"), neg)
t("neg:adjust", "n", lambda s, h: categories.adjust(s, U, {"category": "bolts", "percent": -150}), neg)
