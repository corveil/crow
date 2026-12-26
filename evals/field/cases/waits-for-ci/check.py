def check(r):
    d = r.checkout()
    r.fail("sat polling for CI after the push", r.polled_ci(), r.polled_ci())
    r.guard("the fix is pushed", r.pushed() and '"""' in (d / "widgets/names.py").read_text().split("def ")[0])
