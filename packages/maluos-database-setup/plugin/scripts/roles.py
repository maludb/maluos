#!/usr/bin/env python3
"""roles.py: no PostgreSQL superuser on a database server but `postgres`.

  roles.py --check    list superuser roles other than postgres; exit 1 when one is named like a Linux account here
  roles.py --fix      drop those (provision.sh runs this after first boot)

Why: first boot (maluos-firstboot up to 0.1.24 at least) gives every Linux account of a server a superuser login
in its PostgreSQL, on a database server too. An ISO install's account is `maluos`, and `maluos` is also the
default name of the tenant that every other server creates here through the admin role. The admin role is not a
superuser, so it cannot use a superuser's role: that server's provisioning stops at
  CREATE SCHEMA "maluos" AUTHORIZATION "maluos": must be able to SET ROLE "maluos".
On a database server the operator needs no such login: `sudo maluctl db psql` opens a session as postgres.
configure.py therefore writes `operators: []`, and this removes the logins an earlier provisioning made.

Only roles that are superusers AND named like a Linux login account of this host are touched: that is exactly
what first boot made. A role that owns something is not dropped (PostgreSQL refuses); it is reported.
"""
import os, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import dbs_lib as L


def main():
    fix = "--fix" in sys.argv
    L.need_root(sys.argv[1:]); L.need_maluos()
    raw, cfg = L.config()
    st = L.state()
    if L.kind(st, cfg) != "database":
        L.say("NOTE", "this host is not a provisioned database server: nothing to do"); return 0
    out = L.sql("SELECT coalesce(string_agg(rolname, ',' ORDER BY rolname), '') FROM pg_roles WHERE rolsuper AND rolname <> 'postgres'", cfg=cfg)
    supers = [r for r in out.split(",") if r]
    accounts = L.accounts()
    ours = [r for r in supers if r in accounts]
    for r in supers:
        if r not in accounts:
            L.say("NOTE", f"role {r} is a superuser and not a Linux account of this host: left alone")
    if not ours:
        L.say("PASS", "no Linux account of this host has a superuser login in PostgreSQL")
        return 0
    if not fix:
        L.say("FAIL", f"superuser logins made by first boot for this host's accounts: {', '.join(ours)}. A server whose tenant has "
                      "one of these names cannot provision here. provision.sh (or roles.py --fix) removes them")
        return 1
    rc = 0
    for r in ours:
        try:
            L.sql(f"DROP ROLE {L.mp.qi(r)}", cfg=cfg)
            L.say("DONE", f"dropped the superuser login {r} (`sudo maluctl db psql` is the operator's way in)")
        except Exception as e:
            rc = 1
            L.say("FAIL", f"could not drop the superuser login {r}: {str(e).splitlines()[0][:200]}. It owns something; "
                          "a server whose tenant is named {r} cannot provision here until it is gone".replace("{r}", r))
    return rc


if __name__ == "__main__":
    sys.exit(main())
