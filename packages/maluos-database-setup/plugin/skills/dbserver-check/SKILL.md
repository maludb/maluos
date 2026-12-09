---
name: dbserver-check
description: Report the state of this MaluOS database server without changing anything - the role, PostgreSQL and the MaluDB engine, who is admitted, the certificate, which servers keep data here, and whether an office could connect. Use when the operator asks "is the database server ready", "check the database server", "who can connect", "when does the certificate expire".
---

# Database server check

Read-only. Run both and report what they say; change nothing.

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/preflight.py --report
${CLAUDE_PLUGIN_ROOT}/scripts/verify.py
```

- Give the report's table as it is, then every `FAIL` line of the verification with what
  `skills/dbserver-setup/references/troubleshooting.md` says about it.
- `verify.py` creates and removes two scratch databases and a role named `maluos_setup_check_*`. That
  is its proof and the only thing it writes; say so if the operator asks what it did.
- If preflight says this host is an `office` or an ordinary `server`, say that and point at
  `/dbserver-setup`; do not run the verification's conclusions past that.
- Never print the contents of `db-admin.txt` or of anything under `/var/lib/maluos/secrets`.
