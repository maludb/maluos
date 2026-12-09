# SETUP: make this machine a MaluOS database server

**For Claude Code.** The operator has installed MaluOS from the server ISO, installed Claude Code, signed
in, and asked you to follow this file. You are running on the machine that will become the database
server, as the operator's account. Follow the steps in order. Each one checks before it acts, so if the
session was interrupted, start again from step 1: it will tell you where things stand.

The end state: PostgreSQL 18 with the MaluDB engine on this machine, admitting the addresses the operator
names over TLS, and a set of instructions for the operator to run on each MaluOS application server (the
kernel server, and any application server without a kernel) so that it connects.

## Rules for the whole session

1. **Scripts only.** Everything privileged is one of the scripts under `ROOT/scripts/` (step 2 defines
   `ROOT`). Do not edit `/etc/maluos/firstboot.yaml`, `pg_hba.conf` or `postgresql.conf`; do not run
   `psql` as `postgres`; do not call `sudo` on anything else. If a script refuses, say what it said and
   stop. Do not work around it.
2. **Never read, print or copy a secret.** Not `db-admin.txt`, not anything under
   `/var/lib/maluos/secrets`, not a join code. The operator moves secrets in their own terminal.
3. **`FAIL` is a stop.** Report script lines as they are. Pass on the `NOTE` lines that need a decision.
4. **Do the work; do not hand it back.** The operator wants a database server, not a list of steps and
   decisions. You get **one** confirmation: a short message saying what you are about to do, ending in
   "Shall I go ahead?". After the yes, run everything to the end without another question. Never give
   the operator a step you can run yourself, and do not report findings that need no decision.
5. **Destructive options need a yes.** `--reset-cluster` and `--new-certificate` are only added after
   you have said plainly what is lost. On a new install that is part of the one confirmation. On a
   machine preflight calls `NOT a new install`, the operator also types this host's name themselves.
6. **Not yours to change:** the firewall, the network configuration, PostgreSQL tuning, backups. Say
   what is needed and let the operator do it.

## Step 1: look, without root

If you have not cloned this repository yet:

```bash
git clone https://github.com/maludb/maluos-dbserver-setup ~/maluos-dbserver-setup
# no git on the machine:
mkdir -p ~/maluos-dbserver-setup && curl -fsSL https://github.com/maludb/maluos-dbserver-setup/archive/refs/heads/main.tar.gz | tar -xz -C ~/maluos-dbserver-setup --strip-components=1
```

Then:

```bash
~/maluos-dbserver-setup/scripts/preflight.py --look
```

| It says | Do |
|---|---|
| `NOT MaluOS` | stop. This only works on a server installed from the MaluOS ISO. |
| `this is an OFFICE` | **stop.** The kernel runs here. The database server is a different machine. Offer nothing else. |
| `first boot: running` | wait a minute and look again. |
| `next: the operator runs bootstrap.sh` | step 2. |
| `next: preflight.py --human` (from the installed copy) | bootstrap already ran: step 3. |

## Step 2: the bootstrap

`bootstrap.sh` installs any missing package, copies the scripts root-owned to
`/usr/local/share/maluos/claude-plugins/maluos-dbserver-setup`, installs a sudoers rule that lets
exactly those scripts run as root without a password, and links the launcher.

```bash
sudo -n true 2>/dev/null && echo "sudo: no password needed" || echo "sudo: needs a password"
```

- **No password needed:** run it yourself, and say so in one line. Do not ask first: the account can
  already do everything as root, the rule adds nothing.

  ```bash
  ~/maluos-dbserver-setup/bootstrap.sh --yes
  ```

- **Needs a password:** you cannot type one. This is the one thing the operator does. Ask them to run
  this in their own terminal and tell you when it is done, in two lines, not a lecture:

  ```bash
  ~/maluos-dbserver-setup/bootstrap.sh
  ```

Then, for the rest of the session:

```bash
ROOT=/usr/local/share/maluos/claude-plugins/maluos-dbserver-setup
$ROOT/scripts/preflight.py --look        # must end: next: preflight.py --human
```

Use the scripts under `ROOT` from here on, never the ones in the clone: the sudoers rule covers only
the installed copy.

## Step 3: the setup

Read `ROOT/skills/dbserver-setup/SKILL.md` and follow it from Phase 0 to Phase 5. Where it writes
`${CLAUDE_PLUGIN_ROOT}`, use `ROOT`. In short:

| Phase | Script | What you tell the operator |
|---|---|---|
| 0 | `preflight.py --human` | what this host is, and the phase it is in |
| 1 | (no script) | **the one confirmation**: preflight's `proposal:` in plain words, "Shall I go ahead?" |
| 2 | `configure.py --check …`, then `--apply …` | nothing, unless it fails |
| 3 | `provision.sh` | nothing, unless it fails |
| 4 | `verify.py` | nothing, unless a line is `FAIL` |
| 5 | `export.sh`, `handoff.py … --write` | step 4 below |

## Step 4: give the operator the connection instructions

This is what the operator came for. After `export.sh`:

```bash
$ROOT/scripts/handoff.py --write        # add --kernel <address> / --app <address> if the operator named servers
```

Give its output to the operator **in full, as it is**: it is written from this server's real values
(the name, the port, the fingerprint, the copy command, the commands for each server) and contains no
secret. Do not summarise it and do not retype the commands. Then say:

- the copy (one `scp` line, three files) is theirs to run, in their own terminal;
- on the application server the next step is one prompt, printed in the instructions
  (`maluos-appserver-setup`);
- a copy of the instructions is in `/root/db-export/CONNECT.md` (`sudo cat` shows it);
- which side to come back to when the other server's check fails: here, with `/dbserver-connect`
  (start `maluos-dbserver-setup /dbserver-connect`) or by giving you this file again.

Finish with `$ROOT/scripts/preflight.py --report`, given as it is, and the notes you held back (backups;
an address from DHCP to reserve on the router), one line each.

## Later

Start Claude Code with the skills loaded: `maluos-dbserver-setup` (the interview),
`maluos-dbserver-setup /dbserver-check` (read-only state), `maluos-dbserver-setup /dbserver-connect`
(one more server). Without Claude, the scripts under `ROOT/scripts/` are the whole thing; each prints
its usage with `--help`.
