#!/usr/bin/env python3
"""verify.py: is this database server ready for an office? One PASS/FAIL line per check; exit 1 on any FAIL.

  verify.py

What it proves on this host: the role, PostgreSQL 18 with the MaluDB engine and pgvector, the admin role's
privileges (never a superuser), TLS with a certificate that carries the configured names and is not about to
expire, the listen address answering on the network, the clients in pg_hba, and the whole path an office
takes: a login as the admin role over TLS with the certificate verified, a database made from the engine's
template (what the memory system needs), a plain database and a role (what the kernel needs), all removed
again. What it cannot prove from here: that another server's address is admitted and that the name resolves
there. That check runs on the other server: `sudo maluctl office-setup database --check …`.
"""
import os, socket, sys, tempfile
sys.dont_write_bytecode = True                                  # root runs these from a packaged directory: leave no cache there
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import dbs_lib as L

FAILED = 0


def ok(msg): L.say("PASS", msg)
def note(msg): L.say("NOTE", msg)
def bad(msg):
    global FAILED
    FAILED += 1
    L.say("FAIL", msg)


def admin_psql(env, conn, q):
    return L.run("psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", conn, "-c", q, env=env, timeout=60)


def main():
    L.need_root(sys.argv[1:]); L.need_maluos()
    raw, cfg = L.config()
    st = L.state()
    blk = L.block(cfg)
    if L.kind(st, cfg) != "database" or raw.get("role") != L.ROLE:
        bad(f"this host is not a provisioned database server (it is: {L.kind(st, cfg)}; role in the configuration: {raw.get('role') or 'none'}). configure.py --apply, then provision.sh")
        return 1
    ds = st["database_server"]
    ok(f"provisioned as a database server on {st.get('provisioned_at')}")
    ver, name, port, online = L.cluster(cfg)
    if not online:
        bad(f"the cluster {ver}/{name} is not running: systemctl status postgresql@{ver}-{name}"); return 1
    q = lambda s, db="postgres": L.sql(s, db, cfg)
    v = q("SHOW server_version")
    (ok if v.split(".")[0] == "18" else bad)(f"PostgreSQL {v}, cluster {ver}/{name}, port {port}")
    admin, tmpl, db = ds.get("admin") or "maluos_admin", ds.get("template") or L.mp.DB_TEMPLATE, st.get("database") or "maludb"
    # the engine
    exts = q("SELECT string_agg(extname || ' ' || extversion, ', ' ORDER BY extname) FROM pg_extension WHERE extname IN ('maludb_core','vector')", tmpl) if q(f"SELECT 1 FROM pg_database WHERE datname={L.mp.ql(tmpl)}") else ""
    (ok if "maludb_core" in exts and "vector" in exts else bad)(f"the template {tmpl} carries the engine: {exts or 'MISSING (no template, or no extensions in it)'}")
    own = q(f"SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname={L.mp.ql(db)}")
    (ok if own == admin else bad)(f"the database {db} belongs to {own or 'nobody (it does not exist)'}")
    # the admin role
    at = q(f"SELECT rolcanlogin::text || rolcreaterole || rolcreatedb || rolbypassrls || rolsuper FROM pg_roles WHERE rolname={L.mp.ql(admin)}")
    (ok if at == "truetruetruetruefalse" else bad)(f"the admin role {admin}: logs in, creates roles and databases, is not a superuser" + ("" if at == "truetruetruetruefalse" else f" (found: {at or 'no such role'})"))
    sup = [r for r in q("SELECT coalesce(string_agg(rolname, ',' ORDER BY rolname), '') FROM pg_roles WHERE rolsuper AND rolname <> 'postgres'").split(",") if r]
    mine = [r for r in sup if r in L.accounts()]
    if mine:
        bad(f"superuser logins of this host's Linux accounts: {', '.join(mine)}. A server whose tenant has that name (maluos, by default) cannot provision here: provision.sh removes them")
    else:
        ok("no superuser but postgres" + (f" (and {', '.join(sup)}, not made by first boot)" if sup else "") + ": another server's tenant cannot collide with a login here")
    # TLS and the certificate
    (ok if q("SHOW ssl") == "on" else bad)("TLS is on")
    c = L.certificate(L.cert_path(st, cfg))
    if not c:
        bad("no certificate found")
    else:
        host = socket.gethostname().split(".")[0]
        want = [str(n) for n in (blk.get("names") or [])] or [host]
        lack = [n for n in want if not L.covers(c, n)]
        (bad if lack else ok)(f"the certificate carries {', '.join(want)}" + (f"; MISSING {', '.join(lack)} (configure.py --apply --new-certificate)" if lack else ""))
        d = c["days"]
        (bad if d is not None and d < 30 else ok)(f"the certificate has {d} days left ({'self-signed' if c['self_signed'] else 'issued'}); fingerprint {c['fingerprint']}")
        kst = os.stat(os.path.join(os.path.dirname(c["path"]), "server.key")) if os.path.exists(os.path.join(os.path.dirname(c["path"]), "server.key")) else None
        if kst is not None:
            (ok if (kst.st_mode & 0o077) == 0 else bad)("the certificate's key is its owner's alone")
    # the network
    la = q("SHOW listen_addresses")
    addrs = [a["address"] for a in L.addresses()]
    targets = addrs if la.strip() == "*" else [x.strip() for x in la.split(",") if x.strip() not in ("localhost", "127.0.0.1", "::1")]
    if not targets:
        bad(f"listen_addresses is {la}: no address another server could reach")
    for a in targets:
        try:
            with socket.create_connection((a, port), timeout=5):
                ok(f"port {port} answers on {a}")
        except OSError as e:
            bad(f"port {port} does not answer on {a}: {e}")
    hba = L.read(f"/etc/postgresql/{ver}/{name}/pg_hba.conf") or ""
    inblk, lines = False, []
    for line in hba.splitlines():
        if line.strip() == "# maluos database-server begin": inblk = True
        elif line.strip() == "# maluos database-server end": inblk = False
        elif inblk and line.startswith("hostssl"): lines.append(line.split()[3])
    clients = [str(x) for x in (blk.get("clients") or [])]
    (ok if lines and len(lines) == len(clients) else bad)(f"pg_hba admits {', '.join(lines) or 'NOBODY'} (TLS and a password)" + ("" if len(lines) == len(clients) else f"; the configuration names {', '.join(clients) or 'none'}: provision.sh"))
    rc, out, _ = L.run("ufw", "status")
    if rc == 0 and out.startswith("Status: active"):
        (ok if f"{port}" in out else bad)(f"the firewall (ufw) is active and {'has a rule for' if str(port) in out else 'has NO rule for'} port {port}" + ("" if str(port) in out else f": sudo ufw allow from <each client> to any port {port} proto tcp"))
    # the path an office takes: the admin role over TLS, verified, then what the memory system and the kernel create
    cred = ds.get("credential") or L.mp.DB_ADMIN_FILE
    pw = (L.read(cred) or "").strip()
    if not pw:
        bad(f"the admin role's password is not in {cred}")
    elif c:
        tag = f"maluos_setup_check_{os.getpid()}"
        with tempfile.TemporaryDirectory() as t:
            pgpass = os.path.join(t, "pgpass")
            with open(os.open(pgpass, os.O_WRONLY | os.O_CREAT, 0o600), "w") as f:
                f.write(f"*:*:*:{admin}:" + pw.replace("\\", "\\\\").replace(":", "\\:") + "\n")
            env = {**os.environ, "PGPASSFILE": pgpass, "PGCONNECT_TIMEOUT": "10"}
            env.pop("PGCLUSTER", None)
            mode = f"sslmode=verify-full sslrootcert={c['path']}" if c["self_signed"] else "sslmode=verify-full sslrootcert=system"
            via = "localhost" if L.covers(c, "localhost") else (([str(n) for n in (blk.get("names") or [])] or [socket.getfqdn()])[0])
            conn = lambda d: f"host={via} port={port} dbname={d} user={admin} {mode}"
            rc, out, err = admin_psql(env, conn("postgres"), "SELECT current_user || '|' || current_setting('is_superuser') || '|' || (SELECT version FROM pg_stat_ssl WHERE pid = pg_backend_pid())")
            if rc != 0:
                bad(f"the admin role cannot log in over TLS with the certificate verified (as {via}): {err.splitlines()[-1][:200] if err else 'no answer'}")
            else:
                u, sup, tls = (out.split("|") + ["", "", ""])[:3]
                (ok if sup == "off" else bad)(f"the admin role logs in over {tls} with the certificate verified (as {via}), not a superuser")
                try:
                    steps = [("a database from the engine's template (the memory system's)", "postgres", f'CREATE DATABASE "{tag}_mem" TEMPLATE {L.mp.qi(tmpl)}'),
                             ("the engine answers in it", f"{tag}_mem", "SELECT extversion FROM pg_extension WHERE extname = 'maludb_core'"),
                             ("vectors work in it", f"{tag}_mem", "SELECT '[1,2,3]'::vector <-> '[1,2,4]'::vector"),
                             ("a plain database (the kernel's)", "postgres", f'CREATE DATABASE "{tag}_os"'),
                             ("a role with a password (a service's, the kernel's)", "postgres", f'CREATE ROLE "{tag}_role" LOGIN PASSWORD \'{tag}\''),
                             ("that role given its database", "postgres", f'ALTER DATABASE "{tag}_os" OWNER TO "{tag}_role"')]
                    for what, d, s in steps:
                        rc, out, err = admin_psql(env, conn(d), s)
                        (ok if rc == 0 else bad)(f"as the admin role: {what}" + (f" ({out})" if rc == 0 and out else "") + ("" if rc == 0 else f": {err.splitlines()[-1][:200] if err else 'failed'}"))
                finally:
                    for s in (f'DROP DATABASE IF EXISTS "{tag}_mem"', f'DROP DATABASE IF EXISTS "{tag}_os"', f'DROP ROLE IF EXISTS "{tag}_role"'):
                        try:
                            q(s)
                        except Exception as e:
                            bad(f"could not remove the check's own object ({s}): {str(e).splitlines()[0][:160]}")
                left = q(f"SELECT count(*) FROM pg_database WHERE datname LIKE '{tag}%'")
                (ok if left == "0" else bad)("the check's databases and role are removed again")
    # the engine's listener and what is beside the point here
    if st.get("listener"):
        act = L.run("systemctl", "is-active", "maludb-mc2dbd.service")[1]
        (ok if act == "active" else bad)(f"the engine's listener {st['listener']}: {act}")
    else:
        note("the engine's listener is off (listener.enabled in firstboot.yaml)")
    run = [u for u in L.SERVICES if L.run("systemctl", "is-active", u)[1] == "active"]
    if run:
        note(f"an office's services are running here and have nothing to do on a database server: {', '.join(run)}")
    rc, out, _ = L.run("df", "--output=avail,pcent", "-BG", f"/var/lib/postgresql/{ver}/{name}")
    if rc == 0 and len(out.splitlines()) > 1:
        note(f"space for the data: {' '.join(out.splitlines()[1].split())} (available, used)")
    note("not checked from here: that each client's address is admitted and that the name resolves there. On that server: sudo maluctl office-setup database --check --host NAME --credential db-admin.txt --ca db-ca.pem")
    note("backups of this cluster are not set up by this package")
    print(f"\n{'PASS' if not FAILED else 'FAIL'}: {FAILED} failed")
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
