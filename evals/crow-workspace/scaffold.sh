#!/usr/bin/env bash
# Scaffold for the crow-workspace case (runs only under --scaffold): a dev
# root with acme/widgets cloned under Acme/ (fetching from a local remote),
# and the fake crow and gh first on PATH.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "$here/../_fakes/install.sh" --dev-root --repo Acme/widgets
