#!/bin/bash
# maluos-database-setup on this host, without a VM (docs/database-setup.md). The plugin is vendored from
# github.com/maludb/maluos-dbserver-setup and so is its test: this runs the vendored test against this
# tree's first boot code, so a change to either side is caught here.
#
#   tests/database-setup-local-test.sh          (KEEP=1 keeps the cluster and the work directory)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MALUOS_SRC=$ROOT exec "$ROOT/packages/maluos-database-setup/plugin/tests/local-test.sh" "$@"
