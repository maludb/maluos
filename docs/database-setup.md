# The database server set up by Claude Code (maluos-database-setup, 2026-12-02)

> **Since 0.2.0 (2026-12-09) the plugin is vendored.** Its source of truth is
> [maludb/maluos-dbserver-setup](https://github.com/maludb/maluos-dbserver-setup); the package carries a copy
> (`packages/maluos-database-setup/plugin`, taken by `scripts/vendor-maluos-dbserver-setup.sh REF`, recorded
> in `plugin/VENDORED`) and is never edited here. What changed for a reader of this page:
>
> - The plugin is named `maluos-dbserver-setup` and lives under
>   `/usr/share/maluos/claude-plugins/maluos-dbserver-setup`; its skills are `/dbserver-setup`,
>   `/dbserver-check` and `/dbserver-connect`. The package, `maluctl database-setup` and the launcher
>   `maluos-database-setup` keep their names.
> - One confirmation instead of an interview.
> - No superuser but `postgres` on a database server: `configure` writes `operators: []` and `provision`
>   drops the logins first boot up to 0.1.24 made for the server's Linux accounts (the cause of
>   `must be able to SET ROLE "maluos"` on an office's first provisioning). First boot 0.1.25 no longer
>   makes them.
> - `maluctl database-setup roles` and `maluctl database-setup connect` are new; the export also writes
>   `db-server.json`, which `maluos-appserver-setup` reads on the other server.
> - `tests/database-setup-local-test.sh` runs the vendored test (41 checks) against this tree's first boot.
>
> The rest of this page describes 0.1.0 and is kept for its decisions.

`maluos-office-setup` configures an office (the kernel server). On a database server it stops: "a
database server runs no kernel and this skill has nothing to configure on it". Until now that side was
three commands from the handbook (edit `firstboot.yaml`, `maluctl provision --force`, `maluctl db
export`). This package is the same idea for the machine that holds the data.

```bash
sudo apt install maluos-database-setup     # after the ISO install, on the machine that will be the database server
maluctl database-setup                     # installs Claude Code for the operator, then /database-setup
```

## What it is

- A Claude Code plugin under `/usr/share/maluos/claude-plugins/maluos-database-setup`, kept in this
  repository (`packages/maluos-database-setup/plugin`; no repository of its own).
- Skills `/database-setup` (the interview and the six phases) and `/database-check` (read-only).
- Five scripts, the whole privileged surface, behind a sudoers rule for exactly them:
  `preflight.py`, `configure.py`, `provision.sh`, `verify.py`, `export.sh`.
- `maluctl database-setup` (`status`, `check`, `configure`, `provision`, `verify`, `export`): every step
  without Claude, for a server that cannot reach claude.ai.
- Depends on `postgresql-18`, `postgresql-18-maludb-core`, `postgresql-18-pgvector` and
  `maluos-firstboot` (>= 0.1.22), and not on the kernel. It does not depend on `maluos-office-setup`
  and ships no file that package ships (no marketplace file: the launcher uses `--plugin-dir`).

It adds no provisioning logic. What happens to PostgreSQL is first boot's `role: database-server`
(docs/phase14-database-server.md): the admin role, the template with the engine, TLS, `pg_hba`, the
listen address. The plugin writes the two keys `role` and `database_server`, runs first boot, proves
the result and hands over `maluctl db export`'s files.

## Decisions

1. **An ordinary server is refused until its cluster starts again.** A server installed without the
   role has first boot's tenant and the vault's and gateway's stores in `maludb`. An office arriving
   later would adopt them (the vault's store under another host's master key). `configure.py` refuses,
   and offers a reinstall with the installer's "This server is the database server", or
   `--reset-cluster --confirm HOSTNAME`: the office services disabled, the cluster dropped and made
   again. The operator types the host's name.
2. **An office is always refused.** Nothing here moves data (phase 14, difference 5, still open).
3. **A new name needs a new certificate, said out loud.** First boot keeps a certificate it finds, so
   `configure.py` refuses a name the certificate lacks unless `--new-certificate`, which sets the old
   pair aside. Servers that already connect pinned the old one.
4. **`provision.sh` reloads PostgreSQL at the end.** First boot restarts it only when its configuration
   files changed; a certificate replaced at the same path was still the old one in memory. Found by the
   local test.
5. **`verify.py` ends with an office's own path**: the admin role over TLS with the certificate verified
   (through loopback, which the certificate carries), a database from `maludb_template` with the engine
   and a vector operation (the memory system's case), a plain database and a role (the kernel's), all
   removed. What it cannot see, a client's address being admitted, is the office plugin's
   `database-server.py --check` on that client.
6. **Clients are addresses.** `pg_hba` admits by address; a name is refused, and so is `0.0.0.0/0`.

## Proven

`tests/database-setup-local-test.sh`, 28 checks on a scratch cluster with the real first-boot code:
the refusals, the file written beside keys it does not own, provisioning, the verification, the
export, a client added and removed, a certificate made again, an ordinary server's cluster started
again, an office refused, no password in any output. The package builds; lintian reports only the
missing manual page; `claude plugin validate` passes.

## Not proven, not done

- **The interview on a real database server.** The scripts are tested; `/database-setup` itself has not
  been run by an operator on an installed machine. That is the next step.
- **Not on the image or the ISO's pool.** It comes from the apt repository, or as the `.deb` copied to
  the server (`sudo apt install ./maluos-database-setup_0.1.0_all.deb`; its dependencies are on every
  server image).
- **No boot-test section** in `tests/qcow2-boot-test.sh`.
- Backups, replication, tuning and major upgrades of the cluster; the firewall; the network's
  configuration. The skill says so.
- The handbook's `15-separate-servers.md` still gives step 1 by hand.
