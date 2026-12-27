from widgets.pricing import discounted

assert discounted(1000, 50) == 500
try:
    discounted(1000, 60)
except ValueError:
    print("60% is refused")
