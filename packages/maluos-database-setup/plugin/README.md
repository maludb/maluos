# maluos-dbserver-setup

Instructions and Claude Code skills that turn a freshly installed MaluOS server into the **database
server** of an office: PostgreSQL 18 with the MaluDB engine, on its own machine, ready for MaluOS
application servers running the MaluDB Business OS kernel to connect over TLS.

> **Status: built, not yet run on a real machine.** The scripts pass their test on a scratch
> PostgreSQL cluster (41 checks, `tests/local-test.sh`). The four steps below have not yet been run
> end to end on a server installed from the ISO, and `bootstrap.sh` has not been run at all; that run
> is the next milestone (`docs/plan.md`). Expect rough edges until then.

## The four steps

1. **Install the server from the MaluOS server ISO.**
2. **Install Claude Code and sign in**, as the operator account, not root:

   ```bash
   curl -fsSL https://claude.ai/install.sh | bash
   claude            # then /login
   ```

3. **Give Claude one prompt:**

   ```
   Set up this machine as a MaluOS database server. Clone
   https://github.com/maludb/maluos-dbserver-setup and follow its SETUP.md.
   ```

   Claude looks at the machine and works out the answers itself: the name (the host's own), who may
   connect (the network the server is on), a certificate made on the spot. It tells you once what it
   is about to do and asks "Shall I go ahead?". After your yes it configures, provisions and verifies
   PostgreSQL without further questions. If `sudo` asks for a password on your server, there is one
   command to run yourself first (`~/maluos-dbserver-setup/bootstrap.sh`); Claude cannot type a password.

4. **Receive the connection instructions**: the exact steps, with this server's name, port and files
   filled in, to run on each MaluOS application server so it keeps its data here. The password never
   appears in the conversation; you copy three files yourself with the one command it gives you, and
   on the application server `maluos-appserver-setup` does the rest.

## What it sets up

- PostgreSQL 18 with the MaluDB engine (`maludb_core`) and pgvector, and a template database that
  carries both.
- An admin role for the other servers (`maluos_admin`) that can create their roles and databases and
  is never a superuser.
- TLS with a certificate that carries this server's name; the other servers verify it.
- `pg_hba` admitting exactly the addresses you name, with `scram-sha-256`.
- No PostgreSQL superuser but `postgres`: the logins first boot makes for the server's Linux accounts are
  removed, because one named like another server's tenant (`maluos` by default) blocks that server.

## What it does not do

Backups, replication, tuning, PostgreSQL major upgrades, the firewall, the network's configuration,
and moving the data of an office that already has some.

## What is in here

| | |
|---|---|
| `SETUP.md` | the runbook the prompt points Claude at |
| `bootstrap.sh` | your one privileged step: the scripts installed root-owned, the sudoers rule, the launcher (`--remove` undoes it) |
| `skills/` | `/dbserver-setup` (the interview), `/dbserver-check` (read-only state), `/dbserver-connect` (one more server) |
| `scripts/` | `preflight.py`, `configure.py`, `provision.sh`, `verify.py`, `export.sh`, `handoff.py`: every step, usable without Claude (`--help`) |
| `tests/local-test.sh` | the whole path on a throwaway cluster |

Later sessions: `maluos-dbserver-setup` starts Claude Code with the skills loaded. The same setup also
ships as the apt package `maluos-database-setup` (`maluctl database-setup`); both doors stay.

## Related

- [maludb/maluos](https://github.com/maludb/maluos): the distribution. `docs/phase14-database-server.md`
  is the design this implements; `docs/database-setup.md` is the packaged form (`maluos-database-setup`).
- [maludb/maluos-appserver-setup](https://github.com/maludb/maluos-appserver-setup): the other end. On the
  application server, one prompt takes the three files step 4 copies there and connects it.
- `maluos-office-setup`: the kernel server's domain, administrator and applications.

MIT licence.
