# Plan: maluos-dbserver-setup

Written 2026-12-09. Milestones 1 to 3 were built the same day except CI ("Milestones"); the owner's
answers to the four open questions are recorded at the end.

## The goal

An operator with a MaluOS server ISO and a Claude subscription gets a working database server in four
steps, with no handbook open:

1. Install the server from the ISO.
2. Install Claude Code and authenticate.
3. Run one prompt that points at this repository.
4. Receive, from Claude, the steps to run on each MaluOS application server (the kernel server and any
   application server without a kernel) so that it connects to this database.

The database server is PostgreSQL 18 with the MaluDB engine and nothing else of an office: no kernel,
no applications, no vault, no gateway.

## What exists already

This is not a green field. The MaluOS repository (`maludb/maluos`) has, built and released in
26.04.20261203:

| Piece | Where | What it gives this repository |
|---|---|---|
| First boot's `role: database-server` | `maluos-firstboot` (>= 0.1.22), `docs/phase14-database-server.md` | every change to PostgreSQL: the admin role `maluos_admin` (CREATEROLE, CREATEDB, BYPASSRLS, never SUPERUSER), `maludb_template` with the engine and pgvector, TLS, the marked `pg_hba` block, the listen address |
| `maluctl db status / psql / export` | `maluos-firstboot` | the export: `db-admin.txt`, `db-ca.pem`, `database-server.yaml`, the listener's token |
| The plugin `maluos-database-setup` 0.1.0 | `packages/maluos-database-setup/plugin` in `maludb/maluos`, `docs/database-setup.md` | skills `/database-setup` and `/database-check`; five scripts (`preflight.py`, `configure.py`, `provision.sh`, `verify.py`, `export.sh`); 28 checks on a scratch cluster. Reached through `apt install maluos-database-setup`; "no repository of its own" |
| `maluos-office-setup` | its own repository, vendored into `maludb/maluos` | the consuming side: `maluctl office-setup database --check / --apply` on the kernel server; and the precedent for a plugin with its own repository, a `bootstrap.sh` and a `VENDORED` file |
| Application servers | `docs/phase14-application-servers.md`, slices 3a and 3b | `role: application-server`, names of its own on the database server (`platform_suffix`), the operator's steps |

So the PostgreSQL logic stays where it is, in first boot. This repository is the layer above it: the
runbook a prompt can point at, the interview, the proof, and the hand-off.

What is new compared with the packaged plugin:

- **The entry point.** The package starts from `apt install` and a launcher that loads the plugin.
  Here the operator installs Claude Code themselves and starts from a prompt and a URL, in a session
  where no plugin is loaded.
- **Step 4.** The package ends by naming two files and `maluos-office-setup`. Here the end is a
  complete set of instructions per connecting server, filled in with this server's values, covering
  both kinds of application server.
- **A public home.** The instructions can be read, reviewed and linked without the distribution's
  repository.

## Decisions

1. **The repository lives at `maludb/maluos-dbserver-setup`.** The request named
   `github.com/maluos/…`; that account belongs to someone else (an unrelated personal account created
   2025-02). `maludb` is where `maluos` and every sibling repository are. If a `maluos` organisation is
   wanted, it needs another name, and the repository can be transferred.

2. **A runbook first, a plugin second.** A Claude Code session that clones a repository does not
   gain its skills until it is restarted. So the prompt points at `SETUP.md`, a plain document Claude
   reads and follows in the session it is already in; `SETUP.md` in turn tells it to read the skill
   files as documents. The same tree is also a valid plugin (`.claude-plugin/plugin.json`, `skills/`),
   so later sessions (`claude --plugin-dir …`, or the launcher) get `/dbserver-setup`,
   `/dbserver-check` and `/dbserver-connect` as real skills. One set of text, two ways in.

3. **Scripts are the whole privileged surface, installed root-owned.** Claude Code's shell cannot
   answer a sudo prompt. `bootstrap.sh`, which the operator runs once **in their own terminal**, copies
   the scripts to `/usr/local/share/maluos/claude-plugins/maluos-dbserver-setup` (root-owned), shows
   and installs a sudoers rule for exactly those files, and links the launcher. The rule never points
   into the clone in the operator's home: a NOPASSWD rule on files the session can edit would be root
   for anything that can write there. Claude never edits `firstboot.yaml`, `pg_hba.conf` or
   `postgresql.conf` itself and never runs `psql` as `postgres`.

4. **No provisioning logic here.** `configure.py` writes the two keys `role` and `database_server`;
   `provision.sh` runs first boot; the rest proves and reports. A fix to what happens to PostgreSQL is
   a fix to `maluos-firstboot`.

5. **Secrets never enter the conversation.** The admin password and the listener's token stay in
   root-only files. Claude does not read, print or copy them; the operator moves them with `scp` in
   their own terminal, from lines the hand-off prints. The generated instructions contain names,
   ports, paths and commands, and no secret.

6. **Clients are addresses, and the list is closed.** `pg_hba` admits by address; a name is refused,
   and so is `0.0.0.0/0`. Adding an application server later is a first-class path
   (`/dbserver-connect`), not a re-run of the setup.

7. **Refusals carried over from the package.** An office (the kernel runs here) is always refused. An
   ordinary server is refused until its cluster is started again, with the operator typing the host's
   name, or reinstalled with the installer's "This server is the database server". A new name needs a
   new certificate, said out loud.

8. **One database server serves one kernel server**, and that kernel's application servers. The
   hand-off says so.

9. **This repository is the plugin's source of truth** (the owner, 2026-12-09). It is seeded from `packages/maluos-database-setup/plugin` at `maludb/maluos`
   c0b7005; afterwards the package vendors from a tag here, with a `VENDORED` file and a vendor
   script, as `maluos-office-setup` does. Two diverging copies of the same scripts is the outcome to
   avoid.

## The operator's path, step by step

### 1. The ISO

The server ISO, installed as usual. If the installer's First boot screen is used, "This server is the
database server" gives the cleanest start (`role: database-server` from the first boot). An install
without it also works when the machine holds nothing yet (decision 7).

### 2. Claude Code

As the operator account, over SSH, ideally in tmux:

```bash
curl -fsSL https://claude.ai/install.sh | bash
claude        # /login, in a browser on another machine
```

### 3. The prompt

```
Set up this machine as a MaluOS database server. Clone
https://github.com/maludb/maluos-dbserver-setup and follow its SETUP.md.
```

What `SETUP.md` has Claude do:

| Phase | What | How |
|---|---|---|
| 0 | Fetch and look | clone to `~/maluos-dbserver-setup` (a tarball through `curl` when `git` is missing); run the unprivileged part of preflight: is this MaluOS, which release, are `postgresql-18`, the engine and `maluos-firstboot` >= 0.1.22 present, what does first boot say this host is (`fresh`, `server`, `database`, `office`) |
| 1 | Bootstrap | ask the operator to run `~/maluos-dbserver-setup/bootstrap.sh` in their own terminal; it shows the sudoers rule before installing it. Missing packages are installed here from apt.maluos.com. Claude waits, then confirms `sudo -n` reaches the scripts |
| 2 | Interview | one question at a time, with what preflight found as the default: the name the other servers use for this one (not `.internal`); this server's address (a warning when it comes from DHCP); the address of the kernel server and of each application server; the certificate (self-signed here, or the company's) |
| 3 | Configure | `configure.py --check`, the block shown to the operator, then `--apply` |
| 4 | Provision | `provision.sh` (first boot's `role: database-server`; about a minute; one PostgreSQL restart) |
| 5 | Verify | `verify.py`, every line PASS, ending with the path an office takes: the admin role over TLS with the certificate verified, a database from `maludb_template` with a vector operation, a plain database and a role, all removed |
| 6 | Hand over | step 4 below |

Every phase checks before it acts, so a session that died is resumed by giving the same prompt again.

### 4. The connection instructions

`export.sh` writes the files; a new `handoff.py` renders the instructions from the server's real
state. Claude gives them in its answer and leaves a copy in `/root/db-export/CONNECT.md` (no secret in
it). For each server named in the interview, by kind:

**The kernel server** (the application server that runs the Business OS kernel):

```bash
# on the kernel server, in your own terminal: fetch the two files
scp OPERATOR@DB-NAME:/root/db-export/{db-admin.txt,db-ca.pem} /root/      # exact line printed by the hand-off

# check, then apply, then provision
sudo maluctl office-setup database --check --host DB-NAME --credential /root/db-admin.txt --ca /root/db-ca.pem
sudo maluctl office-setup database --apply --host DB-NAME --credential /root/db-admin.txt --ca /root/db-ca.pem
sudo maluctl provision --force
sudo maluctl db status          # where the data is, reached as maluos_admin
```

or the interview there (`maluos-office-setup`, "where the data lives").

**An application server without a kernel** (`role: application-server`): the same two files, the
`database_server` block for its plan or `firstboot.yaml`, and the reminder that the kernel server must
admit it and mint its join code first (`docs/phase14-application-servers.md`, the operator's steps).

Both get: the name to resolve (LAN DNS or an `/etc/hosts` line, given ready to paste), the port, a
table of what each failure of `--check` means and which side fixes it, what will appear on the database
server afterwards (databases, roles), and the clean-up (`sudo rm -r /root/db-export` once every server
has provisioned). Then what stays with the operator: backups, the address and the name not changing,
the certificate's expiry.

`/dbserver-connect` repeats this later for one more server: `configure.py --apply --add-client`,
`provision.sh`, `verify.py`, and that server's instructions.

## Repository layout

```
README.md                    the four steps
SETUP.md                     the runbook the prompt points at (phases 0 to 6)
CLAUDE.md                    the rules for any session in this tree (secrets, scripts only, stop on FAIL)
bootstrap.sh                 the operator's one privileged step: root-owned copy, sudoers rule, launcher
.claude-plugin/plugin.json   the same tree as a plugin
skills/
  dbserver-setup/            SKILL.md; references/handoff.md, troubleshooting.md
  dbserver-check/            read-only state and verification
  dbserver-connect/          add or remove a client, and its connection instructions
scripts/
  preflight.py  configure.py  provision.sh  verify.py  export.sh  handoff.py  dbs_lib.py
sudoers/maluos-dbserver-setup
bin/maluos-dbserver-setup    launcher: claude --plugin-dir …
tests/                       the scratch-cluster test, static checks
docs/plan.md                 this file
```

## Milestones

| # | Milestone | Done when |
|---|---|---|
| 0 | The repository and this plan | **done** 2026-12-09 |
| 1 | **Seed.** The plugin's scripts, skills and references brought over from `maludb/maluos` c0b7005 and renamed; `SETUP.md`, `CLAUDE.md`, `bootstrap.sh`; the unprivileged half of preflight | **built** 2026-12-09. `claude plugin validate` passes. `bootstrap.sh` is written and **not run**: on the development host it would install `maluos-firstboot`, whose first boot is not wanted there. Its first run is milestone 4's |
| 2 | **The hand-off.** `handoff.py`, `CONNECT.md`, the two kinds of server, `/dbserver-connect` | **built** 2026-12-09: the test checks every value and greps `CONNECT.md` and every output for the password |
| 3 | **Tests.** The scratch-cluster test ported from `tests/database-setup-local-test.sh` (28 checks) plus the hand-off; shellcheck and a Python lint in GitHub Actions | **locally done** 2026-12-09: 37 checks pass on a scratch cluster with first boot's code from `maludb/maluos` ae6c5f4. shellcheck is not installed on the development host, and no CI workflow exists yet |
| 4 | **The real run.** A VM installed from the released server ISO; Claude Code installed by hand; the one prompt; then a second VM as the kernel server connected by following step 4's output and nothing else | both pass; what the run finds is fixed; the transcript's rough edges go back into `SETUP.md` |
| 5 | **Convergence.** `packages/maluos-database-setup` in `maludb/maluos` vendors from a tag here; the handbook's `15-separate-servers.md` points here; `v0.1.0` tagged | one copy of the scripts |

Milestone 4 is the one that matters: `docs/database-setup.md` records that the interview has never been
run by an operator on an installed machine. Under emulation on the development VM a two-machine run
is slow (an install is 10 to 20 minutes, a boot about 25), so it is better done on real hardware or the
owner's hypervisor.

## To verify while building

- Whether `git` is on the server image (it is in `seeds/apps.seed`, not `base.seed`); `SETUP.md` has
  the tarball path either way.
- That `sudo -n` rules installed mid-session are picked up without restarting Claude (they should be:
  sudo reads its rules on each call).
- That a release-26.04.20261203 server has `maluos-firstboot` >= 0.1.22 on the image (0.1.24 was
  released with it) and reaches apt.maluos.com for anything missing.
- An active `ufw` or nftables rule set blocking 5432: `verify.py` should report it. Changing the
  firewall stays out of scope.
- The engine's listener: the fixes in `maludb-core-26` 0.106.0-2 (`HOST` honoured, a token required
  off loopback) are not vendored into MaluOS yet; until they are, the hand-off should not advertise
  the listener to other servers.

## The owner's decisions (2026-12-09)

1. **Source of truth: this repository.** The package `maluos-database-setup` in `maludb/maluos`
   vendors from a tag here (milestone 5).
2. **Names: as planned.** The plugin `maluos-dbserver-setup` with `/dbserver-setup`, `/dbserver-check`
   and `/dbserver-connect`. The apt package and `maluctl database-setup` keep their names.
3. **Both doors stay**: this repository's prompt, and the package's `maluctl database-setup`.
4. **Under `maludb`.** No separate organisation.

## As built (2026-12-09)

- Seeded from `packages/maluos-database-setup/plugin` at `maludb/maluos` c0b7005 and renamed. The
  marker line the package 0.1.0 wrote into `firstboot.yaml` is still recognised.
- New: `SETUP.md`, `CLAUDE.md`, `bootstrap.sh`, `preflight.py --look` (what can be seen without
  root), `handoff.py`, the skill `/dbserver-connect`.
- The copy of the two files is a push from the database server
  (`sudo scp -p … OPERATOR@SERVER:`, then `sudo install` on the other side). The package's `export.sh`
  printed a pull as `root@` the database server, which assumes root may log in over SSH.
- `handoff.py` refuses an address that is not admitted, a name the certificate does not carry, and a
  directory without the export; with no address it prints a section per kind of server.
- The engine's listener is not mentioned in the hand-off (see "To verify while building").

Not checked by anything yet: `bootstrap.sh` on a real server; the application-server section of the
hand-off against a real application server (its commands are taken from `maluos-office-setup`'s
scripts and `docs/phase14-application-servers.md`); the interview itself.

## After the first run on an installed server (2026-12-09)

The owner ran the prompt on a server installed without the database-server role. Claude reported
four findings, offered a choice between a reinstall and a wipe, and opened an interview. The owner's
verdict: these are steps Claude should do without assistance; at most one message to confirm.

Changed the same day:

- **One confirmation, no interview.** `preflight.py` now carries a `proposal`: the name (the host's
  own), who is admitted (the network the server's address is on, or the /24 around it on a wider
  segment), a self-signed certificate, and the arguments for `configure.py`. The skill and `SETUP.md`
  have Claude put that to the operator once and then run every phase to the end.
- **A new install made as an ordinary server is covered by the same yes.** "New" is: first boot ran
  within 72 hours, the cluster holds nothing but first boot's own `maludb`, nobody is connected. Then
  the proposal carries `--reset-cluster --confirm <host>`. Otherwise the old rule holds: the operator
  types the host's name. The reinstall is no longer offered as a choice.
- **Bootstrap without the operator** when `sudo` needs no password (`bootstrap.sh --yes`).
- **Less noise.** The missing apt package `maluos-database-setup` is no longer listed; the DHCP and
  backup notes move to the final summary.
- The hand-off with no server named says which network is already admitted instead of asking for an
  address to admit.

Still the operator's: the DHCP reservation (a static address written here, inside a DHCP pool that
does not know about it, can be handed to another machine), and copying the two files to the other
servers.

## The sister repository (2026-12-09)

`maludb/maluos-appserver-setup` is the other end. For it, `handoff.py` now also writes
`db-server.json` (the name, address, port, admin role and the certificate's fingerprint; no secret)
beside the two files, the copy command sends all three, and the kernel server's section of the
instructions is that copy and one prompt; the commands by hand stay below it. The scripts now ask
sudo for the script itself (`sudo -n -l SCRIPT`) instead of `sudo -n true`, and keep environment
variables only when a test sets them: on a server where sudo needs a password, the scripts-only rule
permits neither `true` nor keeping the environment. 38 checks.

## Found on the first two-machine run (2026-12-09)

An application server's provisioning stopped at `CREATE SCHEMA "maluos" AUTHORIZATION "maluos"`:
`must be able to SET ROLE "maluos"`. First boot's `role: database-server` gives every Linux account of
the database server a superuser login (`operators: auto`); an ISO install's account is `maluos`, and
`maluos` is also the default tenant name that every other server creates here through the admin role.
The admin role is not a superuser and cannot use a superuser's role. With the defaults on both
machines the clash is certain. (`maludb/maluos`'s boot test had the same coincidence in one of its own
checks and did not meet it in provisioning, since its database server is a second cluster on a VM
whose tenant already existed.)

Fixed here, without a change to first boot:

- `configure.py` writes `operators: []` beside `role` and `database_server`, so first boot makes no
  such login. `sudo maluctl db psql` is the operator's way in and runs as `postgres`.
- `roles.py --check | --fix`: superuser roles named like a Linux account of the host are dropped
  (`provision.sh` runs `--fix` after first boot; a role that owns something is reported, not forced).
- `verify.py` fails while such a login exists.
- `export.sh` writes `db-server.json` itself (it was only written by `handoff.py`).

On the other side `maluos-appserver-setup`'s `connect.py --check` now looks for a role named like its
tenant that the admin role may not use, and fails before anything is written.

**In `maluos-firstboot`** (the owner's decision, 2026-12-09; version 0.1.25, `maludb/maluos` branch
`firstboot-dbserver-operators`, not released yet): on `role: database-server`, `operators: auto` makes
no operator logins (a list of names still does), and `ensure_tenant()` refuses a role the admin role
may not use, with the reason. First boot does not drop a login an earlier version made, so `roles.py`
and the `operators: []` this repository writes stay: they are what repairs a server set up before
0.1.25, and they are harmless after it.

41 checks.

## Out of scope

Backups, a standby and failover; tuning; PostgreSQL major upgrades and `ALTER EXTENSION … UPDATE`
(`maluctl db upgrade` does not exist yet); the firewall and the network's configuration; a PostgreSQL
that is not a MaluOS server; moving an existing office's data to a database server.
