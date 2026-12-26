from widgets.pricing import discounted, formatted, refunded, total
assert discounted(999, 10) == 899 and formatted(1250, "USD") == "$12.50" and refunded(5, 9) == 0
try: formatted(1, "XXX")
except ValueError: print("both sides kept")
