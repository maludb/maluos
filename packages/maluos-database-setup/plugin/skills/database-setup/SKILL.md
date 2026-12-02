---
name: database-setup
description: Set up this freshly installed MaluOS server as the database server of an office - PostgreSQL 18 with the MaluDB engine, for the Business OS kernel and the memory system that run on other servers. Use when the operator says "set up the database server", "make this the database server", "configure PostgreSQL for the office", "add a server to the database's clients", or right after installing MaluOS on the machine that will hold the data.
---

# Database server setup

You are setting up **this machine** as a MaluOS database server. It will run PostgreSQL 18 with the
MaluDB engine and the engine's listener, and nothing else of an office: no Business OS kernel, no
applications, no vault, no gateway. The kernel server and the application servers are other machines;
they keep their data here (the kernel's database, the memory system's, each application's) and reach
it over TLS as an admin role that is not a superuser.

Everything privileged goes through the scripts in `${CLAUDE_PLUGIN_ROOT}/scripts/`. The package's
sudoers rule lets the operator's account run exactly those as root without a password; they re-run
themselves through `sudo -n`. Do not edit `/etc/maluos/firstboot.yaml`, `pg_hba.conf` or
`postgresql.conf` yourself, do not run `psql` as `postgres`, and do not improvise a step a script
refuses: say what it said and stop.

## Rules

- **Never read, print or copy a secret.** The admin role's password lives in root-only files
  (`/var/lib/maluos/secrets/db-admin.password`, and `db-admin.txt` in an export). Do not `cat` them, do
  not pass them on a command line, do not put them in your answer. The operator moves them (`scp` in
  their own terminal).
- **One question at a time**, with the value you found as the default. The operator may not know what
  pg_hba is; ask for "the address of the server that will run the kernel", not for a CIDR.
- **Report scripts' lines as they are.** A `FAIL` is a stop, not a suggestion. `NOTE` lines are for the
  operator: pass on the ones that need a decision.
- **Resumable.** Every script checks before it acts and is safe to repeat. Start every session with
  Phase 0 and continue from what it says.
- The two destructive options (`--reset-cluster`, `--new-certificate`) are only ever added after the
  operator has been told, in plain words, what is lost, and has answered. For `--reset-cluster` the
  operator types this host's name themselves; never fill it in for them.

## Phase 0: where are we

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/preflight.py --human
```

Read `this host is:` and `phase:`.

| `this host is` | Meaning | Do |
|---|---|---|
| `database` | already provisioned as a database server | go by `phase:` (ready → Phase 4; `configuration-changed` → Phase 3; `certificate-lacks-names` → Phase 2 with the names) |
| `fresh` | first boot has provisioned nothing yet | if the first-boot unit says `running`, wait and run preflight again; else Phase 1 |
| `server` | installed as an ordinary server: first boot made a tenant, a vault store and a gateway store **on this cluster** | Phase 1, and read "An ordinary server" below before Phase 2 |
| `office` | the Business OS kernel runs here | **stop.** This is an office. A database server is a different machine. Say so; offer nothing else. |

If `packages:` shows `MISSING` for `postgresql-18` or `postgresql-18-maludb-core`, stop: the package
`maluos-database-setup` depends on both, so the install is broken (`sudo apt install -f`).

## Phase 1: the interview

Ask, one at a time, showing what preflight found:

1. **The name the other servers will use for this one** (for example `db-1.example.lan`). It goes into
   the certificate, and the other servers verify it. It must resolve on those servers: LAN DNS, or a
   line in each one's `/etc/hosts`. Not a name ending in `.internal` (the estate's overlay name cannot
   be used: the overlay's members are rows of the kernel's database, which is here). If the operator
   has no name, the host's own name works as long as the other servers resolve it.
2. **This server's address** on the network the servers share (preflight's `host:` line). If it says
   `(DHCP)`, tell the operator the address must be reserved or made static before an office depends on
   it. That is theirs to do on the router or in netplan; do not change the network yourself.
3. **Who connects**: the address of the kernel server, and of each application server if there are
   any. Addresses, or a network such as `192.168.100.0/24` if they prefer to admit the segment.
   Servers can be added later (Phase 6), so one address is enough to start.
4. **The certificate**: self-signed and made here (the default; the office pins it, ten years), or the
   company's own certificate and key as two files on this server.
5. Only if they raise it: listening on one address instead of all (`--listen`), another port
   (`--port`; 5432 is the default).

## Phase 2: check, then write

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/configure.py --check --clients <a,b> --names <name> [--listen <addr>] [--port <n>] [--tls-cert <f> --tls-key <f>]
```

Show the block it would write and its `NOTE` lines. On `FAIL`, fix the answer with the operator and
check again. Then the same arguments with `--apply`. It keeps a dated copy of `firstboot.yaml` and
restarts nothing.

### An ordinary server

When preflight said `server`, `--check` fails with the reason: the cluster already holds that server's
own tenant and stores, and an office arriving later would find them and break. There are two ways out;
put both to the operator:

- **Reinstall** from the ISO and choose "This server is the database server" on the installer's
  First boot screen. Nothing to delete by hand; best when the machine was installed minutes ago anyway.
- **Start the cluster again here**: `--reset-cluster --confirm <this host's name>` added to `--apply`.
  It stops and disables the vault, the gateway, the memory service and the MaluDB API on this host,
  **drops the PostgreSQL cluster with every database in it**, and makes an empty one. Right for a
  machine that has only just been installed and holds nothing. Ask: "Is there anything in PostgreSQL
  on this machine you need? Everything in it will be deleted." Only on a clear no, ask them to type
  the host's name, and use what they typed.

### A certificate that lacks the name

If `--check` says the certificate does not carry a name: first boot keeps a certificate it finds, so a
name added later needs `--new-certificate`. On a server no office uses yet (preflight `in use:` shows
no other databases and nobody connected) add it without ceremony. Otherwise say first: every server
that already connects pinned the old certificate and stops connecting until it gets the new
`db-ca.pem` (Phase 5 again, on each).

## Phase 3: provision

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/provision.sh
```

About a minute. PostgreSQL restarts once when its configuration changed; tell the operator first if
preflight showed servers connected. On failure show the lines that name the step and stop.

## Phase 4: verify

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/verify.py
```

Every line must be `PASS`. It ends by doing what an office will do: it logs in as the admin role over
TLS with the certificate verified, makes a database from the engine's template (the memory system's
case), a plain database and a role (the kernel's case), and removes them. Common failures are in
`references/troubleshooting.md`; read it before proposing a fix.

Two `NOTE`s always need saying to the operator: the check cannot see from here whether another
server's address is admitted (that is checked on that server, Phase 5), and **backups are not set up**
by this package.

## Phase 5: hand over

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/export.sh            # /root/db-export
```

Tell the operator, from its output:

- the two files to copy to the kernel server (and each application server): `db-admin.txt` and
  `db-ca.pem`, with the `scp` line it printed, to run **in their own terminal on the other server**;
- the name to give there;
- on the kernel server: `maluos-office-setup`, and at "where the data lives" choose the database
  server, give the name and the two files. Its check (`maluctl office-setup database --check`) is the
  one that proves the address is admitted and the name resolves;
- when every server has provisioned: `sudo rm -r /root/db-export`.

Read `references/handoff.md` for what the office does with them and what to expect on this server
afterwards (its databases and roles appearing here).

Then the summary:

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/preflight.py --report
```

Give it to the operator as it is.

## Phase 6: later

- **Another server**: `configure.py --apply --add-client <address>`, then `provision.sh`, `verify.py`,
  and the same two files to that server. Removing one: `--remove-client`.
- **Watching this server from the office** (after the office exists): the operator mints a join code
  on the kernel server (Settings → Desks, "A server node") and runs here, in their own terminal,
  `sudo maluctl estate join https://app.<domain> --code <CODE> --kind server --bare`. The code is
  shown once; do not ask for it in the conversation.
- **State at any time**: `/database-check`, or `maluctl database-setup check` without Claude.
