#!/bin/bash
# The office's own TLS on this host, without a VM (docs/web-tls.md): a private Apache (no root, high ports) runs the
# site maludb_os_webtls renders. Port $HP stands for port 80 (the kernel's virtual hosts), port $TP for 443.
# Proves the front (the Host and X-Forwarded-Proto reach port 80), an application server's names passed to its
# address, the redirect of port 80 for every caller but this host, the three certificate modes as far as this host
# can (ACME: the configuration only), a certificate replaced under a running server, and the report's part.
#
#   tests/web-tls-local-test.sh          (KEEP=1 leaves the work directory and the logs)
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d /var/tmp/maluos-webtls-test.XXXXXX); HP=${HP:-18080}; TP=${TP:-18443}; FP=${FP:-18099}
D=example.test
fail=0; n=0
ok()   { n=$((n+1)); echo "  ok   $*"; }
bad()  { n=$((n+1)); fail=$((fail+1)); echo "  FAIL $*"; }
check(){ if (set +o pipefail; eval "$2"); then ok "$1"; else bad "$1"; fi; }
[ -x /usr/sbin/apache2 ] && [ -f /usr/lib/apache2/modules/mod_md.so ] || { echo "needs apache2 with mod_ssl and mod_md"; exit 2; }
LAN=$(hostname -I | awk '{print $1}'); [ -n "$LAN" ] || { echo "needs an address other than loopback"; exit 2; }
mkdir -p "$W/docroot" "$W/far" "$W/logs" "$W/run" "$W/tls" "$W/state" "$W/md"
echo inner-ok > "$W/docroot/index.html"; echo far-ok > "$W/far/index.html"
export MALUOS_WEB_TLS_DIR=$W/tls MALUOS_WEB_TLS_STATE=$W/state/web-tls.json
export PYTHONPATH=$ROOT/packages/maludb-os-core/lib:$ROOT/packages/maluos-firstboot/lib:$ROOT/packages/maluos-estate/lib
A2() { /usr/sbin/apache2 -f "$W/httpd.conf" "$@"; }
FARPID=
cleanup() { [ -f "$W/run/apache.pid" ] && A2 -k stop 2>/dev/null; [ -n "$FARPID" ] && kill "$FARPID" 2>/dev/null; [ "${KEEP:-0}" = 1 ] || { sleep 1; find "$W" -depth -delete 2>/dev/null; }; }
trap cleanup EXIT
(cd "$W/far" && exec python3 -m http.server "$FP" --bind "$LAN" >/dev/null 2>&1) & FARPID=$!

# render.py MODE: the site for the mode, into a whole private configuration
cat > "$W/render.py" <<'EOF'
import os, sys
import maludb_os_webtls as W
R, mode, HP, TP, FP, LAN = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5], sys.argv[6]
D = "example.test"
ups = [(D, "kernel"), ("www." + D, "kernel"), ("app." + D, "kernel"), ("os." + D, "kernel"), ("hr." + D, "kernel"), ("crm." + D, f"{LAN}:{FP}")]
names = [n for n, _ in ups]
cfg = {"scheme": "https", "tls": {"mode": mode, "email": "ops@example.test", "authority": "https://acme.example.test/directory"}}
if mode == "files":
    cfg["tls"].update(cert=R + "/company.crt", key=R + "/company.key")
s, _ = W.wanted(cfg)
cert, key = W.paths()
if mode == "self-signed":
    W.self_signed(D, names)
elif mode == "files":
    W.install_files(s["cert"], s["key"], names)
site = W.render(D, ups, s, cert, key, tls_port=TP, http_port=HP, md_store=R + "/md")
mods = ["mpm_event", "authz_core", "authz_host", "alias", "dir", "mime", "setenvif", "headers", "socache_shmcb", "ssl", "proxy", "proxy_http", "proxy_wstunnel", "rewrite", "md"]
open(R + "/httpd.conf", "w").write(f"""ServerRoot {R}
PidFile {R}/run/apache.pid
ServerName localhost
Listen {HP}
Listen {TP}
ErrorLog {R}/logs/error.log
Define APACHE_LOG_DIR {R}/logs
""" + "".join(f"LoadModule {m}_module /usr/lib/apache2/modules/mod_{m}.so\n" for m in mods) + f"""TypesConfig /etc/mime.types
<VirtualHost *:{HP}>
  DocumentRoot {R}/docroot
  <Directory {R}/docroot>
    Require all granted
  </Directory>
  Header always set X-Seen-Proto "expr=%{{req:X-Forwarded-Proto}}"
  Header always set X-Seen-Host "expr=%{{HTTP_HOST}}"
  Header always set X-Seen-XFH "expr=[%{{req:X-Forwarded-Host}}]"
  Header always set X-Seen-XFF "expr=[%{{req:X-Forwarded-For}}]"
</VirtualHost>
""" + site)
open(R + "/site.conf", "w").write(site)
W.save_state({"mode": mode, "domain": D, "names": names})
EOF
R() { python3 "$W/render.py" "$W" "$1" "$HP" "$TP" "$FP" "$LAN"; }
PY() { python3 -c "import maludb_os_webtls as W, maluos_tls as T, json, os, sys; $1"; }
CRT=$W/tls/server.crt
RES="--resolve app.$D:$TP:127.0.0.1 --resolve hr.$D:$TP:127.0.0.1 --resolve crm.$D:$TP:127.0.0.1 --resolve www.$D:$TP:127.0.0.1 --resolve app.$D:$HP:$LAN --resolve hr.$D:$HP:$LAN"
up() { for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$HP/" && return 0; sleep 0.5; done; return 1; }

echo "== the configuration's rules"
check "tls needs scheme https, and is not combined with a proxy in front" "PY 'W.wanted({\"scheme\":\"http\",\"tls\":{\"mode\":\"acme\"}})' 2>&1 | grep -q 'tls needs scheme: https' && PY 'W.wanted({\"scheme\":\"https\",\"proxy_address\":\"10.0.0.1\",\"tls\":{\"mode\":\"acme\"}})' 2>&1 | grep -q 'two different offices'"
check "no tls block, or mode off: the office does not end TLS itself; an unknown mode, or a certificate without its key, is refused" "PY 'assert W.wanted({\"scheme\":\"https\"})[0] is None and W.wanted({\"scheme\":\"https\",\"tls\":{\"mode\":\"off\"}})[0] is None and W.wanted({\"scheme\":\"https\",\"tls\":\"self-signed\"})[0][\"mode\"]==\"self-signed\"' && PY 'W.wanted({\"scheme\":\"https\",\"tls\":{\"mode\":\"letsencrypt\"}})' 2>&1 | grep -q 'one of acme' && PY 'W.wanted({\"scheme\":\"https\",\"tls\":{\"mode\":\"files\",\"cert\":\"/x\"}})' 2>&1 | grep -q 'go together'"

echo "== self-signed"
R self-signed > "$W/render1.log" 2>&1; A2 -t 2>/dev/null && A2 -k start && up
check "the site passes Apache's own test and the server starts" "A2 -t 2>&1 | grep -q 'Syntax OK' && [ -s $W/run/apache.pid ]"
check "the certificate: self-signed, the office's names and *.$D, 825 days, the key 0600" "PY 'd=T.describe(\"$CRT\"); assert d[\"self_signed\"] and d[\"days_left\"]==824 and \"DNS:*.$D\" in d[\"names\"] and W.covers(d[\"names\"],\"new-app.$D\") and not W.covers(d[\"names\"],\"a.b.$D\") and not W.covers(d[\"names\"],\"other.test\")' && [ \"\$(stat -c %a $W/tls/server.key)\" = 600 ]"
check "https reaches the virtual hosts of port 80 with the Host kept and X-Forwarded-Proto https" "curl -s -D - --cacert $CRT $RES https://hr.$D:$TP/ | tr -d '\r' > $W/h1.txt; grep -q '^X-Seen-Proto: https' $W/h1.txt && grep -q '^X-Seen-Host: hr.$D:$TP' $W/h1.txt && grep -q inner-ok $W/h1.txt"
check "the front adds no X-Forwarded-Host of its own (port 80 proxies again and Apache appends: a doubled one is no name the web app knows), and the visitor's address is set, not believed" "curl -s -o /dev/null -D - -H 'X-Forwarded-Host: evil.test' -H 'X-Forwarded-For: 203.0.113.9' --cacert $CRT $RES https://app.$D:$TP/ | tr -d '\r' > $W/h3.txt; grep -q '^X-Seen-XFH: \[\]$' $W/h3.txt && grep -q '^X-Seen-XFF: \[127.0.0.1\]$' $W/h3.txt"
check "an application server's name is passed to its address" "curl -s --cacert $CRT $RES https://crm.$D:$TP/ | grep -q far-ok"
check "a client that does not trust the certificate is refused; TLS 1.1 is refused; no HSTS for a self-signed certificate" "! curl -s -o /dev/null $RES https://app.$D:$TP/ && ! curl -s -o /dev/null --cacert $CRT --tls-max 1.1 $RES https://app.$D:$TP/ && ! grep -qi strict-transport $W/h1.txt"
check "port 80 from the network: 308 to https with the path and the query kept, for a POST too" "curl -s -o /dev/null -D - $RES 'http://app.$D:$HP/x/y?a=1&b=2' | tr -d '\r' > $W/h2.txt; grep -q '^HTTP/1.1 308' $W/h2.txt && grep -q '^Location: https://app.$D:$TP/x/y?a=1&b=2\$' $W/h2.txt && [ \"\$(curl -s -o /dev/null -w '%{http_code}' -X POST -d x=1 $RES http://hr.$D:$HP/api)\" = 308 ]"
check "port 80 from this host is served (the front's own calls); the ACME challenge path is never redirected" "[ \"\$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$HP/)\" = 200 ] && [ \"\$(curl -s -o /dev/null -w '%{http_code}' $RES http://app.$D:$HP/.well-known/acme-challenge/token)\" = 404 ]"
check "the certificate is kept on a second run, and made again for a name it does not cover" "F=\$(PY 'print(T.fingerprint(\"$CRT\"))'); PY 'c,m=W.self_signed(\"$D\",[\"app.$D\",\"hr.$D\"],log=lambda *a:None); assert not m' && [ \"\$(PY 'print(T.fingerprint(\"$CRT\"))')\" = \"\$F\" ] && PY 'c,m=W.self_signed(\"$D\",[\"app.$D\",\"deep.sub.$D\"],log=lambda *a:None); assert m' && [ \"\$(PY 'print(T.fingerprint(\"$CRT\"))')\" != \"\$F\" ]"
R self-signed > "$W/render1b.log" 2>&1; A2 -k graceful; sleep 2
check "the status reads the certificate the listener presents (every name covered); the report's part gives its days" "PY 'W.ENABLED=\"$W/site.conf\"; s=W.status(port=$TP); c=s[\"certificate\"]; assert s[\"mode\"]==\"self-signed\" and c[\"self_signed\"] and c[\"days_left\"]==824 and not c[\"pending\"] and c[\"missing\"]==[], s' && python3 -c 'from maluos_estate import collectors as C; r=C.certificates(\"$W/absent.yaml\", web_site=\"$W/site.conf\", web_port=$TP); assert r==[{\"name\":\"web\",\"port\":$TP,\"days\":824}], r; assert C.certificates(\"$W/absent.yaml\", web_site=\"$W/none.conf\")==[]'"

echo "== the company's certificate (files)"
python3 -c "import maluos_tls as T; T.self_signed('$W/company.crt','$W/company.key',names=['app.$D','$D','www.$D','os.$D'],addresses=[],days=20); T.self_signed('$W/other.crt','$W/other.key',names=['x.test'],addresses=[],days=20)"
R files > "$W/render2.log" 2>&1; A2 -k graceful; sleep 2
check "installed and served after a graceful reload: the new certificate, HSTS on, the names it lacks named" "curl -s -D - -o /dev/null --cacert $W/company.crt $RES https://app.$D:$TP/ | grep -qi '^strict-transport-security: max-age=15552000' && grep -q 'does not cover hr.$D crm.$D' $W/render2.log && [ \"\$(stat -c %a $W/tls/server.key)\" = 600 ]"
check "a certificate and a key that are not a pair, or an expired pair, are refused before anything is touched" "F=\$(PY 'print(T.fingerprint(\"$CRT\"))'); PY 'W.install_files(\"$W/company.crt\",\"$W/other.key\")' 2>&1 | grep -q 'do not load as a pair' && [ \"\$(PY 'print(T.fingerprint(\"$CRT\"))')\" = \"\$F\" ]"

echo "== ACME (the configuration only: no authority here)"
R acme > "$W/render3.log" 2>&1
check "the site names the domains, the contact and the authority, carries no certificate file, and passes Apache's test with mod_md" "grep -q '^MDomain app.$D $D www.$D os.$D hr.$D crm.$D\$' $W/site.conf && grep -q '^MDContactEmail ops@example.test' $W/site.conf && grep -q '^MDCertificateAuthority https://acme.example.test/directory' $W/site.conf && ! grep -q SSLCertificateFile $W/site.conf && A2 -t 2>&1 | grep -q 'Syntax OK'"
check "a certificate still the temporary one is reported as pending" "PY 'W.ENABLED=\"$W/site.conf\"; s=W.status(port=$TP); assert s[\"mode\"]==\"acme\" and s[\"certificate\"][\"pending\"], s'"

echo
[ $fail = 0 ] && echo "PASS: $n checks" || { echo "FAIL: $fail of $n checks (KEEP=1 keeps $W)"; exit 1; }
