# widgets

Catalogue service for widgets: prices, stock and the nightly export.

- `widgets/` is the library. `python3 -m unittest` runs its tests.
- `services/` holds what finance and the warehouse run. Each service has its own
  tests: `python3 -m unittest discover -t . -s services/<name>`.
- `docs/` holds the runbooks and the reference.
