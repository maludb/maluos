---
name: dbserver-connect
description: Connect one more MaluOS server to this database server, or give the connection instructions again - admit the address of a kernel server or an application server, and produce the exact steps to run on it. Use when the operator says "connect an application server", "add a server to the database", "the kernel server cannot connect", "give me the connection instructions again", "remove a server from the database's clients".
---

# Connect a server to this database server

This machine is already a database server (`/dbserver-setup` made it one). Here you admit another
server's address and give the operator the steps to run on that server. The rules of `/dbserver-setup`
hold: scripts only, never a secret in the conversation, `FAIL` is a stop.

## 1. Where are we

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/preflight.py --human
```

Go on only when `this host is: database`. Anything else is `/dbserver-setup`'s. Read `configured:` for
the addresses admitted now and `in use:` for who is connected.

## 2. Ask

One at a time:

1. **Which server**: its address on the network the servers share. An address, not a name.
2. **What it is**: the kernel server (it runs the MaluDB Business OS kernel), or an application server
   without a kernel. A database server serves **one** kernel server; if `in use:` already shows the
   kernel's database `maludb_os` and the operator names a second kernel, say so and stop.

## 3. Admit it

Skip when the address is already admitted.

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/configure.py --apply --add-client <address>
${CLAUDE_PLUGIN_ROOT}/scripts/provision.sh
${CLAUDE_PLUGIN_ROOT}/scripts/verify.py
```

`provision.sh` reloads PostgreSQL; sessions of servers already connected are not dropped.

## 4. The instructions

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/export.sh
${CLAUDE_PLUGIN_ROOT}/scripts/handoff.py --kernel <address> --write      # or --app <address>
```

Give `handoff.py`'s output to the operator in full, as it is. It contains no secret. The copy of the
two files is theirs to run in their own terminal.

## When the other server's check fails

The operator comes back with what `maluctl office-setup database --check` said there:

| It said | Do here |
|---|---|
| the address is not admitted | the address PostgreSQL saw may differ (NAT, a second interface). `preflight.py --human` and the server's log name it; step 3 with that address |
| the name is not in the certificate | the operator used another name. Either they use the one in the instructions, or: `configure.py --apply --names <all names> --new-certificate` after telling them that **every** server already connected needs the new `db-ca.pem`; then `provision.sh`, `export.sh`, `handoff.py` |
| the password is wrong | `export.sh` again; they copy `db-admin.txt` again |
| nothing listens, a timeout | `verify.py`; its lines on the listen address and the firewall. Opening a firewall is the operator's |

## Removing a server

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/configure.py --apply --remove-client <address>
${CLAUDE_PLUGIN_ROOT}/scripts/provision.sh
```

Its databases and roles stay; removing them is the operator's decision and not done here.
