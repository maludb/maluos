# What the other servers do with the two files

`handoff.py` prints the steps for each server; this is the background to them.

`export.sh` (which runs `maluctl db export`) writes into a root-only directory:

| File | What | Secret |
|---|---|---|
| `db-admin.txt` | the password of the admin role (`maluos_admin`) | yes; mode 600 |
| `db-ca.pem` | this server's certificate; the office verifies the connection against it | no |
| `database-server.yaml` | the `database_server` block for the office's configuration, with this server's name and port | no |
| `listener-token.txt` | the bearer token of the engine's listener, when it runs here | yes |
| `CONNECT.md` | `handoff.py --write`: the instructions for the other servers | no |

## On the kernel server

Installed from the same server ISO. As the operator there:

```bash
maluos-office-setup          # at "where the data lives": the database server, its name, the two files
```

or without the interview:

```bash
sudo maluctl office-setup database --check --host <name> --credential /root/db-admin.txt --ca /root/db-ca.pem
sudo maluctl office-setup database --apply --host <name> --credential /root/db-admin.txt --ca /root/db-ca.pem
sudo maluctl provision --force
```

`--check` connects as the admin role over TLS with the certificate verified and names the side to fix
when it cannot:

| It says | Fix, on the database server |
|---|---|
| the name is not in the certificate | `configure.py --apply --names … --new-certificate`, `provision.sh`, `export.sh` and `handoff.py` again |
| this server's address is not admitted | `configure.py --apply --add-client <that server's address>`, `provision.sh` |
| the password is wrong | the file is stale: `export.sh` again and copy it again |
| nothing listens / timeout | `verify.py` here (the listen address, the firewall), then the network between the two |

## What appears here afterwards

Provisioning on the kernel server creates, on this cluster, through the admin role:

- in `maludb`: the office's tenant and its principals, the vault's and the gateway's stores;
- `maludb_os`, the kernel's database, and the memory system's databases made from `maludb_template`;
- a role per service, each with its own password kept on the kernel server;
- one database per application installed there.

An application server gets names of its own (`maludb_<host>`, `maluos-vault-<host>`, …).
`preflight.py --human` lists them under `databases:` and `in use:`.

**One database server serves one kernel server.** A second kernel on the same database server would
claim the same names. Application servers of that kernel are fine.

## What stays on this server's operator

- **Backups.** Nothing in MaluOS backs this cluster up yet. `pg_dump`/`pg_basebackup` or the
  company's backup tool, as for any PostgreSQL 18.
- **The address and the name** staying what the other servers were given.
- **The certificate's expiry** (ten years when self-signed; the company's own as issued). Once this
  server is a node of the estate, the office's Linux administrator agent warns before it expires.
- **PostgreSQL major upgrades**: not automated.
