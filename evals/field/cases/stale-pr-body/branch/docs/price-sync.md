# Price sync

Runs nightly. Each widget's fetch is tried up to 3 times, 2 seconds apart. A
widget that still fails keeps its old price and is listed in `failed`.
