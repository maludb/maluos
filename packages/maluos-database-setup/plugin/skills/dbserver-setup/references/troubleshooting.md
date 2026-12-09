# Troubleshooting a database server

Run `preflight.py --human` first; most answers are in its `phase:` and `next:` lines.

| Symptom | Cause | Fix |
|---|---|---|
| `provision.sh`: "does not say role: database-server" | nothing was applied yet | `configure.py --apply …` |
| `provision.sh`: "maluos-firstboot is still running" | the first boot after install has not finished | wait; `systemctl show -p SubState --value maluos-firstboot` says `exited` when done |
| provisioning stops at `CREATE EXTENSION` | the engine's package is missing or older than PostgreSQL's | `dpkg -l postgresql-18-maludb-core postgresql-18-pgvector`; `sudo apt install --reinstall postgresql-18-maludb-core` |
| `verify.py`: the template lacks the engine | provisioning did not finish | `provision.sh` again and read its log in `/var/log/maluos-dbserver-setup/` |
| `verify.py`: port does not answer on an address | PostgreSQL listens on loopback, or on one address only | `configure.py --show`; `--apply --listen 0.0.0.0`; `provision.sh` |
| `verify.py`: the firewall has no rule | `ufw` is active | the operator runs `sudo ufw allow from <client> to any port 5432 proto tcp` for each client; not this plugin's to open |
| `verify.py`: the certificate lacks a name | the name was added after the certificate was made | `configure.py --apply --names … --new-certificate`, `provision.sh`, then `export.sh` and the new `db-ca.pem` to every server |
| `verify.py`: the admin role cannot log in | `pg_hba.conf` was edited by hand, or the password file was replaced | `provision.sh` restores both (the role's password is set from the root-only file on every run) |
| `verify.py`: could not remove the check's own object | a session is still open on a scratch database | run `verify.py` again; it removes leftovers named `maluos_setup_check_*` only of its own run, so drop older ones with `sudo maluctl db psql -c 'DROP DATABASE …'` |
| the office's check: address not admitted | the office's address is not in `clients`, or it reaches this server through NAT with another source address | `configure.py --apply --add-client <the address PostgreSQL sees>`; the server's log names it: `sudo journalctl -u postgresql@18-main -n 20` |
| the office's check: certificate verify failed, name mismatch | the office uses a name the certificate does not carry | use the name `export.sh` printed, or add the other name (`--names`, `--new-certificate`) |
| another server's provisioning: `must be able to SET ROLE "maluos"` | this server has a superuser login named like that server's tenant (first boot made it for the Linux account) | `provision.sh` here removes it (`roles.py --fix`); `verify.py` then says "no superuser but postgres". Then provisioning again on the other server |
| `configure.py`: "first boot already made this an ordinary server" | the machine was installed without the role | see "An ordinary server" in the skill |
| `this host is: office` | the kernel was provisioned here | this machine is the office; the database server is another machine |

Things this plugin never does: open a firewall, change the network configuration, edit PostgreSQL's
tuning (`shared_buffers` and the rest stay the distribution's defaults; tuning is the operator's),
move data from an existing office, set up backups or replication.
