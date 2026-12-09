"""Shared by the scripts of maluos-dbserver-setup. Imported, never run.

Everything the scripts know about a database server comes from first boot's own code (maluos_provision):
the configuration file, the summary it wrote, the paths of the credential and the certificate. The
environment overrides are first boot's (MALUOS_FIRSTBOOT_CONFIG, MALUOS_STATE_DIR, MALUOS_SECRETS_DIR,
MALUOS_DB_SERVER_DIR) plus MALUOS_LIB for its library; the tests use them, an installed server none."""
import ipaddress, json, os, re, socket, subprocess, sys

sys.path.insert(0, os.environ.get("MALUOS_LIB", "/usr/lib/maluos"))
try:
    import maluos_provision as mp
except Exception as e:                                     # not a MaluOS server, or first boot's package is missing
    mp = None
    MP_ERROR = str(e)

ROLE = "database-server"
SERVICES = ["maluos-vault.service", "maluos-gateway.service", "maluos-memory.service", "maludb-api.service"]   # an office's, not a database server's


def say(kind, msg): print(f"{kind:<5} {msg}", flush=True)
def die(msg, code=1): print(f"ERROR {msg}", file=sys.stderr); sys.exit(code)


def need_root(argv):
    """Re-run as root through sudo -n: the sudoers rule (bootstrap.sh's, or the package's) allows exactly this directory's scripts."""
    if os.geteuid() == 0:
        return
    me = os.path.realpath(sys.argv[0])
    if subprocess.call(["sudo", "-n", "-l", me], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0:   # the rule names the scripts, not `true`
        keep = [v for v in ("MALUOS_FIRSTBOOT_CONFIG", "MALUOS_STATE_DIR", "MALUOS_SECRETS_DIR", "MALUOS_DB_SERVER_DIR", "MALUOS_LIB", "MALUCTL", "MALUOS_DBSERVER_SETUP_ACCOUNTS") if v in os.environ]
        # only a test sets these; the scripts-only sudoers rule does not allow keeping the environment, so ask for it only then
        os.execvp("sudo", ["sudo", "-n", *([f"--preserve-env={','.join(keep)}"] if keep else []), me, *argv])
    die(f"needs root: sudo {me} {' '.join(argv)}", 97)


def need_maluos():
    if mp is None:
        die(f"this is not a MaluOS server: first boot's library does not load ({MP_ERROR}). Install maluos-firstboot.")


def run(*cmd, timeout=30, env=None):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return 127, "", str(e)


def read(path):
    try:
        return open(path).read()
    except OSError:
        return None


def config():
    """(the file's own keys, the configuration with first boot's defaults)."""
    raw = {}
    text = read(mp.CONFIG)
    if text:
        import yaml
        raw = yaml.safe_load(text) or {}
    return raw, mp.load_config()


def block(cfg):
    b = cfg.get("database_server")
    return dict(b) if isinstance(b, dict) else {}


def state():
    try:
        return json.load(open(mp.DONE))
    except (OSError, ValueError):
        return None


def kind(st, cfg):
    """What this host is today, from first boot's summary:
    fresh        first boot has not provisioned anything
    database     provisioned as a database server
    server       provisioned as an ordinary server (a tenant, the vault, the gateway): its cluster holds that data
    office       as server, and the Business OS kernel was provisioned here: this is an office, not a database server"""
    if not st:
        return "fresh"
    if st.get("role") == ROLE:
        return "database"
    comps = st.get("components") or {}
    if comps.get("maludb-os-core") or os.path.exists(os.environ.get("MALUOS_KERNEL_ENV", "/var/www/config/.env")):
        return "office"
    return "server"


def addresses():
    """This host's IPv4 addresses that another server could use: [{address, prefix, interface, dynamic}]."""
    rc, out, _ = run("ip", "-j", "-4", "addr", "show", "scope", "global")
    res = []
    if rc == 0 and out:
        try:
            for link in json.loads(out):
                for a in link.get("addr_info") or []:
                    res.append({"address": a.get("local"), "prefix": a.get("prefixlen"), "interface": link.get("ifname"),
                                "dynamic": bool(a.get("dynamic"))})
        except ValueError:
            pass
    return res


def cluster(cfg):
    """(version, name, port, online) of the cluster first boot works on: database_server.cluster, or the main one."""
    want = str(block(cfg).get("cluster") or "")
    rc, out, _ = run("pg_lsclusters", "-h")
    rows = [l.split() for l in out.splitlines() if l.strip()] if rc == 0 else []
    for r in rows:
        if (want and f"{r[0]}/{r[1]}" == want) or (not want and r[1] == "main"):
            return r[0], r[1], int(r[2]), r[3].startswith("online")
    if rows and not want:
        r = rows[0]
        return r[0], r[1], int(r[2]), r[3].startswith("online")
    return None, None, None, False


def sql(q, db="postgres", cfg=None):
    """One value from the local cluster as the local superuser (first boot's own psql)."""
    cfg = cfg if cfg is not None else mp.load_config()
    mp.database_target(cfg)
    want = block(cfg).get("cluster")                 # first boot honours it only once the role is set; the same cluster
    if want and not block(cfg).get("host"):          # as cluster() here, also before that (a host with two clusters)
        mp._TARGET["cluster"] = str(want)
    return mp.psql(q, db)


def certificate(path):
    """{names, addresses, not_after, days, fingerprint, self_signed} of a certificate file, or None."""
    if not path or not os.path.exists(path):
        return None
    rc, out, _ = run("openssl", "x509", "-in", path, "-noout", "-ext", "subjectAltName", "-enddate", "-fingerprint", "-sha256", "-subject", "-issuer")
    if rc != 0:
        return None
    names = re.findall(r"DNS:([^,\s]+)", out)
    ips = re.findall(r"IP Address:([^,\s]+)", out)
    end = re.search(r"notAfter=(.+)", out)
    fp = re.search(r"[Ff]ingerprint=(.+)", out)
    sub, iss = re.search(r"subject=(.+)", out), re.search(r"issuer=(.+)", out)
    days = None
    if end:
        rc2, o2, _ = run("date", "-u", "-d", end.group(1).strip(), "+%s")
        rc3, o3, _ = run("date", "-u", "+%s")
        if rc2 == 0 and rc3 == 0:
            days = (int(o2) - int(o3)) // 86400
    return {"path": path, "names": names, "addresses": ips, "not_after": end.group(1).strip() if end else None, "days": days,
            "fingerprint": fp.group(1).strip() if fp else None,
            "self_signed": bool(sub and iss and sub.group(1).strip() == iss.group(1).strip())}


def cert_path(st, cfg):
    tls = block(cfg).get("tls")
    if isinstance(tls, dict) and tls.get("cert"):
        return mp._ref(tls.get("cert"))
    ds = (st or {}).get("database_server") or {}
    return ds.get("certificate") or os.path.join(mp.DB_SERVER_DIR, "server.crt")


def covers(cert, name):
    """Does the certificate carry this name or address?"""
    if not cert:
        return False
    try:
        ipaddress.ip_address(name)
        return name in cert["addresses"]
    except ValueError:
        pass
    n = name.lower()
    for c in (x.lower() for x in cert["names"]):
        if c == n or (c.startswith("*.") and "." in n and n.split(".", 1)[1] == c[2:]):
            return True
    return False


def valid_name(n):
    return bool(re.match(r"^(?=.{1,253}$)([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$", n))


def resolves(name):
    try:
        return sorted({a[4][0] for a in socket.getaddrinfo(name, None, socket.AF_INET)})
    except OSError:
        return []


def accounts():
    """The Linux login accounts first boot gives PostgreSQL logins to (MALUOS_DBSERVER_SETUP_ACCOUNTS: a test's)."""
    t = os.environ.get("MALUOS_DBSERVER_SETUP_ACCOUNTS")
    return set(t.split(",")) if t else set(mp.operator_users("auto"))


def maluctl():
    return os.environ.get("MALUCTL", "maluctl").split()
