# TLS on the office's own web server (2026-11-19)

Until now an office under https stood behind a reverse proxy that ended TLS
(the plugin's topology A). Topology C, a server with its own address and no
proxy, was refused: nothing on the office listened on 443. Two designs of the
primary market need it:

- **1b**: one cloud VM with MaluOS, the database, the memory systems and the
  ERP applications, cloud models, no proxy.
- **A single server on premises** with no proxy in the computer room.

The gateway's listener got TLS on 2026-11-15 (docs/gateway-tls.md). This note
is the web side, built on the same helper (`maluos_tls.py`).

## Design

Apache gets a TLS front on port 443, written by `maludb_os_webtls.py`
(maludb-os-core) to `sites-available/maludb-os-tls.conf`:

- one virtual host for the names this server serves, one per application
  server for the names served there (as `proxy-config.sh` does for nginx);
- each ends TLS and passes the request to port 80 with the Host kept and
  `X-Forwarded-Proto: https`. The virtual hosts of port 80 (the kernel's,
  the landing page's, every application's) are not touched: they behave as
  they do behind an external proxy, which is the configuration every
  release has been tested in;
- TLS 1.2 at least; long timeouts and no buffering, for streams;
- port 80 answers `308` to https for every caller that is not this host
  (the front itself calls port 80 from loopback). The ACME challenge path
  is never redirected;
- the office's names stay on loopback in `/etc/hosts`: the office calls its
  own https URLs on itself.

## The certificate: three modes

`/etc/maluos/firstboot.yaml`, or `firstboot.components` of an install plan:

```yaml
components:
  maludb-os-core:
    scheme: https
    tls:
      mode: acme            # acme | files | self-signed
      email: it@example.com
```

| Mode | The certificate | For |
|---|---|---|
| `acme` | issued and renewed by Apache's mod_md from Let's Encrypt, or from `tls.authority` (the directory URL of a company's own ACME authority) | a cloud VM with public names (design 1b); on premises with a company authority |
| `files` | the company's: `tls.cert` (with its chain) and `tls.key`, copied to `/etc/maluos/web-tls/` | a certificate bought or issued by the company; a wildcard |
| `self-signed` | made here for the office's names and `*.<domain>`, 825 days, added to this host's trust store | a trial or a closed network; every browser must be told to trust it |

Rules:

- `tls` needs `scheme: https` and is refused with `proxy_address`: TLS ends
  on this server or at the proxy, not both. The install plan checks it.
- A TLS site Apache refuses is disabled again and logged: port 80 keeps
  answering.
- `acme` needs the names to resolve to this server from the authority and
  port 80 reachable from it. First boot waits three minutes for the
  certificate; Apache keeps trying after that, and the status says
  `waiting for the authority` until then. An application's name joins the
  certificate when the application is installed.
- HSTS is sent for `acme` and `files`, never for `self-signed`.

Commands:

```bash
maluctl web tls status                                   # the mode, the certificate served, names not covered
sudo maluctl web tls install --cert F --key F            # files: replace the certificate; a graceful reload
sudo maluctl web tls renew                               # self-signed: a new one; acme: use what Apache obtained now
sudo maluctl web tls refresh                             # the front again for the office's names as they are now
```

Turning TLS on, off, or changing the mode is `firstboot.yaml` and
`sudo maluctl provision --force`: the scheme is in every URL the office
registers.

## Other servers of the estate

- **Application servers** (Phase 14) reach the office's names at the kernel
  server's address: their `proxy_address` is the kernel server's own
  address. The front passes their names to them over the LAN in plain
  HTTP, as an external proxy does.
- **Desks and nodes** join `https://app.<domain>` and verify it. With
  `acme` or a company certificate nothing changes. With `self-signed` each
  must trust `/etc/maluos/web-tls/server.crt`.

## Watching it

The node's report carries `web` in `linux.certificates` (maluos-estate
0.10.3): the days left of the certificate Apache presents, whoever issued
it. The Linux administrator's `certificate:web` check raises a finding under
thirty days and an alert under seven. Port 443 is already an expected port of
a kernel server.

## What is built and proven

- maludb-os-core 2026.11.19maluos1 (the kernel at 0e10ec7: the watching agent reads the certificates) (`maludb_os_webtls.py`, `maluctl web`),
  maluos-estate 0.10.3, maluos-installer 0.3.9, maluos-firstboot 0.1.24.
- `tests/web-tls-local-test.sh`, fifteen checks on a private Apache: the
  front, an application server's name, the redirect, TLS 1.1 refused, the
  self-signed and the company's certificate, a certificate replaced under
  a running server, the ACME site passing Apache's own test, the status,
  the report.
- `tests/install-plan-test.py`: the plan's checks.
- `tests/qcow2-boot-test.sh`: the server image provisioned again with
  `tls.mode: self-signed`: https on the office's names verified by curl
  and PHP, the redirect, the status, the report, a renewal.

## Not proven, not done

- **ACME against a real authority.** No authority is reachable from the
  build host. The configuration passes Apache's test; the issuance itself
  needs a server with public names. It is the first thing to try on a
  cloud VM.
- **`/office-setup`** does not offer this topology yet: by `firstboot.yaml`
  or the plan for now. `references/topologies.md` says so.
- **Renewal of the self-signed certificate** is by hand (`renew`) or at the
  next `maluctl provision`; the watching agent warns thirty days before.
- **HTTP/2** on the front (Apache runs prefork for PHP).
- **The applications' door (8081) and the internal ports**: Phase 14
  slice 5, unchanged.
