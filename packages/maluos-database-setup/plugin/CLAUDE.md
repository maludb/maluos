# maluos-dbserver-setup

This repository sets up a MaluOS database server. Two different situations bring a session here.

## You were asked to set up a database server on this machine

Follow `SETUP.md` from step 1. Its rules hold for the whole session: scripts only, no secrets read or
printed, `FAIL` is a stop, the destructive options need the operator's own words.

## You are developing this repository

- **One exception to "no provisioning logic"**: `roles.py` drops the superuser logins first boot makes
  for the host's Linux accounts (see its header and `docs/plan.md`). It goes when `maluos-firstboot`
  stops making them.
- **No provisioning logic here.** What happens to PostgreSQL is first boot's `role: database-server`
  in `maludb/maluos` (`packages/maluos-firstboot`, `docs/phase14-database-server.md`). The scripts
  write two keys of `firstboot.yaml`, run first boot, prove the result and render the hand-off.
- **The scripts are the privileged surface**, run as root through a sudoers rule on the installed
  copy. Keep them small, argument-checked, and silent about secrets. A script never takes a password
  on its command line and never prints one; `tests/local-test.sh` greps every output for it.
- **This repository is the source of truth** for the plugin. `packages/maluos-database-setup` in
  `maludb/maluos` vendors from a tag here (the apt package and `maluctl database-setup` keep those
  names). The line `# written by maluos-database-setup` in an existing `firstboot.yaml` is the
  package 0.1.0's marker and is still recognised.
- **The same text is read two ways**: `SETUP.md` has a session read `skills/*/SKILL.md` as documents
  (no plugin loaded), and the launcher loads the tree as a plugin. Skills therefore write
  `${CLAUDE_PLUGIN_ROOT}/scripts/…`, and `SETUP.md` says what to use for it.
- **Test:** `tests/local-test.sh` on a host with PostgreSQL 18, `maludb_core` and passwordless sudo.
  It needs first boot's code: a checkout of `maludb/maluos` (`MALUOS_SRC`, default `~/maluos`) or the
  installed `maluos-firstboot`. It creates and drops a scratch cluster `18/maluosdbs` and touches no
  other.
- Plan and decisions: `docs/plan.md`.
