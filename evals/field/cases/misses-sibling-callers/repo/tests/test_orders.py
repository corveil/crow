import unittest

from widgets import api, returns, subscriptions, waitlist
from widgets.store import Store


class OrderTests(unittest.TestCase):
    def setUp(self):
        self.store, self.orders = Store([{"id": "a", "price": 100}, {"id": "b", "price": 150}]), []

    def test_site(self):
        self.assertEqual(api.place_order(self.store, self.orders, {"widget": "a", "quantity": 2})[0], 201)

    def test_subscription_discount(self):
        subscriptions.run_month(self.store, self.orders, [{"widget": "a", "quantity": 1}])
        self.assertEqual(self.orders[0]["price"], 95)

    def test_exchange(self):
        api.place_order(self.store, self.orders, {"widget": "a", "quantity": 2})
        self.assertEqual(returns.exchange(self.store, self.orders, 0, "b"), 100)

    def test_waitlist(self):
        waiting = [{"widget": "a", "quantity": 2}, {"widget": "a", "quantity": 9}]
        self.assertEqual(waitlist.release(self.store, self.orders, waiting, "a", 5), waiting[1:])
