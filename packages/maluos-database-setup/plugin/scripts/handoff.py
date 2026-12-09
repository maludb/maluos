#!/usr/bin/env python3
"""handoff.py: the instructions for the servers that will keep their data on this database server.

  handoff.py [--kernel ADDRESS] [--app ADDRESS[,ADDRESS]] [--operator NAME] [--dir /root/db-export] [--write]

  --kernel ADDRESS   the kernel server (the application server that runs the MaluDB Business OS kernel)
  --app ADDRESS      an application server without a kernel; several separated by commas, or given again
  --operator NAME    the operator's account on those servers (default: the account that ran this)
  --dir DIR          where export.sh wrote the files (default /root/db-export)
  --write            also keep the instructions as DIR/CONNECT.md

Prints markdown with this server's real values: the name, the port, the certificate's fingerprint, the copy
command and the commands to run on each server. With no --kernel and no --app, one section for each kind with
ADDRESS left to fill in. Refuses (FAIL lines, exit 1) when this is not a provisioned database server, when
export.sh has not run, when the certificate does not carry the name, or when an address given is not admitted.

Never reads or prints a password: it looks at db-admin.txt's presence and mode, not its contents.
"""
import argparse, ipaddress, json, os, socket, stat, sys
sys.dont_write_bytecode = True                                  # root runs these from an installed directory: leave no cache there
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import dbs_lib as L


FACTS = "db-server.json"          # what maluos-appserver-setup reads on the other server; no secret in it


def write_facts(f):
    """The database server's name, address and port beside the two files, so the other server asks nothing."""
    path = os.path.join(f["dir"], FACTS)
    with open(path, "w") as fh:
        json.dump({"name": f["name"], "address": f["address"], "port": f["port"], "admin": f["admin"],
                   "fingerprint": f["cert"].get("fingerprint"), "host": f["host"], "format": 1}, fh, indent=2)
        fh.write("\n")
    os.chmod(path, 0o644)


def split(values):
    return [x.strip() for v in (values or []) for x in v.replace(" ", ",").split(",") if x.strip()]


def admitted(addr, clients):
    try:
        a = ipaddress.ip_address(addr)
    except ValueError:
        return None
    for c in clients:
        try:
            if a in ipaddress.ip_network(str(c), strict=False):
                return True
        except ValueError:
            continue
    return False


def facts(args):
    """(the values the instructions need, problems)."""
    bad = []
    raw, cfg = L.config()
    st = L.state()
    k = L.kind(st, cfg)
    if k != "database":
        return None, [f"this host is not a provisioned database server (it is: {k}). preflight.py --human says what to do."]
    ds = st.get("database_server") or {}
    frag = os.path.join(args.dir, "database-server.yaml")
    cred, ca = os.path.join(args.dir, "db-admin.txt"), os.path.join(args.dir, "db-ca.pem")
    if not (os.path.exists(frag) and os.path.exists(cred) and os.path.exists(ca)):
        return None, [f"{args.dir} does not hold the export (db-admin.txt, db-ca.pem, database-server.yaml): run export.sh first"]
    if stat.S_IMODE(os.stat(cred).st_mode) & 0o077:
        bad.append(f"{cred} is readable by others; export.sh again (it writes it mode 600)")
    import yaml
    blk = (yaml.safe_load(open(frag)) or {}).get("database_server") or {}
    name, port, admin = str(blk.get("host") or ""), int(blk.get("port") or 5432), str(blk.get("admin") or "maluos_admin")
    cert = L.certificate(ca)
    if not cert:
        bad.append(f"{ca} is not a certificate openssl reads; export.sh again")
    elif not L.covers(cert, name):
        bad.append(f"the certificate does not carry {name} (it has {', '.join(cert['names']) or 'no names'}): "
                   f"configure.py --apply --names {name} --new-certificate, provision.sh, export.sh")
    own = [a for a in L.addresses()]
    listen = str(ds.get("listen") or "")
    address = listen if listen and listen not in ("0.0.0.0", "*", "::") else (own[0]["address"] if own else None)
    clients = [str(c) for c in (ds.get("clients") or [])]
    servers = [("kernel", a) for a in split([args.kernel] if args.kernel else [])] + [("app", a) for a in split(args.app)]
    for _, a in servers:
        ok = admitted(a, clients)
        if ok is None:
            bad.append(f"{a} is not an address. Give the address the other server connects from (pg_hba admits by address).")
        elif not ok:
            bad.append(f"{a} is not admitted (admitted: {', '.join(clients) or 'nobody'}): "
                       f"configure.py --apply --add-client {a}, provision.sh, verify.py, then this again")
    cl = L.cluster(cfg)
    networks = []
    for c in clients:
        try:
            if ipaddress.ip_network(c, strict=False).num_addresses > 1:
                networks.append(c)
        except ValueError:
            pass
    return {"networks": networks, "name": name, "port": port, "admin": admin, "address": address, "dynamic": [a["address"] for a in own if a["dynamic"]],
            "cert": cert or {}, "clients": clients, "servers": servers, "dir": args.dir, "host": socket.gethostname().split(".")[0],
            "operator": args.operator, "cluster": f"{cl[0]}-{cl[1]}" if cl[0] else "18-main",
            "listener": bool(st.get("listener"))}, bad


def copy_block(f, target):
    return (f"```bash\n# on the database server ({f['host']}), in your own terminal: it asks for {f['operator']}'s password on the other server\n"
            f"sudo scp -p {f['dir']}/db-admin.txt {f['dir']}/db-ca.pem {f['dir']}/{FACTS} {f['operator']}@{target}:\n```\n")


PROMPT = ("Connect this machine to the database server. Clone\n"
          "https://github.com/maludb/maluos-appserver-setup and follow its SETUP.md.")


def install_block(f):
    return (f"```bash\n# on the other server: into root's keeping, and out of your home\n"
            f"sudo install -m 600 -o root -g root ~/db-admin.txt /root/db-admin.txt\n"
            f"sudo install -m 644 -o root -g root ~/db-ca.pem /root/db-ca.pem\n"
            f"rm ~/db-admin.txt ~/db-ca.pem ~/{FACTS}\n```\n")


def name_block(f):
    line = f"{f['address'] or 'ADDRESS-OF-' + f['host']}  {f['name']}"
    return (f"```bash\n# on the other server: does the name resolve?\ngetent hosts {f['name']}\n"
            f"# only when that prints nothing (no LAN DNS for it):\necho '{line}' | sudo tee -a /etc/hosts\n```\n")


def database_step(f):
    opt = f"--host {f['name']}" + (f" --port {f['port']}" if f["port"] != 5432 else "") + (f" --admin {f['admin']}" if f["admin"] != "maluos_admin" else "")
    return (f"```bash\nsudo maluctl office-setup database --check {opt} --credential /root/db-admin.txt --ca /root/db-ca.pem\n"
            f"sudo maluctl office-setup database --apply {opt} --credential /root/db-admin.txt --ca /root/db-ca.pem\n```\n")


def render(f):
    c, out = f["cert"], []
    w = out.append
    w(f"# Connecting to the database server {f['host']}\n")
    w("Run these on each MaluOS server that will keep its data here. Nothing in this document is a secret; the "
      "admin role's password is in `db-admin.txt`, which you copy yourself and which never goes into a chat, a ticket or an email.\n")
    w("| | |\n|---|---|")
    w(f"| Name to connect to | `{f['name']}` (the certificate carries it; an address or another name will be refused) |")
    w(f"| Address | {f['address'] or 'see `ip -4 addr` on the database server'} |")
    w(f"| Port | {f['port']} |")
    w(f"| Admin role | `{f['admin']}` (creates the roles and databases of the other servers; not a superuser) |")
    w(f"| TLS | required, certificate verified (`sslmode=verify-full`); {'self-signed' if c.get('self_signed') else 'issued'}, {c.get('days')} days left |")
    w(f"| Certificate fingerprint (SHA-256) | `{c.get('fingerprint') or '-'}` |")
    w(f"| Admitted addresses | {', '.join(f['clients']) or 'none'} |")
    w(f"| Files | in `{f['dir']}` on the database server: `db-admin.txt` (secret, mode 600), `db-ca.pem` and `{FACTS}` (public) |")
    if f["dynamic"]:
        w(f"\n**Before anything else:** {', '.join(f['dynamic'])} on the database server came from DHCP. Reserve it in the DHCP server or make "
          "it static; every server below connects to it.")
    servers = f["servers"] or [("kernel", "ADDRESS"), ("app", "ADDRESS")]
    for kind, addr in servers:
        generic = addr == "ADDRESS"
        if kind == "kernel":
            w(f"\n## The kernel server{'' if generic else ' (' + addr + ')'}\n")
            w("The application server that runs the MaluDB Business OS kernel. Installed from the MaluOS server ISO; "
              "`maluos-office-setup` is on it. Do this **before** the office holds data: an office that already has "
              "data cannot be moved here yet, and `--apply` refuses one.\n")
        else:
            w(f"\n## An application server without a kernel{'' if generic else ' (' + addr + ')'}\n")
            w("A MaluOS server that runs applications and no kernel. It gets a database and roles of its own here, named after "
              "its host. The kernel server must be connected first.\n")
        if generic and f["networks"]:
            w(f"ADDRESS below is that server's address. Any server on {', '.join(f['networks'])} is admitted already; one elsewhere "
              "is admitted on the database server with `/dbserver-connect`.\n")
        elif generic:
            w(f"0. **Admit its address**, on the database server: `/dbserver-connect` in Claude Code, or "
              f"`configure.py --apply --add-client ADDRESS`, `provision.sh`, `verify.py`. Admitted now: {', '.join(f['clients']) or 'nobody'}.\n")
        w("1. **Copy the three files** (the password, the certificate, and this server's name and address).\n")
        w(copy_block(f, addr))
        if kind == "kernel":
            w("2. **On that server, in Claude Code**, give this prompt. It finds the files, checks this database server, "
              "connects, provisions and verifies, and asks you once before it starts:\n")
            w(f"```\n{PROMPT}\n```\n")
            w("That is all. The rest of this section is the same thing by hand, for a server without Claude Code.\n")
            w("### By hand\n")
        w("1b. **The files into root's keeping.**\n")
        w(install_block(f))
        w("2. **The name.**\n")
        w(name_block(f))
        w("3. **Check, then point this server at the database.** The check logs in as the admin role over TLS with the "
          "certificate verified and says which side to fix when it cannot.\n")
        w(database_step(f))
        if kind == "kernel":
            w("   Or the interview: `maluos-office-setup`, and at \"where the data lives\" choose the database server and give "
              f"`{f['name']}` and the two files.\n")
            w("4. **Provision.**\n")
            w("```bash\nsudo maluctl provision --force\nsudo maluctl db status      # where the data is: reached as "
              f"{f['admin']}, not a superuser\n```\n")
        else:
            w("4. **Join the kernel and install the applications.** On the kernel server, admit this server's address "
              "(`components.maludb-os-core.application_servers` in its `firstboot.yaml`, then `sudo maluctl provision --force`) "
              "and mint a join code for the applications this server will run. Then here:\n")
            w("```bash\nsudo maluctl office-setup application-server --check --kernel http://KERNEL-NAME:8081\n"
              "sudo maluctl office-setup application-server --apply --kernel http://KERNEL-NAME:8081 --apps APP[,APP] \\\n"
              "     --estate-url https://app.YOUR-DOMAIN --code-file /root/join-code.txt\n"
              "sudo maluctl provision --force\nsudo maluctl status         # the role, the applications, its names on the database server\n```\n")
            w("   The join code is valid for fifteen minutes and used once; put it in `/root/join-code.txt` yourself, not in a chat.\n")
    w("\n## When the check fails\n")
    w("| The check says | Fix, on the database server |\n|---|---|")
    w("| this server's address is not admitted | `/dbserver-connect`, or `configure.py --apply --add-client <the address>`, `provision.sh`. "
      f"Behind NAT the address PostgreSQL sees is another one: `sudo journalctl -u postgresql@{f['cluster']} -n 20` names it |")
    w(f"| the name is not in the certificate | connect as `{f['name']}`, or add the other name: `configure.py --apply --names … --new-certificate`, "
      "`provision.sh`, `export.sh`, and the new `db-ca.pem` to every server |")
    w("| the password is wrong | the copy is stale: `export.sh` again and copy `db-admin.txt` again |")
    w(f"| nothing listens, or a timeout | `verify.py` on the database server (the listen address, the firewall on port {f['port']}), then the network between the two |")
    w("\n## Afterwards\n")
    w("- On the database server appear, made through the admin role: the kernel's database `maludb_os`, the office's tenant and the "
      "vault's and gateway's stores in `maludb`, the memory system's databases from `maludb_template`, one database per application, "
      "and a role per service. An application server's are named after its host.")
    w("- **One database server serves one kernel server** and that kernel's application servers. A second kernel would claim the same names.")
    w(f"- When every server has provisioned, on the database server: `sudo rm -r {f['dir']}`. The password stays in root's keeping there; "
      "`export.sh` writes the files again for a later server.")
    w("- **Backups are not set up.** Nothing in MaluOS backs this cluster up yet: `pg_dump`, `pg_basebackup` or the company's backup tool, "
      "as for any PostgreSQL 18.")
    w(f"- The database server's address and the name `{f['name']}` must stay what they are; the certificate"
      + (f" expires {c.get('not_after')}." if c.get("not_after") else " has an expiry date."))
    return "\n".join(out) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--kernel"); ap.add_argument("--app", action="append", default=[])
    ap.add_argument("--operator", default=os.environ.get("SUDO_USER") or "maluos")
    ap.add_argument("--dir", default="/root/db-export"); ap.add_argument("--write", action="store_true")
    ap.add_argument("--facts", action="store_true", help="write db-server.json only, print nothing (export.sh does this)")
    args = ap.parse_args()
    L.need_root(sys.argv[1:]); L.need_maluos()
    if not os.path.isabs(args.dir):
        L.die("give an absolute directory")
    f, bad = facts(args)
    for b in bad:
        L.say("FAIL", b)
    if bad:
        return 1
    write_facts(f)
    if args.facts:
        return 0
    text = render(f)
    print(text, end="")
    if args.write:
        path = os.path.join(args.dir, "CONNECT.md")
        with open(path, "w") as fh:
            fh.write(text)
        os.chmod(path, 0o644)
        print(f"\nNOTE  kept as {path} (no secret in it)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
