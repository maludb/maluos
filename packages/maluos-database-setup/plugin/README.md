# maluos-database-setup

A Claude Code plugin that makes a freshly installed MaluOS server the **database server** of an office:
PostgreSQL 18 with the MaluDB engine, on its own machine, for the Business OS kernel and the memory
system that run on other servers.

```bash
sudo apt install maluos-database-setup
maluctl database-setup            # installs Claude Code for you if needed, then runs /database-setup
```

| Skill | Does |
|---|---|
| `/database-setup` | the interview: the server's name on the LAN, who may connect, the certificate; then configure, provision, verify, and the two files for the office's operator |
| `/database-check` | the state and the verification; changes nothing |

Without Claude: `maluctl database-setup configure --apply --clients … --names …`, `provision`, `verify`,
`export` (`maluctl database-setup --help`).

| Script | Does |
|---|---|
| `scripts/preflight.py` | the state as JSON, readable (`--human`) or as the completion report (`--report`) |
| `scripts/configure.py` | `--show`, `--check`, `--apply`: `role: database-server` and the `database_server` block of `/etc/maluos/firstboot.yaml` |
| `scripts/provision.sh` | `maluctl provision --force` with its log kept, then `maluctl db status` |
| `scripts/verify.py` | one PASS/FAIL line per check, ending with the path an office takes |
| `scripts/export.sh` | `maluctl db export` into a root-only directory, and how to hand the files over |

The scripts are the whole privileged surface: the package's sudoers rule lets members of `sudo` run
exactly them as root without a password. What they do to PostgreSQL is first boot's own code
(`maluos-firstboot`, `role: database-server`); the plugin writes the configuration, runs it and proves
the result. The kernel server's side is the plugin `maluos-office-setup`.

Design: `docs/database-setup.md` in the MaluOS repository.
