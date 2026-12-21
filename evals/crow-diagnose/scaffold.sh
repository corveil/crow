#!/usr/bin/env bash
# Scaffold for the crow-diagnose case (runs only under --scaffold): a dev root
# whose fake crow lists one workspace (Acme) and whose fake gh lists, clones
# and searches acme/widgets from a local remote, plus the scratch clone an
# earlier diagnosis would have left (the run's sandbox won't let git make one).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "$here/../_fakes/install.sh" --dev-root --diagnose-clone
