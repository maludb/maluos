#!/usr/bin/env python3
"""configure.py: make this MaluOS server a database server, or change who it admits.

A database server is a MaluOS server whose /etc/maluos/firstboot.yaml says `role: database-server` with a
`database_server` block. First boot (`maluctl provision --force`, provision.sh here) then prepares the
PostgreSQL 18 cluster with the MaluDB engine for the servers that will keep their data on it: an admin role
that creates roles and databases and is not a superuser, TLS with a certificate of this server's own, the
client addresses in pg_hba, the listen address. This script only writes the configuration; it checks it first.

  configure.py --show
  configure.py --check --clients 192.168.100.20,192.168.100.21 --names db-1.example.lan [--listen 0.0.0.0] [--port 5432]
  configure.py --apply  (the same arguments)
  configure.py --apply --add-client 192.168.100.22        one more server, the rest kept
  configure.py --apply --remove-client 192.168.100.22

  --clients A,B     the addresses or networks (CIDR) of the servers that may connect: the kernel server and
                    every application server. Replaces the list.
  --names N,M       the names those servers will use for this one. They go into the certificate; the host's
                    own name and full name are always in it. Not the estate's overlay name (NAME.internal).
  --listen ADDR     0.0.0.0 (every address, the default) or one address of this server
  --port N          only when the cluster should move from its port
  --tls-cert F --tls-key F   the company's certificate instead of a self-signed one (it must carry the names)
  --new-certificate          make the self-signed certificate again, for names it does not carry. Every server
                             that already uses this database server pinned the old one: each needs the new
                             db-ca.pem (export.sh) before it can connect again.
  --reset-cluster --confirm HOSTNAME
                    for a server that first boot already made an ORDINARY server (its own tenant, vault and
                    gateway on this cluster): stop those services, DROP the cluster with everything in it and
                    make an empty one. Refused on a host that runs the Business OS kernel. HOSTNAME is this
                    host's name, typed by the operator: the data is gone for good.

--apply keeps a dated copy of firstboot.yaml beside it and changes only the keys `role`, `database_server`
and `operators` (set to none: see roles.py). Nothing is restarted; run provision.sh next.
"""
import argparse, datetime, ipaddress, os, shutil, socket, subprocess, sys
sys.dont_write_bytecode = True                                  # root runs these from a packaged directory: leave no cache there
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import dbs_lib as L


def split(v):
    return [x.strip() for x in (v or "").replace(" ", ",").split(",") if x.strip()]


def set_keys(text, rendered, keys=("role", "database_server", "operators")):
    """firstboot.yaml with the top-level keys removed and `rendered` appended; every other line kept as it is."""
    out, skip = [], False
    for line in text.splitlines():
        if line.startswith(("# written by maluos-dbserver-setup", "# written by maluos-database-setup")):
            continue
        top = line[:1] not in ("", " ", "\t", "#")
        if top:
            skip = line.split(":", 1)[0].strip() in keys
        elif skip and line[:1] == "#":                      # a comment at the margin ends the block
            skip = False
        if not skip:
            out.append(line)
    while out and not out[-1].strip():
        out.pop()
    return "\n".join(out) + ("\n\n" if out else "") + rendered


def plan(args, raw, cfg, st):
    """(the new block, problems, notes). Problems stop --apply."""
    was = L.block(cfg)
    # a block written for another purpose (an office naming ITS database server) gives nothing but the neutral keys
    blk = was if raw.get("role") == L.ROLE else {key: was[key] for key in ("admin", "addresses", "cluster") if key in was}
    bad, notes = [], []
    k = L.kind(st, cfg)
    if k == "office":
        bad.append("this host runs the Business OS kernel: it is an office and its cluster holds the office's data. "
                   "A database server is another machine; nothing here converts an office.")
    elif k == "server" and not args.reset_cluster:
        bad.append("first boot already made this an ordinary server: its cluster holds a tenant, and the vault's and the gateway's "
                   "stores. An office that came to this cluster would find them and fail. Start the cluster again with "
                   "--reset-cluster --confirm " + socket.gethostname().split(".")[0] + " (everything in PostgreSQL on this host is deleted), "
                   "or reinstall choosing \"This server is the database server\" in the installer.")
    if args.reset_cluster:
        if k not in ("server",):
            bad.append(f"--reset-cluster is only for a server that first boot made an ordinary server; this host is: {k}")
        if args.confirm != socket.gethostname().split(".")[0]:
            bad.append(f"--reset-cluster needs --confirm {socket.gethostname().split('.')[0]} (this host's name, given by the operator)")
    # clients
    clients = [str(c) for c in (blk.get("clients") or [])]
    if args.clients is not None:
        clients = split(args.clients)
    for c in split(args.add_client):
        if c not in clients:
            clients.append(c)
    for c in split(args.remove_client):
        if c not in clients:
            notes.append(f"{c} is not in the list; nothing to remove")
        clients = [x for x in clients if x != c]
    own = {a["address"] for a in L.addresses()}
    for c in clients:
        try:
            net = ipaddress.ip_network(c, strict=False)
        except ValueError:
            bad.append(f"client {c}: not an address or a network (192.168.100.20 or 192.168.100.0/24). Names are not accepted: pg_hba admits by address.")
            continue
        if net.prefixlen == 0:
            bad.append(f"client {c} admits every address. Name the servers, or their network.")
        elif net.num_addresses > 1024:
            notes.append(f"client {c} admits {net.num_addresses} addresses; the servers' own addresses are tighter")
        if net.num_addresses == 1 and str(net.network_address) in own:
            notes.append(f"client {c} is this server itself")
    if not clients:
        bad.append("no clients: give the address of the kernel server (and of each application server) with --clients")
    # listen
    listen = args.listen or str(blk.get("listen") or "0.0.0.0")
    if listen not in ("0.0.0.0", "*", "::"):
        try:
            ipaddress.ip_address(listen)
            if listen not in own and not listen.startswith("127."):
                bad.append(f"listen {listen} is not an address of this server ({', '.join(sorted(own)) or 'none found'})")
        except ValueError:
            bad.append(f"listen {listen}: not an address")
    if listen.startswith("127."):
        bad.append("listen on loopback only: no other server could connect")
    # names
    names = [str(n) for n in (blk.get("names") or [])]
    if args.names is not None:
        names = split(args.names)
    host, fqdn = socket.gethostname().split(".")[0], socket.getfqdn()
    for n in names:
        if not L.valid_name(n):
            bad.append(f"name {n}: not a host name")
        elif n.lower().endswith(".internal"):
            bad.append(f"name {n} is an overlay name. The overlay's members are rows of the kernel's database, which is on this "
                       "server: the kernel cannot reach its database over the overlay when it starts. Use the LAN name.")
        else:
            got = L.resolves(n)
            if not got:
                notes.append(f"name {n} does not resolve on this server. That is fine here; it must resolve on every server that connects (LAN DNS, or a line in its /etc/hosts).")
            elif not (set(got) & own):
                notes.append(f"name {n} resolves to {', '.join(got)}, which is not an address of this server ({', '.join(sorted(own))})")
    if not names:
        notes.append(f"no names given: the certificate will carry {host}" + (f" and {fqdn}" if fqdn != host else "") + " only. The other servers must use exactly one of those.")
    for a in L.addresses():
        if a["dynamic"]:
            notes.append(f"{a['address']} on {a['interface']} came from DHCP: reserve it or make it static, the other servers connect to it")
    new = {key: blk[key] for key in blk if key not in ("listen", "clients", "names", "port", "tls")}     # admin, addresses, a test's cluster
    new.update({"listen": listen, "clients": clients})
    if names:
        new["names"] = names
    port = args.port or blk.get("port")
    if port:
        new["port"] = int(port)
    # the certificate
    if args.tls_cert or args.tls_key:
        if not (args.tls_cert and args.tls_key and os.path.exists(args.tls_cert) and os.path.exists(args.tls_key)):
            bad.append("--tls-cert and --tls-key must both name existing files")
        else:
            c = L.certificate(args.tls_cert)
            if not c:
                bad.append(f"{args.tls_cert} is not a certificate openssl reads")
            else:
                for n in names or [host]:
                    if not L.covers(c, n):
                        bad.append(f"the certificate {args.tls_cert} does not carry {n} (it has {', '.join(c['names']) or 'no names'})")
                if c["days"] is not None and c["days"] < 30:
                    bad.append(f"the certificate {args.tls_cert} has {c['days']} days left")
                rc1, m1, _ = L.run("openssl", "x509", "-in", args.tls_cert, "-noout", "-pubkey")
                rc2, m2, _ = L.run("openssl", "pkey", "-in", args.tls_key, "-pubout")
                if rc1 != 0 or rc2 != 0 or m1.strip() != m2.strip():
                    bad.append("the certificate and the key are not a pair")
            new["tls"] = {"cert": os.path.abspath(args.tls_cert), "key": os.path.abspath(args.tls_key)}
    elif isinstance(blk.get("tls"), dict):
        new["tls"] = blk["tls"]
    else:
        own_cert = os.path.join(L.mp.DB_SERVER_DIR, "server.crt")
        c = L.certificate(own_cert)
        lack = [n for n in names if c and not L.covers(c, n)]
        if lack and not args.new_certificate:
            bad.append(f"this server's certificate does not carry {', '.join(lack)}, and first boot keeps a certificate it finds. "
                       "Add --new-certificate to have it made again. Servers that already connect pinned the old one and will "
                       "each need the new db-ca.pem.")
        if args.new_certificate and not c:
            notes.append("--new-certificate: there is no certificate yet; first boot will make the first one")
    return new, bad, notes


def render(new):
    import yaml
    return ("# written by maluos-dbserver-setup (configure.py); `configure.py --show` reads it back\n"
            f"role: {L.ROLE}\n"
            "# no PostgreSQL logins for this server's Linux accounts: a superuser role named like another server's tenant\n"
            "# (maluos, by default) blocks that server's provisioning. `sudo maluctl db psql` is the way in here.\n"
            "operators: []\n" + yaml.safe_dump({"database_server": new}, default_flow_style=False, sort_keys=False))


def reset_cluster(cfg):
    """An ordinary server's cluster dropped and made again, empty: only after the operator typed the host's name."""
    ver, name, port, _ = L.cluster(cfg)
    if not ver:
        L.die("no PostgreSQL cluster found (pg_lsclusters)")
    only = os.environ.get("MALUOS_DBSERVER_SETUP_ONLY_CLUSTER")              # a test's guard: never another cluster
    if only and only != f"{ver}/{name}":
        L.die(f"refusing to drop {ver}/{name}: only {only} may be dropped in this run")
    if not os.environ.get("MALUOS_DBSERVER_SETUP_NO_UNITS"):
        units = list(L.SERVICES)
        rc, out, _ = L.run("systemctl", "list-units", "--plain", "--no-legend", "maluos-agent@*")
        units += [l.split()[0] for l in out.splitlines() if l.strip()]
        for u in units:
            subprocess.run(["systemctl", "disable", "--now", "--quiet", u], check=False, capture_output=True)
        L.say("DONE", f"stopped and disabled {', '.join(units)}")
        subprocess.run(["systemctl", "stop", "maludb-mc2dbd.service"], check=False, capture_output=True)   # first boot starts it again
    r = subprocess.run(["pg_dropcluster", "--stop", ver, name], capture_output=True, text=True)
    if r.returncode != 0:
        L.die(f"pg_dropcluster {ver} {name} failed: {r.stderr.strip()[:300]}")
    r = subprocess.run(["pg_createcluster", ver, name, "--port", str(port), "--start"], capture_output=True, text=True)
    if r.returncode != 0:
        L.die(f"pg_createcluster {ver} {name} failed: {r.stderr.strip()[:300]}  (the old cluster is gone; run it by hand, then provision.sh)")
    L.say("DONE", f"cluster {ver}/{name} dropped and made again, empty, on port {port}")
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    if os.path.exists(L.mp.DONE):
        os.rename(L.mp.DONE, f"{L.mp.DONE}.ordinary-server-{stamp}")          # first boot's record of the server this was
    for f in os.listdir(L.mp.SECRETS_DIR) if os.path.isdir(L.mp.SECRETS_DIR) else []:
        if f.startswith("pg-") and f.endswith(".password"):
            os.remove(os.path.join(L.mp.SECRETS_DIR, f))                       # passwords of roles that no longer exist


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--show", action="store_true"); g.add_argument("--check", action="store_true"); g.add_argument("--apply", action="store_true")
    ap.add_argument("--clients"); ap.add_argument("--add-client", default=""); ap.add_argument("--remove-client", default="")
    ap.add_argument("--names"); ap.add_argument("--listen"); ap.add_argument("--port", type=int)
    ap.add_argument("--tls-cert"); ap.add_argument("--tls-key"); ap.add_argument("--new-certificate", action="store_true")
    ap.add_argument("--reset-cluster", action="store_true"); ap.add_argument("--confirm", default="")
    args = ap.parse_args()
    L.need_root(sys.argv[1:]); L.need_maluos()
    raw, cfg = L.config()
    st = L.state()
    if args.show:
        blk = L.block(cfg)
        L.say("NOTE", f"this host is: {L.kind(st, cfg)}; role in {L.mp.CONFIG}: {raw.get('role') or '(none)'}")
        for key in ("listen", "port", "clients", "names", "addresses", "admin"):
            if blk.get(key) not in (None, "", []):
                L.say("NOTE", f"{key}: {', '.join(map(str, blk[key])) if isinstance(blk[key], list) else blk[key]}")
        L.say("NOTE", "tls: " + ("the company's certificate " + str(blk["tls"].get("cert")) if isinstance(blk.get("tls"), dict) else "self-signed, made by first boot"))
        return 0
    new, bad, notes = plan(args, raw, cfg, st)
    for n in notes:
        L.say("NOTE", n)
    for b in bad:
        L.say("FAIL", b)
    if bad:
        L.say("FAIL", "nothing was written" if args.apply else "the configuration would be refused")
        return 1
    text = render(new)
    if args.check:
        L.say("PASS", "the configuration is sound; --apply would write:")
        print(text, end="")
        return 0
    if args.reset_cluster:
        reset_cluster(cfg)
    if args.new_certificate:
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        for f in ("server.crt", "server.key"):
            pth = os.path.join(L.mp.DB_SERVER_DIR, f)
            if os.path.exists(pth):
                os.rename(pth, f"{pth}.replaced-{stamp}")
        L.say("DONE", "the old certificate set aside; provisioning makes the new one (then export.sh again, for every server that connects)")
    old = L.read(L.mp.CONFIG) or ""
    if old:
        keep = f"{L.mp.CONFIG}.before-dbserver-setup-{datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ')}"
        shutil.copy2(L.mp.CONFIG, keep)
        L.say("DONE", f"kept {keep}")
    out = set_keys(old, text)
    import yaml
    got = yaml.safe_load(out) or {}
    if got.get("role") != L.ROLE or got.get("database_server") != new or got.get("operators") != []:
        L.die("the file did not read back as written; nothing changed")
    tmp = L.mp.CONFIG + ".new"
    with open(tmp, "w") as f:
        f.write(out)
    if old:
        shutil.copymode(L.mp.CONFIG, tmp)
    os.replace(tmp, L.mp.CONFIG)
    L.say("DONE", f"{L.mp.CONFIG}: role {L.ROLE}; listen {new['listen']}; clients {', '.join(new['clients'])}; names {', '.join(new.get('names') or []) or '(the host name only)'}")
    L.say("NEXT", "provision.sh  (first boot again: a minute; PostgreSQL restarts once when the configuration changed)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
