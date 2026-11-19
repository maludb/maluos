# TLS on the gateway's listener (2026-11-15)

Until now a MaluOS listener that needed TLS stood behind a reverse proxy, and
the gateway's network port (11435) was plain HTTP. That is no longer enough:
a client wants a MaluOS server in their computer room as the one API endpoint
for inference, called by their existing applications, with several inference
machines behind it. Those applications send keys and prompts across the
client's network, and there is not always a proxy in front.

This note covers the gateway only. The applications' door and the internal
ports have the same gap (Phase 14 slice 5); the helper written here is for
them too.

## Decisions (the owner, 2026-11-15)

1. **TLS is the default for a network address.** `maluctl gateway expose`
   turns TLS on unless the bind address is loopback or the estate's overlay
   (WireGuard already encrypts it). `--no-tls` is the explicit opt-out, for
   a listener behind a TLS proxy. A listener that is already exposed keeps
   what it has until `expose` is run again.
2. **No client certificates.** Keys identify callers. Mutual TLS would add
   certificate issuance for every application.
3. **The gateway first, the helper shared.** `/usr/lib/maluos/maluos_tls.py`
   (maluos-firstboot) makes and reads certificates for every MaluOS
   listener. The database server's certificate is made through it too.

## The listener

`gateway.yaml`:

```yaml
tcp:
  enabled: true
  host: 0.0.0.0
  port: 11435
  tls:
    enabled: true
    cert: /etc/maluos/gateway-tls/server.crt    # the full chain
    key: /etc/maluos/gateway-tls/server.key     # 0640 root:maluos-gateway
    min_version: "1.2"                          # or "1.3"
```

Rules:

- With TLS on, the port serves HTTPS only. There is no plain-HTTP fallback
  on the same port.
- TLS 1.2 is the floor; the library prefers 1.3.
- A certificate that does not load keeps the listener closed. The status
  says why. It never listens in plain HTTP in place of the TLS it was
  asked for.
- A replaced certificate is loaded on reload into the listener that is
  running. New connections get the new certificate; calls in flight and
  open connections are not dropped. If the replacement does not load, the
  listener keeps the certificate it has and the status carries the error.

Commands (root):

```bash
# a self-signed certificate for this host's names and addresses (ten years)
sudo maluctl gateway expose --bind 0.0.0.0
# extra names or addresses in it (a DNS name the applications use)
sudo maluctl gateway expose --bind 0.0.0.0 --new-certificate --names api.example.com,10.0.0.20
# the client's own certificate, from their authority or a public one
sudo maluctl gateway expose --bind 0.0.0.0 --cert /root/api.crt --key /root/api.key
# replace it later: the same command; then nothing else to do
# plain HTTP, behind a TLS proxy
sudo maluctl gateway expose --bind 0.0.0.0 --no-tls
```

`--cert` and `--key` are checked as a pair before anything is touched, then
copied into `/etc/maluos/gateway-tls/`. A renewal tool that writes there
itself runs `maluctl gateway reload` after.

The certificate shows in `maluctl gateway status`, `/v1/maluos/status` and
`/node/v1/status` (`exposed.tls`): SHA-256 fingerprint, subject, issuer,
self-signed or not, names, `not_after`, `days_left`, `min_version`, and
`error` when a replacement was refused.

## The outgoing side: a paired host's certificate

A front server (or a desk) that pairs a GPU host over `https://` verifies
its certificate. Three ways, never none:

| How | Command | What is trusted |
|---|---|---|
| fingerprint | `backend add gpu-1 https://gpu-1:11435 --key … --fingerprint SHA256` | exactly that certificate; the name is not checked |
| authority | `backend add gpu-1 https://gpu-1:11435 --key … --ca FILE` | certificates under that authority (or the self-signed certificate itself), for the name in the URL |
| system | `backend add gpu-1 https://gpu-1:11435 --key …` | the system's authorities, for the name in the URL |

The pin is in the backend's catalogue row (`options.tls`: `fingerprint` or
`ca_pem`); `--no-pin` removes it. `expose` prints the fingerprint and the
pairing command for a self-signed certificate.

- A fingerprint that does not match, or a certificate the system does not
  trust, makes the backend unavailable: its health says which, and a call
  moves down the ladder as for any unreachable backend.
- There is no switch that skips verification.
- `maluctl` warns when a remote host is paired over plain HTTP off
  loopback: the pairing key and every prompt cross the network readable.

The estate's rungs (slice 3) are unchanged: they are dialled over the
overlay, which is encrypted, in plain HTTP.

## Watching it

The node's report carries `linux.certificates`: the name, port and days left
of each TLS listener of the host other than PostgreSQL's (maluos-estate
0.10.2). The kernel's Linux administrator raises a finding under thirty days
and an alert under seven or when expired (`certificate_days_warn`,
`certificate_days_fail` in the agent's thresholds; kernel branch
`gateway-tls`). PostgreSQL's certificate stays the database administrator's
check.

## What is built and proven

- maluos-firstboot 0.1.23 (`maluos_tls.py`), maluos-gateway 0.7.0,
  maluos-estate 0.10.2.
- `tests/gateway-local-test.sh`: twenty checks: HTTPS only, TLS 1.1 refused,
  the three ways of trusting a paired host and their refusals, a
  certificate swapped while a connection is open, a broken replacement, a
  listener that stays closed, the defaults.
- `tests/collectors-test.py`: the report's `certificates`.
- `tests/qcow2-boot-test.sh`: the hardened unit serving TLS, a host paired
  by fingerprint serving a chat, the report.

## Not done, or left on purpose

- **The security officer's expected ports.** Port 11435 is in no role's
  expected set, so a gateway exposed on the network is a finding until a
  person adds `tcp/11435` to the agent's `expected_ports`. Decided
  2026-11-19: it stays that way. Exposing an API to the network is a change
  a person should confirm, and `expose` says so when it opens the port.
- **An install plan key** to expose the gateway with TLS at first boot.
- **Automatic renewal** of the self-signed certificate (ten years) or of an
  authority's (the client's tool, then `maluctl gateway reload`).
- **The door and the internal ports** (Phase 14 slice 5).
- **The other gaps of the API-endpoint topology**: spreading load across
  paired hosts by expected wait, inference machines that are not MaluOS,
  per-key rate and token quotas.
