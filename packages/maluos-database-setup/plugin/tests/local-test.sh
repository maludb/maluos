#!/bin/bash
# maluos-dbserver-setup on this host, without a VM: the scripts drive the real
# first-boot code against a throwaway PostgreSQL 18 cluster (maludb_core installed). Proves the interview's
# refusals, the configuration written beside the keys it does not own, provisioning, the verification's path of
# an office (the admin role over TLS, a database from the template), the export, a client added, a certificate
# made again for a new name, an ordinary server's cluster started again, an office refused, and that no script
# prints the admin role's password; then the hand-off: the instructions carry every value and no secret.
#
#   tests/local-test.sh          (KEEP=1 keeps the cluster and the work directory)
#
# First boot's code comes from a checkout of maludb/maluos (MALUOS_SRC, default ~/maluos) or, without one, from the
# installed maluos-firstboot (/usr/lib/maluos, /usr/bin/maluctl).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=/var/tmp/maluos-dbsetup-test; CL=maluosdbs; PORT=${PORT:-5441}
S=$ROOT/scripts
FB=${MALUOS_SRC:-$HOME/maluos}/packages/maluos-firstboot
fail=0; n=0
ok()   { n=$((n+1)); echo "  ok   $*"; }
bad()  { n=$((n+1)); fail=$((fail+1)); echo "  FAIL $*"; }
check(){ if (set +o pipefail; eval "$2"); then ok "$1"; else bad "$1"; fi; }

sudo -n true 2>/dev/null || { echo "needs passwordless sudo"; exit 2; }
[ -f /usr/share/postgresql/18/extension/maludb_core.control ] || { echo "needs PostgreSQL 18 with maludb_core"; exit 2; }
cleanup() { sudo pg_dropcluster --stop 18 $CL 2>/dev/null; sudo rm -rf "/etc/postgresql/18/$CL" "$W"; }
cleanup
sudo mkdir -p "$W"; sudo chmod 755 "$W"; sudo chown "$(id -un)" "$W"
mkdir -p "$W/lib" "$W/out"
if [ -f "$FB/lib/maluos_provision.py" ]; then cp "$FB/lib/maluos_provision.py" "$FB/lib/maluos_tls.py" "$FB/bin/maluctl" "$W/lib/"; echo "first boot's code: $FB"
elif [ -f /usr/lib/maluos/maluos_provision.py ]; then cp /usr/lib/maluos/maluos_provision.py /usr/lib/maluos/maluos_tls.py /usr/bin/maluctl "$W/lib/"; echo "first boot's code: the installed maluos-firstboot"
else echo "needs first boot's code: MALUOS_SRC=<a checkout of maludb/maluos>, or the package maluos-firstboot"; exit 2; fi
ENVV="MALUOS_FIRSTBOOT_CONFIG=$W/firstboot.yaml MALUOS_STATE_DIR=$W/state MALUOS_SECRETS_DIR=$W/secrets MALUOS_DB_SERVER_DIR=$W/etc MALUOS_LIB=$W/lib PYTHONPATH=$W/lib MALUCTL_PLUGIN_DIR=/nonexistent MALUOS_KERNEL_ENV=$W/kernel.env MALUOS_DBSERVER_SETUP_LOG=$W/log MALUOS_DBSERVER_SETUP_ANYDIR=1 MALUOS_DBSERVER_SETUP_NO_UNITS=1 MALUOS_DBSERVER_SETUP_ONLY_CLUSTER=18/$CL MALUOS_DBSERVER_SETUP_ACCOUNTS=maluos"
R() { sudo env $ENVV "MALUCTL=python3 $W/lib/maluctl" "$@"; }          # a script as root with the test's paths
PSQL() { sudo -u postgres env PGCLUSTER=18/$CL psql -XAtq "$@"; }
HOST=$(hostname -s)

echo "== a scratch cluster 18/$CL on port $PORT; a configuration with keys the plugin does not own"
sudo pg_createcluster 18 $CL --port "$PORT" --start >/dev/null 2>&1 || { echo "pg_createcluster failed"; exit 1; }
cat > "$W/firstboot.yaml" <<YAML
# the operator's own comment
database: maludb
operators: []
listener: {enabled: false}
database_server:
  cluster: 18/$CL
components:
  maludb-os-core:
    enabled: false
YAML

echo "== before anything"
R $S/preflight.py > "$W/out/pre0.json" 2>&1
check "preflight: a fresh host, unconfigured, the cluster found" "python3 -c \"import json; d=json.load(open('$W/out/pre0.json')); assert d['firstboot']['kind']=='fresh' and d['phase']=='unconfigured' and d['cluster']['name']=='$CL' and d['cluster']['online'], d\""
check "preflight proposes the answers: a name, the network this server is on, the arguments for configure" "python3 -c \"import json,ipaddress; p=json.load(open('$W/out/pre0.json'))['proposal']; assert p['name'] and ipaddress.ip_network(p['clients'][0]).num_addresses > 1 and p['arguments'].startswith('--clients ') and '--reset-cluster' not in p['arguments'], p\""
check "verify refuses a host that is not a database server" "! R $S/verify.py > $W/out/v0.log 2>&1 && grep -q 'not a provisioned database server' $W/out/v0.log"
check "provision refuses a configuration without the role" "! R $S/provision.sh > $W/out/p0.log 2>&1 && grep -q 'does not say role: database-server' $W/out/p0.log"

echo "== the interview's refusals"
check "no clients" "! R $S/configure.py --check --names db-1.example.lan > $W/out/c1.log 2>&1 && grep -q 'FAIL  no clients' $W/out/c1.log"
check "every address, a name for a client, an overlay name, a bad name, a foreign listen address" \
  "! R $S/configure.py --check --clients 0.0.0.0/0,kernel.example.lan --names db-1.internal,bad_name --listen 203.0.113.9 > $W/out/c2.log 2>&1 && [ \$(grep -c '^FAIL' $W/out/c2.log) = 6 ] && grep -q 'admits every address' $W/out/c2.log && grep -q 'overlay name' $W/out/c2.log && grep -q 'not an address of this server' $W/out/c2.log"
check "a refused --apply writes nothing" "! R $S/configure.py --apply --clients 0.0.0.0/0 > /dev/null 2>&1 && ! grep -q '^role:' $W/firstboot.yaml"
check "--check shows the block and writes nothing" "R $S/configure.py --check --clients 192.0.2.20 --names db-1.example.lan > $W/out/c3.log 2>&1 && grep -q 'role: database-server' $W/out/c3.log && ! grep -q '^role:' $W/firstboot.yaml"

echo "== configure, provision, verify"
check "--apply: the role and the block, a dated copy kept" "R $S/configure.py --apply --clients 192.0.2.20 --names db-1.example.lan > $W/out/c4.log 2>&1 && ls $W/firstboot.yaml.before-dbserver-setup-* >/dev/null"
check "the file: the plugin's two keys, every other key and the operator's comment as they were, the test's cluster kept" \
  "python3 -c \"import yaml; d=yaml.safe_load(open('$W/firstboot.yaml')); b=d['database_server']; assert d['role']=='database-server' and b=={'cluster':'18/$CL','listen':'0.0.0.0','clients':['192.0.2.20'],'names':['db-1.example.lan']} and d['operators']==[] and d['components']['maludb-os-core']['enabled'] is False, d\" && grep -q '^# the operator.s own comment' $W/firstboot.yaml"
R $S/provision.sh > "$W/out/p1.log" 2>&1
check "provision.sh ran first boot to its summary and showed the status" "sudo test -f $W/state/done && grep -q 'role:      database server' $W/out/p1.log && sudo sh -c 'ls $W/log/provision-*.log' >/dev/null"
R $S/verify.py > "$W/out/v1.log" 2>&1; rc=$?
check "verify: every check passes ($(grep -c '^PASS' $W/out/v1.log) lines)" "[ $rc = 0 ] && ! grep -q '^FAIL' $W/out/v1.log && grep -q '^PASS: 0 failed' $W/out/v1.log"
check "verify took an office's path: the admin role over TLS verified, the engine and vectors in a database from the template, a plain database, a role" \
  "grep -q 'logs in over TLSv1.3 with the certificate verified (as localhost), not a superuser' $W/out/v1.log && grep -q 'the engine answers in it' $W/out/v1.log && grep -q 'vectors work in it (1)' $W/out/v1.log && grep -q 'a plain database (the kernel.s)' $W/out/v1.log"
check "and left nothing behind" "[ \"\$(PSQL -c \"select count(*) from pg_database where datname like 'maluos_setup_check%'\")\" = 0 ] && [ \"\$(PSQL -c \"select count(*) from pg_roles where rolname like 'maluos_setup_check%'\")\" = 0 ]"
R $S/preflight.py --report > "$W/out/r1.md" 2>&1; rc=$?
check "the report: ready, the name in the certificate, the client, the fingerprint" "[ $rc = 0 ] && grep -q ': ready' $W/out/r1.md && grep -q 'db-1.example.lan' $W/out/r1.md && grep -q '192.0.2.20' $W/out/r1.md && grep -Eq 'Fingerprint \| .([0-9A-F]{2}:){31}' $W/out/r1.md"

echo "== a superuser login first boot made for this host's account (it blocks a tenant of that name)"
ME_USER=maluos    # an ISO install's account, and the default tenant name
PSQL -c "CREATE ROLE \"$ME_USER\" LOGIN SUPERUSER" >/dev/null
check "verify fails on it and roles.py --check names it" "! R $S/verify.py > $W/out/vs.log 2>&1 && grep -q 'FAIL  superuser logins of this host.s Linux accounts: $ME_USER' $W/out/vs.log && ! R $S/roles.py --check > $W/out/rs.log 2>&1 && grep -q 'cannot provision here' $W/out/rs.log"
check "provision.sh removes it; verify passes; a superuser that is not a Linux account is left alone" \
  "PSQL -c 'CREATE ROLE dba_kept SUPERUSER' >/dev/null && R $S/provision.sh > $W/out/ps.log 2>&1 && grep -q 'dropped the superuser login $ME_USER' $W/out/ps.log && [ \"\$(PSQL -c \"select string_agg(rolname, ',' order by rolname) from pg_roles where rolsuper\")\" = 'dba_kept,postgres' ] && R $S/verify.py > $W/out/vs2.log 2>&1 && grep -q 'no superuser but postgres (and dba_kept' $W/out/vs2.log; PSQL -c 'DROP ROLE dba_kept' >/dev/null"
check "configure wrote operators: none, so first boot makes no such login again" "grep -q '^operators: \[\]' $W/firstboot.yaml"

echo "== the hand-over"
R $S/export.sh "$W/export" > "$W/out/e1.log" 2>&1
check "export: the credential 600 in a 700 directory, the certificate, the office's block naming the LAN name" \
  "[ \"\$(sudo stat -c %a $W/export)\" = 700 ] && [ \"\$(sudo stat -c %a $W/export/db-admin.txt)\" = 600 ] && sudo grep -q 'BEGIN CERTIFICATE' $W/export/db-ca.pem && sudo grep -q 'host: db-1.example.lan' $W/export/database-server.yaml && sudo test -s $W/export/db-server.json && grep -q 'connects to this server as: db-1.example.lan' $W/out/e1.log"
check "export refuses a shared directory" "! sudo env MALUCTL=true $S/export.sh /tmp/x > $W/out/e2.log 2>&1 && grep -q 'readable by others' $W/out/e2.log"

echo "== the connection instructions"
R $S/handoff.py --dir "$W/export" --kernel 192.0.2.20 --operator alice --write > "$W/out/h1.md" 2> "$W/out/h1.err"; rc=$?
check "handoff: the kernel server's steps with this server's name, the copy command, the check, apply and provision" \
  "[ $rc = 0 ] && grep -q '^## The kernel server (192.0.2.20)' $W/out/h1.md && grep -qF 'sudo scp -p $W/export/db-admin.txt $W/export/db-ca.pem $W/export/db-server.json alice@192.0.2.20:' $W/out/h1.md && grep -q 'maluos-appserver-setup and follow its SETUP.md' $W/out/h1.md && grep -q 'maluctl office-setup database --check --host db-1.example.lan --port $PORT --credential /root/db-admin.txt --ca /root/db-ca.pem' $W/out/h1.md && grep -q 'maluctl office-setup database --apply --host db-1.example.lan' $W/out/h1.md && grep -q 'sudo maluctl provision --force' $W/out/h1.md"
check "handoff: the fingerprint, the admitted address, backups said, and no application-server section" \
  "grep -Eq 'fingerprint \(SHA-256\) \| .([0-9A-F]{2}:){31}' $W/out/h1.md && grep -q 'Admitted addresses | 192.0.2.20' $W/out/h1.md && grep -q 'Backups are not set up' $W/out/h1.md && ! grep -q 'without a kernel' $W/out/h1.md"
check "handoff --write: CONNECT.md beside the files, the same text" "sudo cmp -s $W/export/CONNECT.md $W/out/h1.md"
check "handoff: db-server.json for the other server's setup: the name, the port, the fingerprint, no secret" \
  "sudo python3 -c \"import json; d=json.load(open('$W/export/db-server.json')); assert d['name']=='db-1.example.lan' and d['port']==$PORT and d['admin']=='maluos_admin' and len(d['fingerprint'])==95 and d['address'], d\" && [ \"\$(sudo stat -c %a $W/export/db-server.json)\" = 644 ]"
check "handoff refuses an address that is not admitted, a name for an address, and a directory without the export" \
  "! R $S/handoff.py --dir $W/export --app 192.0.2.99 > $W/out/h2.log 2>&1 && grep -q 'FAIL  192.0.2.99 is not admitted' $W/out/h2.log && grep -q 'add-client 192.0.2.99' $W/out/h2.log && ! R $S/handoff.py --dir $W/export --kernel kernel.example.lan > $W/out/h3.log 2>&1 && grep -q 'is not an address' $W/out/h3.log && ! R $S/handoff.py --dir $W/nothing > $W/out/h4.log 2>&1 && grep -q 'run export.sh first' $W/out/h4.log"
R $S/handoff.py --dir "$W/export" > "$W/out/h5.md" 2>&1
check "handoff with no address: a section for each kind, the address to fill in, an application server's join steps" \
  "grep -q '^## The kernel server$' $W/out/h5.md && grep -q '^## An application server without a kernel$' $W/out/h5.md && grep -q 'add-client ADDRESS' $W/out/h5.md && grep -q 'office-setup application-server --apply --kernel' $W/out/h5.md"
check "preflight --look without root: MaluOS or not, the packages, and that a clone cannot become root" \
  "env $ENVV $S/preflight.py --look > $W/out/look.log 2>&1; grep -q '^packages:' $W/out/look.log && grep -q 'NOT root-owned (a clone' $W/out/look.log && grep -q '^next:' $W/out/look.log"

echo "== later: one more server; a new name"
R $S/configure.py --apply --add-client 192.0.2.21 > "$W/out/c5.log" 2>&1
R $S/preflight.py > "$W/out/pre2.json" 2>&1
check "a client added: the others kept, preflight says the configuration changed" "python3 -c \"import json,yaml; d=json.load(open('$W/out/pre2.json')); assert d['phase']=='configuration-changed', d['phase']; assert yaml.safe_load(open('$W/firstboot.yaml'))['database_server']['clients']==['192.0.2.20','192.0.2.21']\""
PW1=$(sudo cat $W/secrets/db-admin.password); FP1=$(sudo openssl x509 -in $W/etc/server.crt -noout -fingerprint -sha256)
R $S/provision.sh > "$W/out/p2.log" 2>&1
check "provisioned: pg_hba admits both, the password and the certificate are the same" \
  "[ \"\$(sudo grep -c '^hostssl all all 192.0.2.2[01]/32' /etc/postgresql/18/$CL/pg_hba.conf)\" = 2 ] && [ \"\$(sudo cat $W/secrets/db-admin.password)\" = \"$PW1\" ] && [ \"\$(sudo openssl x509 -in $W/etc/server.crt -noout -fingerprint -sha256)\" = \"$FP1\" ]"
check "a name the certificate lacks is refused without --new-certificate" "! R $S/configure.py --apply --names db-1.example.lan,data.example.lan > $W/out/c6.log 2>&1 && grep -q 'does not carry data.example.lan' $W/out/c6.log"
R $S/configure.py --apply --names db-1.example.lan,data.example.lan --new-certificate > "$W/out/c7.log" 2>&1; R $S/provision.sh > "$W/out/p3.log" 2>&1
check "with it: a new certificate carrying both names, the old one set aside, verify passes" \
  "[ \"\$(sudo openssl x509 -in $W/etc/server.crt -noout -fingerprint -sha256)\" != \"$FP1\" ] && sudo openssl x509 -in $W/etc/server.crt -noout -ext subjectAltName | grep -q 'DNS:data.example.lan' && sudo sh -c 'ls $W/etc/server.crt.replaced-*' >/dev/null && R $S/verify.py > $W/out/v2.log 2>&1"
check "--remove-client" "R $S/configure.py --apply --remove-client 192.0.2.21 > /dev/null 2>&1 && R $S/provision.sh > /dev/null 2>&1 && [ \"\$(sudo grep -c '^hostssl all all 192.0.2' /etc/postgresql/18/$CL/pg_hba.conf)\" = 1 ]"

echo "== no secret in any output"
check "the admin role's password is in no script's output, no log and not in CONNECT.md" "! grep -rqF -- \"$PW1\" $W/out && ! sudo grep -rqF -- \"$PW1\" $W/log && ! sudo grep -qF -- \"$PW1\" $W/export/CONNECT.md $W/export/db-server.json"

echo "== a server that first boot made an ordinary server"
PSQL -c "CREATE DATABASE old_office_data" >/dev/null
sudo python3 -c "import json; p='$W/state/done'; d=json.load(open(p)); d.update(role=None, tenant='maluos', components={'maluos-vault': {'ok': True}}, database_server=None); json.dump(d, open(p,'w'))"
sudo sed -i '/^role:/d' "$W/firstboot.yaml"
check "preflight names it" "R $S/preflight.py --human > $W/out/h3.log 2>&1; grep -q 'this host is: server' $W/out/h3.log && grep -q 'phase:       ordinary-server' $W/out/h3.log"
check "holding another database it is NOT a new install, and preflight says why" "grep -q 'NOT a new install (databases besides first boot.s own: old_office_data)' $W/out/h3.log && grep -q 'TYPED BY THE OPERATOR' $W/out/h3.log && R $S/preflight.py | python3 -c \"import json,sys; r=json.load(sys.stdin)['proposal']['reset_cluster']; assert r['needed'] and not r['new_install'], r\""
PSQL -c "DROP DATABASE old_office_data" >/dev/null
check "with only first boot's own database, provisioned just now: a new install, the reset in the proposed arguments" "R $S/preflight.py --human > $W/out/h3b.log 2>&1; grep -q 'a new install made as an ordinary server' $W/out/h3b.log && grep -q -- '--reset-cluster --confirm $HOST' $W/out/h3b.log"
PSQL -c "CREATE DATABASE old_office_data" >/dev/null
check "configure refuses it and says the two ways out" "! R $S/configure.py --apply --clients 192.0.2.20 --names db-1.example.lan > $W/out/c8.log 2>&1 && grep -q 'reset-cluster --confirm $HOST' $W/out/c8.log && grep -q 'reinstall' $W/out/c8.log"
check "--reset-cluster without the host's name is refused; the data is still there" "! R $S/configure.py --apply --clients 192.0.2.20 --names db-1.example.lan --reset-cluster --confirm yes > $W/out/c9.log 2>&1 && [ \"\$(PSQL -c \"select count(*) from pg_database where datname='old_office_data'\")\" = 1 ]"
R $S/configure.py --apply --clients 192.0.2.20 --names db-1.example.lan --reset-cluster --confirm "$HOST" > "$W/out/c10.log" 2>&1; rc=$?
check "with it: the cluster dropped and made again on its port, empty; first boot's old record set aside" \
  "[ $rc = 0 ] && [ \"\$(PSQL -c \"select count(*) from pg_database where datname in ('old_office_data','maludb')\")\" = 0 ] && [ \"\$(PSQL -c 'show port')\" = $PORT ] && sudo sh -c 'ls $W/state/done.ordinary-server-*' >/dev/null && ! sudo test -f $W/state/done"
R $S/provision.sh > "$W/out/p4.log" 2>&1; R $S/verify.py > "$W/out/v3.log" 2>&1; rc=$?
check "provisioned as a database server on the empty cluster; verify passes" "[ $rc = 0 ] && grep -q '^PASS: 0 failed' $W/out/v3.log"

echo "== an office"
touch "$W/kernel.env"
check "a host with the kernel is refused, with or without --reset-cluster" \
  "sudo python3 -c \"import json; p='$W/state/done'; d=json.load(open(p)); d.update(role=None, tenant='maluos'); json.dump(d, open(p,'w'))\"; ! R $S/configure.py --apply --clients 192.0.2.20 --reset-cluster --confirm $HOST > $W/out/c11.log 2>&1 && grep -q 'it is an office' $W/out/c11.log && [ \"\$(PSQL -c \"select count(*) from pg_database where datname='maludb'\")\" = 1 ]"

echo
[ -n "${KEEP:-}" ] || cleanup
if [ $fail = 0 ]; then echo "PASS: $n checks"; else echo "FAIL: $fail of $n checks"; exit 1; fi
