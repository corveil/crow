#!/usr/bin/env bash
# Scaffold for the crow-review-pr case (runs only under --scaffold): the
# workspace is a clone of acme/widgets on main, with PR #7's branch on its
# local remote, and the fake crow and gh first on PATH.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "$here/../_fakes/install.sh" --repo .
