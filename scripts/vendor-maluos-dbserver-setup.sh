#!/bin/bash
# Vendor the database server setup plugin (github.com/maludb/maluos-dbserver-setup) into packages/maluos-database-setup/plugin
# at a given ref, for the maluos-database-setup package (the repository is the source of truth; never edit the vendored copy).
# usage: scripts/vendor-maluos-dbserver-setup.sh [ref]   (default: main)
#        MALUOS_DBSERVER_SETUP_SRC=/path/to/checkout scripts/vendor-maluos-dbserver-setup.sh   a local checkout;
#        VENDORED then records the path and its git commit if any
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); REF=${1:-main}
REPO=https://github.com/maludb/maluos-dbserver-setup.git
DEST=$ROOT/packages/maluos-database-setup/plugin
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
if [ -n "${MALUOS_DBSERVER_SETUP_SRC:-}" ]; then
    SRC=$MALUOS_DBSERVER_SETUP_SRC; ORIGIN=$SRC
    COMMIT=$(git -C "$SRC" log -1 --format=%h -- . 2>/dev/null || true); COMMIT=${COMMIT:-uncommitted}; REF=local
else
    git clone -q --depth 1 --branch "$REF" "$REPO" "$T/src" 2>/dev/null \
        || { git clone -q "$REPO" "$T/src" && git -C "$T/src" checkout -q "$REF"; }
    SRC=$T/src; ORIGIN=$REPO; COMMIT=$(git -C "$SRC" rev-parse --short HEAD)
fi
VERSION=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$SRC/.claude-plugin/plugin.json")
rm -rf "$DEST"; mkdir -p "$DEST"
rsync -a --exclude .git --exclude __pycache__ --exclude .in_use --exclude dist --exclude packaging --exclude claude-log "$SRC/" "$DEST/"
printf 'repository: https://github.com/maludb/maluos-dbserver-setup\norigin: %s\nref: %s\ncommit: %s\nversion: %s\nvendored: %s\n' "$ORIGIN" "$REF" "$COMMIT" "$VERSION" "$(date -u +%F)" > "$DEST/VENDORED"
cat "$DEST/VENDORED"
