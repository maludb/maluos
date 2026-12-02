#!/usr/bin/env python3
"""preflight.py: what state is this database server in?  (also the completion report)

  preflight.py            JSON: the host, the packages, first boot, the role, the cluster, the certificate,
                          who is admitted, what is on the cluster, a phase assessment
  preflight.py --human    the same, readable
  preflight.py --report   the completion summary for the operator (markdown); exit 1 when the database
                          server is not ready for an office

Run as root (the package's sudoers rule covers it). Never prints a password or a key.
"""
import json, os, socket, sys
sys.dont_write_bytecode = True                                  # root runs these from a packaged directory: leave no cache there
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import dbs_lib as L

PACKAGES = ("maluos-firstboot", "postgresql-18", "postgresql-18-maludb-core", "postgresql-18-pgvector", "maludb-mc2dbd",
            "maludb-os-core", "maluos-database-setup")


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
    print("packages:    " + ", ".join(f"{p} {v or 'MISSING'}" for p, v in d["packages"].items() if v or p not in ("maludb-os-core", "postgresql-18-pgvector")))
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
    print("\nFor the office's operator: `export.sh` (or `sudo maluctl db export DIR`) writes `db-admin.txt` and `db-ca.pem`; on the kernel server, `maluos-office-setup` asks for them at \"where the data lives\".")
    return 0 if ok else 1


if __name__ == "__main__":
    L.need_root(sys.argv[1:])
    L.need_maluos()
    d = gather()
    if "--human" in sys.argv:
        human(d)
    elif "--report" in sys.argv:
        sys.exit(report(d))
    else:
        print(json.dumps(d, indent=2))
