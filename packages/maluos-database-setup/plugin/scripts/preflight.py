#!/usr/bin/env python3
"""preflight.py: what state is this database server in?  (also the completion report)

  preflight.py            JSON: the host, the packages, first boot, the role, the cluster, the certificate,
                          who is admitted, what is on the cluster, a phase assessment
  preflight.py --human    the same, readable
  preflight.py --report   the completion summary for the operator (markdown); exit 1 when the database
                          server is not ready for an office
  preflight.py --look     what can be seen WITHOUT root, before bootstrap.sh has run: is this MaluOS, are the
                          packages here, has first boot finished, can the scripts become root

Run as root (the sudoers rule covers it), except --look. Never prints a password or a key.
"""
import datetime, ipaddress, json, os, socket, sys
sys.dont_write_bytecode = True                                  # root runs these from a packaged directory: leave no cache there
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import dbs_lib as L

PACKAGES = ("maluos-firstboot", "postgresql-18", "postgresql-18-maludb-core", "postgresql-18-pgvector", "maludb-mc2dbd",
            "maludb-os-core", "maluos-database-setup")


FRESH_HOURS = 72          # an ordinary server provisioned this recently, holding nothing but first boot's own database, is a new install


def proposal(d, k, st):
    """What the setup does when the operator just says yes: the name, who is admitted, and whether the cluster first
    boot made for an ordinary server can be started again without asking for more than that yes."""
    h = d["host"]
    name = h["fqdn"] if "." in h["fqdn"] and not h["fqdn"].startswith("localhost") and not h["fqdn"].endswith(".internal") else h["name"]
    primary = None
    rc, out, _ = L.run("ip", "-j", "-4", "route", "get", "1.1.1.1")
    if rc == 0 and out:
        try:
            src = json.loads(out)[0].get("prefsrc")
            primary = next((a for a in h["addresses"] if a["address"] == src), None)
        except (ValueError, IndexError, AttributeError):
            pass
    primary = primary or (h["addresses"][0] if h["addresses"] else None)
    net = str(ipaddress.ip_network(f"{primary['address']}/{primary['prefix']}", strict=False)) if primary else None
    if net and ipaddress.ip_network(net).num_addresses > 1024:           # a wide segment: the /24 around this server instead
        net = str(ipaddress.ip_network(f"{primary['address']}/24", strict=False))
    p = {"name": name, "address": primary["address"] if primary else None, "clients": [net] if net else [], "certificate": "self-signed"}
    if k == "server":
        beyond = d["in_use"]["databases_beyond_the_engine"]
        age = None
        try:
            at = datetime.datetime.strptime((st or {}).get("provisioned_at") or "", "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
            age = (datetime.datetime.now(datetime.timezone.utc) - at).total_seconds() / 3600
        except ValueError:
            pass
        why = []
        if beyond:
            why.append("databases besides first boot's own: " + ", ".join(beyond))
        if d["in_use"]["remote_clients"]:
            why.append("servers are connected: " + ", ".join(d["in_use"]["remote_clients"]))
        if age is None or age > FRESH_HOURS:
            why.append("first boot ran " + (f"{int(age // 24)} days ago" if age is not None else "at an unknown time") + ": this is not a new install")
        if not d["cluster"]["online"] or d["cluster"].get("error"):
            why.append("the cluster could not be read")
        p["reset_cluster"] = {"needed": True, "new_install": not why, "why_not": why}
    args = (f"--clients {','.join(p['clients'])} " if p["clients"] else "") + f"--names {name}"
    if k == "server":
        args += " --reset-cluster --confirm " + (h["name"] if p["reset_cluster"]["new_install"] else "<THIS HOST'S NAME, TYPED BY THE OPERATOR>")
    p["arguments"] = args
    return p


def gather():
    raw, cfg = L.config()
    st = L.state()
    k = L.kind(st, cfg)
    blk = L.block(cfg)
    d = {"host": {"name": socket.gethostname().split(".")[0], "fqdn": socket.getfqdn(), "addresses": L.addresses()}}
    pk = {}
    for p in PACKAGES:
        rc, o, _ = L.run("dpkg-query", "-W", "-f=${Version} ${db:Status-Status}", p)
        pk[p] = o.split()[0] if rc == 0 and o.endswith("installed") else None
    d["packages"] = pk
    _, sub, _ = L.run("systemctl", "show", "-p", "SubState", "--value", "maluos-firstboot")
    d["firstboot"] = {"unit": sub or None, "provisioned_at": (st or {}).get("provisioned_at"), "kind": k,
                      "tenant": (st or {}).get("tenant"), "components": sorted(((st or {}).get("components") or {}).keys())}
    d["configured"] = {"role": raw.get("role"), "listen": blk.get("listen"), "port": blk.get("port"), "clients": blk.get("clients"),
                       "names": blk.get("names"), "addresses": blk.get("addresses"), "admin": blk.get("admin") or "maluos_admin",
                       "tls": "provided" if isinstance(blk.get("tls"), dict) else "self-signed"}
    ver, name, port, online = L.cluster(cfg)
    cl = {"version": ver, "name": name, "port": port, "online": online}
    if online:
        try:
            row = L.sql("SELECT current_setting('server_version') || '|' || current_setting('listen_addresses') || '|' || current_setting('ssl') || '|' || "
                        "(SELECT string_agg(datname, ',' ORDER BY datname) FROM pg_database WHERE datname NOT IN ('postgres','template0','template1')) || '|' || "
                        "(SELECT count(*) FROM pg_stat_ssl s JOIN pg_stat_activity a USING (pid) WHERE s.ssl AND a.client_addr IS NOT NULL AND host(a.client_addr) NOT IN ('127.0.0.1','::1')) || '|' || "
                        "coalesce((SELECT string_agg(DISTINCT host(a.client_addr), ',') FROM pg_stat_activity a WHERE a.client_addr IS NOT NULL AND host(a.client_addr) NOT IN ('127.0.0.1','::1')), '')", cfg=cfg)
            v, la, ssl, dbs, n, who = (row.split("|") + [""] * 6)[:6]
            cl.update({"server_version": v, "listen_addresses": la, "ssl": ssl, "databases": [x for x in dbs.split(",") if x],
                       "remote_tls_sessions": int(n or 0), "remote_clients": [x for x in who.split(",") if x]})
        except Exception as e:
            cl["error"] = str(e).splitlines()[0][:200]
    d["cluster"] = cl
    ds = (st or {}).get("database_server") or {}
    d["provisioned"] = {k2: ds.get(k2) for k2 in ("admin", "listen", "port", "clients", "tls", "fingerprint", "template", "cluster")} if k == "database" else None
    c = L.certificate(L.cert_path(st, cfg)) if k == "database" or os.path.exists(os.path.join(L.mp.DB_SERVER_DIR, "server.crt")) else None
    d["certificate"] = c
    d["listener"] = {"url": (st or {}).get("listener"), "unit": L.run("systemctl", "is-active", "maludb-mc2dbd.service")[1] or None}
    d["office_services"] = {u: L.run("systemctl", "is-active", u)[1] for u in L.SERVICES}
    d["estate"] = {"joined": os.path.exists("/etc/maluos/estate.yaml"), "enroll": {k2: v for k2, v in ((st or {}).get("enroll") or {}).items() if k2 in ("kind", "url", "name", "ok", "error")} or None}
    # what an office would find
    offices = [x for x in cl.get("databases", []) if x not in ("maludb", L.mp.DB_TEMPLATE)]
    d["in_use"] = {"databases_beyond_the_engine": offices, "remote_clients": cl.get("remote_clients", [])}
    d["proposal"] = proposal(d, k, st) if k in ("fresh", "server") else None
    # the phase
    if k == "office":
        ph, nxt = "not-a-database-server", "this host runs a Business OS kernel: it is an office. Install the database server on another machine."
    elif k == "server":
        ph, nxt = "ordinary-server", "first boot made this an ordinary server (a tenant, the vault, the gateway on its own cluster). Making it a database server starts its cluster again: configure.py --apply … --reset-cluster"
    elif k == "fresh" and sub == "running":
        ph, nxt = "first-boot-running", "first boot is still running; wait for it"
    elif k == "fresh":
        ph, nxt = "unconfigured", "configure.py --apply, then provision.sh"
    elif raw.get("role") != L.ROLE:
        ph, nxt = "role-removed", "the configuration no longer says role: database-server, but this host was provisioned as one"
    else:
        same = (sorted(map(str, blk.get("clients") or [])) == sorted(map(str, ds.get("clients") or [])) if blk.get("clients") is not None else True)
        missing = [n for n in (blk.get("names") or []) if c and not L.covers(c, str(n))]
        if not same:
            ph, nxt = "configuration-changed", "the clients in the configuration are not the ones provisioned: provision.sh"
        elif missing:
            ph, nxt = "certificate-lacks-names", f"the certificate does not carry {', '.join(missing)}: configure.py --apply … --new-certificate, then provision.sh"
        else:
            ph, nxt = "ready", "verify.py, then export.sh for the office's operator"
    d["phase"], d["next"] = ph, nxt
    return d


def human(d):
    h, c, cl = d["host"], d["configured"], d["cluster"]
    print(f"host:        {h['name']} ({h['fqdn']})  " + ", ".join(f"{a['address']}/{a['prefix']} on {a['interface']}" + (" (DHCP)" if a["dynamic"] else "") for a in h["addresses"]))
    print("packages:    " + ", ".join(f"{p} {v or 'MISSING'}" for p, v in d["packages"].items() if v or p not in ("maludb-os-core", "postgresql-18-pgvector", "maluos-database-setup")))
    fb = d["firstboot"]
    print(f"first boot:  {fb['unit'] or '-'}; provisioned {fb['provisioned_at'] or 'never'}; this host is: {fb['kind']}")
    print(f"configured:  role {c['role'] or '(none)'}; listen {c['listen'] or '-'}; clients {', '.join(map(str, c['clients'] or [])) or '-'}; names {', '.join(map(str, c['names'] or [])) or '-'}; TLS {c['tls']}")
    print(f"cluster:     {cl['version']}/{cl['name']} port {cl['port']} {'online' if cl['online'] else 'DOWN'}"
          + (f"; PostgreSQL {cl.get('server_version')}; listen_addresses {cl.get('listen_addresses')}; ssl {cl.get('ssl')}" if cl.get("server_version") else "")
          + (f"; ERROR {cl['error']}" if cl.get("error") else ""))
    if cl.get("databases") is not None:
        print(f"databases:   {', '.join(cl['databases']) or 'none'}")
    ce = d["certificate"]
    if ce:
        print(f"certificate: {'self-signed' if ce['self_signed'] else 'issued'}; names {', '.join(ce['names'])}; addresses {', '.join(ce['addresses'])}; {ce['days']} days left; {ce['fingerprint']}")
    print(f"listener:    {d['listener']['url'] or 'none'} ({d['listener']['unit']})")
    run = [u for u, s in d["office_services"].items() if s == "active"]
    if run:
        print(f"note:        an office's services are running here: {', '.join(run)}")
    iu = d["in_use"]
    print(f"in use:      databases of other servers: {', '.join(iu['databases_beyond_the_engine']) or 'none'}; connected now: {', '.join(iu['remote_clients']) or 'nobody'}")
    print(f"estate:      {'a node of the estate' if d['estate']['joined'] else 'not joined'}" + (f"; the last join: {d['estate']['enroll'].get('error')}" if (d['estate']['enroll'] or {}).get("error") else ""))
    print(f"phase:       {d['phase']}")
    print(f"next:        {d['next']}")
    pr = d.get("proposal")
    if pr:
        print(f"proposal:    name {pr['name']}; admit {', '.join(pr['clients']) or '(no address found: ask)'}; certificate {pr['certificate']}")
        rs = pr.get("reset_cluster")
        if rs and rs["new_install"]:
            print("             a new install made as an ordinary server: its cluster holds only what first boot created and is started again (one yes from the operator)")
        elif rs:
            print("             NOT a new install (" + "; ".join(rs["why_not"]) + "): starting the cluster again deletes real data; the operator types this host's name")
        print(f"             configure.py --check {pr['arguments']}")


def report(d):
    ok = d["phase"] == "ready" and d["cluster"]["online"]
    p, ce, h = d["provisioned"] or {}, d["certificate"] or {}, d["host"]
    print(f"# Database server {h['name']}: {'ready' if ok else 'NOT ready'}\n")
    if not ok:
        print(f"**{d['phase']}**: {d['next']}\n")
    print("| | |\n|---|---|")
    print(f"| PostgreSQL | {d['cluster'].get('server_version') or '-'} (cluster {d['cluster']['version']}/{d['cluster']['name']}), MaluDB engine {d['packages'].get('postgresql-18-maludb-core') or 'MISSING'} |")
    print(f"| Listens on | {p.get('listen') or '-'}, port {p.get('port') or '-'} |")
    print(f"| Admits | {', '.join(p.get('clients') or []) or '-'} (TLS and a password) |")
    print(f"| Admin role | `{p.get('admin') or '-'}` (creates roles and databases; not a superuser) |")
    print(f"| Certificate | {'self-signed' if ce.get('self_signed') else 'issued'}, {ce.get('days')} days left; names: {', '.join(ce.get('names') or []) or '-'} |")
    print(f"| Fingerprint | `{ce.get('fingerprint') or '-'}` |")
    print(f"| Engine listener | {d['listener']['url'] or 'none'} ({d['listener']['unit']}) |")
    print(f"| Other servers' databases | {', '.join(d['in_use']['databases_beyond_the_engine']) or 'none yet'} |")
    print(f"| Estate | {'a node of the estate' if d['estate']['joined'] else 'not joined (after the office exists: `sudo maluctl estate join URL --code CODE --kind server --bare`)'} |")
    dyn = [a["address"] for a in h["addresses"] if a["dynamic"]]
    if dyn:
        print(f"\nNote: {', '.join(dyn)} came from DHCP. Reserve it in the DHCP server or make it static: the other servers connect to this address.")
    print("\nFor the other servers' operator: `export.sh` writes `db-admin.txt` and `db-ca.pem`; `handoff.py` gives the steps to run on the kernel server and on each application server.")
    return 0 if ok else 1


def look():
    """Before bootstrap.sh: nothing here needs root, and nothing here is conclusive about the cluster."""
    rel = {}
    for line in (L.read("/etc/os-release") or "").splitlines():
        if "=" in line:
            key, v = line.split("=", 1)
            rel[key] = v.strip().strip('"')
    maluos = os.path.exists("/etc/maluos/firstboot.yaml") or "malu" in (rel.get("ID", "") + rel.get("NAME", "")).lower()
    print(f"system:      {rel.get('PRETTY_NAME') or 'unknown'}; {'MaluOS' if maluos else 'NOT MaluOS: /etc/maluos/firstboot.yaml is missing'}")
    print(f"host:        {socket.gethostname().split('.')[0]} ({socket.getfqdn()})  " + ", ".join(
        f"{a['address']}/{a['prefix']} on {a['interface']}" + (" (DHCP)" if a["dynamic"] else "") for a in L.addresses()))
    miss = []
    for p in PACKAGES[:4]:
        rc, o, _ = L.run("dpkg-query", "-W", "-f=${Version} ${db:Status-Status}", p)
        if not (rc == 0 and o.endswith("installed")):
            miss.append(p)
    print("packages:    " + ("PostgreSQL 18, the MaluDB engine, pgvector and first boot's code are installed" if not miss
                             else "MISSING " + ", ".join(miss) + " (bootstrap.sh installs them)"))
    rc, o, _ = L.run("dpkg-query", "-W", "-f=${db:Status-Status}", "maludb-os-core")
    kernel = rc == 0 and o == "installed" and os.path.exists("/var/www/config/.env")
    print("kernel:      " + ("the Business OS kernel is configured here: this is an OFFICE, not a database server. Stop." if kernel else "not configured here"))
    _, sub, _ = L.run("systemctl", "show", "-p", "SubState", "--value", "maluos-firstboot")
    print(f"first boot:  {sub or 'unknown'}" + (" (still running: wait for it)" if sub == "running" else ""))
    here = os.path.dirname(os.path.realpath(__file__))
    owned = os.stat(here).st_uid == 0
    sudo = L.run("sudo", "-n", "-l", os.path.join(here, "preflight.py"))[0] == 0
    print(f"scripts:     {here}; " + ("root-owned" if owned else "NOT root-owned (a clone: bootstrap.sh installs the root-owned copy)")
          + "; " + ("run as root without a password" if sudo and owned else "cannot become root yet"))
    groups = L.run("id", "-nG")[1].split()
    print(f"account:     {L.run('id', '-un')[1]}" + ("" if "sudo" in groups else "; NOT in the sudo group: bootstrap.sh needs an account that is"))
    ready = maluos and not miss and not kernel and sub != "running" and sudo and owned
    print("next:        " + ("preflight.py --human" if ready else "stop: this is an office" if kernel else "wait for first boot" if sub == "running"
                             else "the operator runs bootstrap.sh in their own terminal"))
    return 0 if ready else 3


if __name__ == "__main__":
    if "--look" in sys.argv:
        sys.exit(look())
    L.need_root(sys.argv[1:])
    L.need_maluos()
    d = gather()
    if "--human" in sys.argv:
        human(d)
    elif "--report" in sys.argv:
        sys.exit(report(d))
    else:
        print(json.dumps(d, indent=2))
