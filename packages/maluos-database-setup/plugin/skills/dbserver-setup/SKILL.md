---
name: dbserver-setup
description: Set up this freshly installed MaluOS server as the database server of an office - PostgreSQL 18 with the MaluDB engine, for the Business OS kernel and the memory system that run on other servers. Use when the operator says "set up the database server", "make this the database server", "configure PostgreSQL for the office", "add a server to the database's clients", or right after installing MaluOS on the machine that will hold the data.
---

# Database server setup

You are setting up **this machine** as a MaluOS database server. It will run PostgreSQL 18 with the
MaluDB engine and the engine's listener, and nothing else of an office: no Business OS kernel, no
applications, no vault, no gateway. The kernel server and the application servers are other machines;
they keep their data here (the kernel's database, the memory system's, each application's) and reach
it over TLS as an admin role that is not a superuser.

Everything privileged goes through the scripts in `${CLAUDE_PLUGIN_ROOT}/scripts/` (when you were sent
here by `SETUP.md` rather than started with the plugin loaded, that is the `ROOT` it defined). The
sudoers rule that `bootstrap.sh` or the package installed lets the operator's account run exactly
those as root without a password; they re-run
themselves through `sudo -n`. Do not edit `/etc/maluos/firstboot.yaml`, `pg_hba.conf` or
`postgresql.conf` yourself, do not run `psql` as `postgres`, and do not improvise a step a script
refuses: say what it said and stop.

## Rules

- **Never read, print or copy a secret.** The admin role's password lives in root-only files
  (`/var/lib/maluos/secrets/db-admin.password`, and `db-admin.txt` in an export). Do not `cat` them, do
  not pass them on a command line, do not put them in your answer. The operator moves them (`scp` in
  their own terminal).
- **Do the work; do not hand it back.** One confirmation before anything is written (Phase 1), then
  every phase to the end without another question. Ask again only when a script fails on something
  only the operator can supply. Never give the operator a step you can run.
- **Report scripts' lines as they are.** A `FAIL` is a stop, not a suggestion. `NOTE` lines are for the
  operator: pass on the ones that need a decision.
- **Resumable.** Every script checks before it acts and is safe to repeat. Start every session with
  Phase 0 and continue from what it says.
- The two destructive options (`--reset-cluster`, `--new-certificate`) are only ever added after the
  operator has been told, in plain words, what is lost, and has said yes. On a new install that yes is
  the one of Phase 1. On a machine that is **not** a new install, `--reset-cluster` also needs the
  operator to type this host's name themselves.

## Phase 0: where are we

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/preflight.py --human
```

Read `this host is:` and `phase:`.

| `this host is` | Meaning | Do |
|---|---|---|
| `database` | already provisioned as a database server | go by `phase:` (ready → Phase 4; `configuration-changed` → Phase 3; `certificate-lacks-names` → Phase 2 with the names) |
| `fresh` | first boot has provisioned nothing yet | if the first-boot unit says `running`, wait (check again every half minute yourself; do not ask the operator to); else Phase 1 |
| `server` | installed as an ordinary server: first boot made a tenant, a vault store and a gateway store **on this cluster** | Phase 1; "An ordinary server" there says when one yes is enough |
| `office` | the Business OS kernel runs here | **stop.** This is an office. A database server is a different machine. Say so; offer nothing else. |

If `packages:` shows `MISSING` for `postgresql-18` or `postgresql-18-maludb-core`, stop: the
operator runs `bootstrap.sh` again in their own terminal (it installs them), or `sudo apt install -f`.

## Phase 1: one proposal, one yes

**Do not interview.** The operator asked for a database server, not for a list of decisions. Preflight
has already worked out the answers (its `proposal:` lines). Put them to the operator **once**, in a
short message that ends with a single question, and do everything else yourself.

The message, in plain words, no more than this:

- what you will do: make this machine the database server, reachable as `<name>`, admitting the
  servers on `<network>` over TLS with a password, with a certificate made here;
- **only if** preflight says the machine was installed as an ordinary server and is a new install:
  one sentence saying the PostgreSQL that first boot set up here (an empty office: its `maludb`
  database and the vault, gateway, memory and API services) will be deleted and made again, and that
  nothing else is on it;
- "Shall I go ahead?" and that they can instead name a different name, network or addresses.

On a yes, run Phases 2 to 5 without another question. If the operator changes a value, use it and go
on; do not ask again.

What does **not** go in that message: `pg_hba`, CIDR notation explained, the certificate's options,
the port, the reinstall alternative, packages preflight lists, the DHCP note. Hold the notes for the
final summary (Phase 5).

The defaults, and when to leave them:

| | Default (from `proposal:`) | Ask only when |
|---|---|---|
| Name | the host's full name, else its short name | never; the operator may give another. Never a name ending in `.internal` |
| Who connects | the network this server's own address is on | preflight found no address |
| Certificate | self-signed, made here | the operator says they have the company's certificate (`--tls-cert`, `--tls-key`) |
| Listen address, port | every address, 5432 | the operator raises it |

Admitting the network still means TLS, the admin role's password and the certificate check for every
connection. The operator can narrow it to single addresses later with `/dbserver-connect`.

### An ordinary server

Preflight says `this host is: server` when the installer was not told "This server is the database
server": first boot made an office's stores on this cluster, and they have to go.

- **`a new install`** in the proposal (first boot ran within the last three days, the cluster holds
  nothing but first boot's own `maludb`, nobody is connected): the yes above covers it. Use the
  proposal's arguments as they are; they carry `--reset-cluster --confirm <this host's name>`.
- **`NOT a new install`**: stop and say why, with preflight's reason. Starting the cluster again here
  deletes real data. Only if the operator says so in their own words **and types this host's name
  themselves** do you add `--reset-cluster --confirm <what they typed>`. Never fill it in.

### This host is: office

Stop. The kernel runs here; the database server is another machine. Offer nothing else.

## Phase 2: check, then write

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/configure.py --check <the proposal's arguments, with the operator's changes>
```

On `PASS`, the same arguments with `--apply`, at once: the operator already said yes, so do not show
the block and ask again. It keeps a dated copy of `firstboot.yaml` and restarts nothing. On `FAIL`,
fix what it names if the fix is yours (a value from the operator that it refused: say which, and ask
for that one value); otherwise stop with its line.

### A certificate that lacks the name

On a server that is already a database server, a name added later needs `--new-certificate`, because
first boot keeps a certificate it finds. When preflight's `in use:` shows no other databases and
nobody connected, add it without asking. Otherwise say first: every server that already connects
pinned the old certificate and stops connecting until it gets the new `db-ca.pem` (Phase 5 again, on
each), and wait for a yes.

## Phase 3: provision

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/provision.sh
```

About a minute. PostgreSQL restarts once when its configuration changed; say so first only if
preflight showed servers connected. On failure show the lines that name the step and stop.

## Phase 4: verify

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/verify.py
```

Every line must be `PASS`. It ends by doing what an office will do: it logs in as the admin role over
TLS with the certificate verified, makes a database from the engine's template (the memory system's
case), a plain database and a role (the kernel's case), and removes them. Common failures are in
`references/troubleshooting.md`; read it before proposing a fix.

Two `NOTE`s go into the final summary (not a question, do not stop for them): the check cannot see from here whether another
server's address is admitted (that is checked on that server, Phase 5), and **backups are not set up**
by this package.

## Phase 5: hand over

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/export.sh            # /root/db-export
${CLAUDE_PLUGIN_ROOT}/scripts/handoff.py --write          # add --kernel <address> / --app <address> when the operator named servers
```

`handoff.py` writes the connection instructions from this server's real values: the name to connect
to, the port, the certificate's fingerprint, the command that copies `db-admin.txt` and `db-ca.pem`,
and the commands to run on the kernel server and on each application server. **Give its output to the
operator in full, as it is.** Do not summarise it or retype its commands; it contains no secret. A
`FAIL` from it names what is missing (an address not admitted: Phase 6; a name the certificate lacks:
Phase 2).

Then say:

- the copy (one `scp` line, three files) is theirs to run, in their own terminal; you never see the
  password file;
- on the application server the next step is the one prompt printed in the instructions
  (`maluos-appserver-setup`); it needs nothing else from them but a yes;
- the same text is kept in `/root/db-export/CONNECT.md`;
- the other server's own check (`maluctl office-setup database --check`) is the one that proves its
  address is admitted and the name resolves there; when it fails, they come back here
  (`/dbserver-connect`);
- when every server has provisioned: `sudo rm -r /root/db-export`.

`references/handoff.md` says what each server does with the files and what appears on this server
afterwards.

Then the summary:

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/preflight.py --report
```

Give it to the operator as it is. After it, the notes you held back, each in one line: backups are not
set up; an address that came from DHCP should be reserved on the router (say which address).

## Phase 6: later

- **Another server**: `/dbserver-connect` (admit its address, then its instructions). Removing one:
  `configure.py --apply --remove-client <address>`, `provision.sh`.
- **Watching this server from the office** (after the office exists): the operator mints a join code
  on the kernel server (Settings → Desks, "A server node") and runs here, in their own terminal,
  `sudo maluctl estate join https://app.<domain> --code <CODE> --kind server --bare`. The code is
  shown once; do not ask for it in the conversation.
- **State at any time**: `/dbserver-check`, or `preflight.py --report` and `verify.py` without Claude.
