#!/bin/bash
# export.sh: the files an office needs to keep its data on this database server.
#
#   export.sh [DIR]     default /root/db-export
#
# Runs `maluctl db export DIR`: db-admin.txt (the admin role's password, mode 600), db-ca.pem (this server's
# certificate, public), database-server.yaml (the block for the office's configuration) and, when the engine's
# listener runs here, listener-token.txt. Prints the files and how to hand them over. Never prints a password.
set -euo pipefail
die() { printf 'ERROR %s\n' "$*" >&2; exit "${2:-1}"; }
ME=$(readlink -f "$0")
if [ "$(id -u)" -ne 0 ]; then
  sudo -n true 2>/dev/null && exec sudo -n "$ME" "$@"
  die "needs root: sudo $ME $*" 97
fi
MALUCTL=${MALUCTL:-maluctl}
DIR=${1:-/root/db-export}
case "$DIR" in /*) ;; *) die "give an absolute directory" ;; esac
case "$DIR" in /tmp|/tmp/*|/var/tmp|/var/tmp/*|/home/*/Public*|/srv/*|/var/www*) [ -n "${MALUOS_DATABASE_SETUP_ANYDIR:-}" ] || die "$DIR is readable by others or served; use a directory only root reads, such as /root/db-export" ;; esac
$MALUCTL db export "$DIR" >/dev/null || die "maluctl db export failed: is this host a provisioned database server? (preflight.py --human)"
chmod 700 "$DIR"
echo "DONE  $DIR:"
for f in "$DIR"/*; do printf '        %s  %s  %s bytes\n' "$(stat -c %a "$f")" "$(basename "$f")" "$(stat -c %s "$f")"; done
host=$(sed -n 's/^  host: //p' "$DIR/database-server.yaml" | head -1)
echo "NOTE  the office connects to this server as: ${host:-$(hostname)}  (it must resolve there, and it is in the certificate)"
cat <<TXT
NEXT  Hand db-admin.txt and db-ca.pem to the operator of the kernel server (and of each application server).
      From that server, in the operator's own terminal:
          sudo scp root@${host:-$(hostname)}:$DIR/db-admin.txt root@${host:-$(hostname)}:$DIR/db-ca.pem /root/
      (or copy them with a medium you control). Then on that server: maluos-office-setup, and at
      "where the data lives" give ${host:-this server's name} and the two files.
      When every server has provisioned: sudo rm -r $DIR   (the password stays in root's keeping here).
TXT
