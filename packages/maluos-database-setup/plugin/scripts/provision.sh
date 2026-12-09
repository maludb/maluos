#!/bin/bash
# provision.sh: run first boot again for the edited configuration and show what it left.
#
#   provision.sh            maluctl provision --force, its output kept in /var/log/maluos-dbserver-setup/, then maluctl db status
#   provision.sh --status   maluctl db status only
#
# Refuses while maluos-firstboot is still running, and on a host whose configuration does not say
# role: database-server (configure.py --apply first). Every step of first boot checks before it acts: the
# admin role keeps its password, the certificate is kept, PostgreSQL restarts only when its configuration changed
# and is reloaded at the end (a replaced certificate is read then; no session is dropped).
set -euo pipefail
die() { printf 'ERROR %s\n' "$*" >&2; exit "${2:-1}"; }
ME=$(readlink -f "$0")
if [ "$(id -u)" -ne 0 ]; then
  sudo -n -l "$ME" >/dev/null 2>&1 && exec sudo -n "$ME" "$@"
  die "needs root: sudo $ME $*" 97
fi
CONFIG=${MALUOS_FIRSTBOOT_CONFIG:-/etc/maluos/firstboot.yaml}
MALUCTL=${MALUCTL:-maluctl}
LOG_DIR=${MALUOS_DBSERVER_SETUP_LOG:-/var/log/maluos-dbserver-setup}
[ -f "$CONFIG" ] || die "$CONFIG is missing: this is not a MaluOS server"
if [ "${1:-}" = "--status" ]; then exec $MALUCTL db status; fi
grep -Eq '^role:[[:space:]]*database-server[[:space:]]*(#.*)?$' "$CONFIG" || die "$CONFIG does not say role: database-server; run configure.py --apply first"
sub=$(systemctl show -p SubState --value maluos-firstboot 2>/dev/null || true)
[ "$sub" = "running" ] && die "maluos-firstboot is still running; wait for it (systemctl show -p SubState --value maluos-firstboot says exited when done)"
mkdir -p "$LOG_DIR"; chmod 750 "$LOG_DIR"
log="$LOG_DIR/provision-$(date -u +%Y%m%dT%H%M%SZ).log"
echo "maluctl provision --force  (log: $log)"
set +e
$MALUCTL provision --force 2>&1 | tee "$log"
rc=${PIPESTATUS[0]}
set -e
chmod 640 "$log"
[ "$rc" -eq 0 ] || die "provisioning failed (exit $rc); the lines above name the step. Fix it and run provision.sh again: every step is safe to repeat." "$rc"
# no superuser but postgres: the logins first boot made for this host's accounts go (roles.py says why)
"$(dirname "$ME")/roles.py" --fix || echo "NOTE  roles.py could not remove a superuser login; verify.py will report it"
# first boot restarts PostgreSQL only when its configuration files changed; a certificate replaced at the same path
# (configure.py --new-certificate, or the company's renewed one) is read on a reload, which drops no session
STATE=${MALUOS_STATE_DIR:-/var/lib/maluos/firstboot}
cl=$(python3 -c 'import json,sys; print((json.load(open(sys.argv[1])).get("database_server") or {}).get("cluster") or "")' "$STATE/done" 2>/dev/null || true)
if [ -n "$cl" ]; then pg_ctlcluster "${cl%/*}" "${cl#*/}" reload >/dev/null 2>&1 && echo "PostgreSQL $cl reloaded (the certificate is read again)" || echo "NOTE  could not reload PostgreSQL $cl: sudo systemctl reload postgresql@${cl%/*}-${cl#*/}"; fi
echo; $MALUCTL db status
