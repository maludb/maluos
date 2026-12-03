# Releases, keys and hosting

## Cadence

A MaluOS release is a dated build on top of the Ubuntu point release it
derives from: `26.04.YYYYMMDD` (file `VERSION`, tag `vVERSION`). Packages
keep their own Debian versions and flow through the apt repository
continuously; a release is the moment an ISO and a cloud image are built
from a tagged tree, boot-tested, named, checksummed, signed and published.

- Routine: a release whenever a phase or a meaningful fix lands and CI is
  green, at least monthly while the project is moving.
- Rebase: when Ubuntu ships a point release (26.04.2 ...), update the base
  ISO in iso/ and CI, rebuild, release.
- Hotfix: a package fix is just a package publish; it reaches installed
  systems through apt. A new release only when the install media must
  change.

`scripts/release.sh` does the mechanics: checks a clean main, names the
artefacts, writes SHA256SUMS and a clearsigned SHA256SUMS.gpg, generates
RELEASE-NOTES.md from the manifest and the git log, commits VERSION, tags,
pushes, creates the GitHub Release with the cloud image and checksums, and
pushes the ISO to the download host when MALUOS_DOWNLOAD_RSYNC is set (the
ISO is too large for a GitHub release asset). The `release` workflow then
rebuilds the cloud image from the tag in CI, boot-tests it, and attaches
that independently built copy to the same release.

Two rules the script enforces since 2026-10-22. The version is the UTC
date, so there is one release per day: if the day's tag exists the script
stops, and `--resume` is only for finishing an interrupted upload of the
same files. And the copying and hashing of the 13 GB of images go through
`scripts/gentle.py`, which releases each chunk from the page cache and
caps the rate at 100 MB/s, with the cache dropped every 15 s during the
uploads: the dev VM is a 14 GB guest that its hypervisor killed four times
when plain `cp` and `sha256sum` over the images filled the guest's cache
(docs/phase12-desktop.md, slice 6 status). Run the script in tmux.

A third rule since 2026-10-27, the freshness guard: every artefact must
come from this tree. Release 26.04.20261027 shipped the ISOs of 10-24
(gateway 0.3.4) beside that day's cloud images because the script staged
whatever `build/` held. Now, for each profile, the image's manifest
(`build/image/maluos-P.manifest`) and the ISO's (`/casper/maluos-P.manifest`,
read with xorriso) must list every package this tree builds at the version
its `debian/changelog` declares, and both files must be newer than the last
commit that touched `packages/`, `seeds/`, `image/` or `iso/`. A stale
artefact stops the script, dry run included, with the package and the
versions named; `--stale-ok` releases it anyway for a knowing exception
(a hotfix of one profile, say) and prints the findings beside the release.

The passphrase prompt comes first, before staging. The script sets
`GPG_TTY`, signs a test line with the production key and lets gpg-agent
cache the passphrase (10 minutes by default) for the real signature a
few minutes later; files already staged under the day's name (same size,
newer than the build) are not copied again. Before 2026-10-23 the prompt
came after five minutes of staging, pinentry-curses drew it on the
release terminal while the maintainer was looking at another pane, and it
expired after its 60 s default: `gpg: signing failed: Timeout`.
`~/.gnupg/gpg-agent.conf` on the dev host now sets `pinentry-timeout 1800`.

## Signing keys

Two keys, two roles:

| Key | Where | Signs |
|---|---|---|
| Development key (`MaluOS Archive Automatic Signing Key`, no passphrase) | the maintainer's keyring on the build host | the local repository used for image builds and tests |
| Production key (`MaluOS Archive Signing Key (YEAR)`, passphrase, Ed25519, 2-year signing subkey) | signing subkey on the publishing host, primary secret key offline | the public repository and release checksums |

`repo/make-production-key.sh YEAR` creates the production key and exports
its public half into packages/maluos-keyring/keys/. The keyring package
imports every key there, so clients trust both during a transition.

Custody rules:

1. The primary secret key is exported once, stored offline (a USB key in a
   safe, or the password manager's file vault) and removed from the host;
   only the signing subkey remains. Losing the primary means a new key and
   a keyring update; losing the subkey means revoking it with the primary.
2. The passphrase lives in the password manager, never in a file on the
   host; gpg-agent asks for it once per publishing session.
3. Rotation (every two years, or on any suspicion): make the new key, ship
   a maluos-keyring update that carries both public keys signed by the old
   key, switch `MALUOS_SIGNING_UID`, and after one release remove the old
   public key from the package.
4. The development key never signs anything that leaves the LAN.

Two published trees of the same repository, so nothing unattended ever
needs the production passphrase:

| Tree | Signed by | Used by |
|---|---|---|
| `~/.aptly/public/dists,pool` | development key | image builds, local tests, CI |
| `~/.aptly/public/public/dists,pool` | production key | `repo/publish-remote.sh`, which refuses any other signature, and so apt.maluos.com |

```
repo/publish.sh --public                      # asks for the production passphrase once per session
MALUOS_REMOTE_RSYNC=deploy@apt.maluos.com:/srv/apt repo/publish-remote.sh
MALUOS_REMOTE_S3=s3://maluos-apt MALUOS_S3_ENDPOINT=https://<account>.r2.cloudflarestorage.com repo/publish-remote.sh
```

The bootstrap keyring beside each tree carries both public keys, and the
maluos-keyring package ships both, so a client trusts either signature.
`scripts/release.sh` clearsigns SHA256SUMS with the production key.

Production key in use since 2026-10-19:

```
pub   ed25519 2026-10-19 [C] [expires: 2031-10-18]
      6387 5A4A 5397 B902 E9C5  CFF8 731A DA39 4135 B9FF
uid   MaluOS Archive Signing Key (2026) <apt@maluos.com>
sub   ed25519 2026-10-19 [S] [expires: 2028-10-18]
```

This fingerprint belongs on the download page next to the verification
commands.

## Hosting

The repository is static files: `dists/` (signed indexes), `pool/`
(packages) and `bootstrap/` (keyring, archive package, installer script).
Any HTTPS static host works; `repo/publish-remote.sh` mirrors the published
tree with rsync or to S3-compatible storage, pool before indexes so a
client never sees an index naming a missing file, then verifies the remote
InRelease signature.

Recommended shape: `apt.maluos.com` as a static site (nginx or object
storage behind a CDN) holding the repository under `/maluos`, matching the
URL baked into maluos-archive; `download.maluos.com/VERSION/` for
ISOs and cloud images with SHA256SUMS and SHA256SUMS.gpg beside them. Both
are reads only; nothing on the public host can sign.

### Setting up Cloudflare R2 (step by step)

Prerequisite: the maluos.com zone must be on Cloudflare's nameservers, since
R2 custom domains attach only to zones Cloudflare serves. If the DNS is
elsewhere, move it first (Cloudflare dashboard → Add a site → change the
nameservers at the registrar; existing records are imported).

1. **Buckets.** Dashboard → R2 Object Storage → Create bucket, twice:
   `maluos-apt` and `maluos-download`. Location: automatic. Leave public
   access off; the custom domain provides it.
2. **Custom domains.** For each bucket: Settings → Custom Domains →
   Connect Domain → `apt.maluos.com` for maluos-apt and
   `download.maluos.com` for maluos-download. Cloudflare creates the DNS
   record and the certificate; the status goes to Active within minutes.
3. **API token for uploads.** R2 → Manage R2 API Tokens → Create API token:
   name `maluos-publisher`, permission Object Read & Write, scope: the two
   buckets, TTL as you prefer. Copy the three values shown once: Access Key
   ID, Secret Access Key, and the endpoint
   `https://<account id>.r2.cloudflarestorage.com`.
4. **The aws CLI on the build host.** `sudo apt-get install awscli`, then
   create `~/.aws/credentials` with mode 0600:

   ```
   [maluos]
   aws_access_key_id = <Access Key ID>
   aws_secret_access_key = <Secret Access Key>
   ```

   and `~/.aws/config` with `[profile maluos]` and `region = auto`.
5. **Environment for the scripts** (put it in `~/.config/maluos/publish.env`
   and `source` it before publishing; never commit it):

   ```
   export AWS_PROFILE=maluos
   export MALUOS_S3_ENDPOINT=https://<account id>.r2.cloudflarestorage.com
   export MALUOS_REMOTE_S3=s3://maluos-apt
   export MALUOS_DOWNLOAD_S3=s3://maluos-download
   ```

6. **Test the credentials:** `aws --endpoint-url "$MALUOS_S3_ENDPOINT" s3 ls`
   lists the two buckets.
7. **First publish of the repository:** `repo/publish.sh --public` (the
   production passphrase), then `repo/publish-remote.sh`. It verifies the
   tree's signature, syncs pool then indexes, and fetches
   `https://apt.maluos.com/dists/resolute/InRelease` back to verify it.
8. **First release:** `scripts/release.sh` builds the dated release, tags,
   creates the GitHub Release with the cloud image, and syncs the ISO,
   image, SHA256SUMS and SHA256SUMS.gpg to
   `https://download.maluos.com/<version>/`, updating `LATEST`.
9. **Cache rules (optional, recommended):** in the zone's Caching → Cache
   Rules, cache everything under `download.maluos.com/*` for a day and
   `apt.maluos.com/pool/*` for a week; leave `apt.maluos.com/dists/*` at
   the 5 minute max-age the sync sets, so index updates propagate.

Costs: storage at R2's per-gigabyte rate (a release is about 6.5 GB),
no egress charges, negligible operation charges.

Until the public host exists, installs outside the LAN need the ISO (it
carries the pool) and the maluos-archive sources stay disabled, as they
are today.

## What is still manual

- Moving the primary secret key offline (custody step 2); the signing
  subkey stays on the build host. Done so far: key created 2026-10-19,
  keyring 0.2.1 carries it, apt.maluos.com and every release are signed
  with it.
- Running `repo/publish.sh --public`, `repo/publish-remote.sh` and
  `scripts/release.sh`: each asks for the production passphrase.
- The public MaluApps catalogue (`docs/site/apps/catalog.json`): since
  Phase 12 slice 9 desks accept it only with `catalog.json.asc`, a
  detached signature by the release key (the archive signing key that
  maluos-keyring ships). `scripts/release.sh` signs and publishes both
  under `apps/` on the download bucket at every release;
  `scripts/publish-catalog.sh` does only that between releases (both ask
  for the production passphrase).
- Publishing the download page: `docs/site/download.md` (source) and
  `docs/site/download.html` (self-contained page) carry the links,
  fingerprint, verify commands, requirements and install guide. The page
  is published on the download bucket as `download.html` and `index.html`
  (https://download.maluos.com/download.html). Since 2026-11-11
  `scripts/release.sh` does it: `scripts/publish-download-page.sh --edit`
  rewrites the release number, the dates and the sizes in both files
  before the release commit, and `--upload` copies the page to the
  bucket after the release files and reads it back. Before that it was a
  step by hand, and the releases of 11-06, 11-08, 11-09 and 11-11 went
  out with the bucket's page at 26.04.20261031 and the source at
  26.04.20261102. To publish the page alone (a correction to its prose):
  ```sh
  source ~/.config/maluos/publish.env
  scripts/publish-download-page.sh            # the release in VERSION; --edit or --upload for one half
  ```
  The script leaves a "Since 26.04.…" in the prose alone (that is
  history) and the prose itself is a hand edit. The maluos.com landing
  page is a separate hand-written page on a host this machine has no
  credentials for; it repeats the release number and is not updated by
  any of this.
  R2 custom domains serve objects by key only, so the bare
  `https://download.maluos.com/` is a 404 until a Cloudflare transform rule
  rewrites the path `/` to `/index.html` (dashboard: Rules, Transform
  Rules, Rewrite URL). The maluos.com landing page should link to the
  page and to the release files rather than to `/downloads/*.iso`.

## Releases so far

| Release | Date | Profiles | Built from | Notes |
|---|---|---|---|---|
| 26.04.20261019 | 2026-10-19 | server | bfa13ad (images), tagged at fe0476e | First public release. apt.maluos.com and download.maluos.com on Cloudflare R2; keyring 0.2.1; `--profiles=server` kept the unproven desktop pair out. |
| 26.04.20261020 | 2026-10-20 | server, desktop | server images unchanged from 26.04.20261019 (bfa13ad, same checksums); desktop images from 1457c2a; tagged at dbb0896 | First desktop release (Phase 12 slices 1 and 2: GNOME 50, no snaps, the agent-aware session; maluos-gateway 0.3.3, maluos-desktop-session 0.1.1). Desktop boot-tested on BIOS (KVM, CI run 39451539187); the ISO passed the apt replay check; and UEFI (TCG, 124 checks, finished after the release with the same checksums). The download page lists both. Known issue: the desktop ISO crashes in the installer with the default LVM layout (no lvm2 in the image or the ISO pool); untick "Set up this disk as an LVM group" on the Storage screen, or use the next release (fix: storage tools in the desktop profile, docs/phase12-desktop.md). |
| 26.04.20261021 | 2026-10-21 | server, desktop | server images unchanged from 26.04.20261019 (same checksums); desktop images from 8d1e069 (sha256 of the desktop ISO 75b0f1…); tagged at b9da733 | Second desktop release (Phase 12 slices 3 and 4: agent ownership, vault grant requests answered from the notification, the MaluOS Desk window, the MaluOS logo on wallpaper, greeter, icon and splash; maluos-vault 0.3.0, maluos-agent 0.2.0, maluos-desktop-session 0.2.0, maluos-branding 0.4.0). Fixes the 26.04.20261020 installer crash with the default LVM layout (storage tools in the desktop profile; `tests/iso-apt-check.sh` replays curtin's installs offline). Desktop boot-tested on UEFI (TCG, 139 checks); the ISO installed on a laptop and on Proxmox. The server image is still the 26.04.20261019 build, so it carries maluos-gateway 0.3.0, maluos-vault 0.2.0 and maluos-agent 0.1.0; the desktop carries the newer ones. The download page lists both. apt.maluos.com was published the same evening with the full dev set (maluos-gateway 0.3.3, maluos-vault 0.3.0, maluos-agent 0.2.0, maluos-desktop-session 0.2.0, the 0.4.0 branding, the 0.2.2 metapackages), verified with an `apt-get update` against the archive keyring; before that it had served the 2026-10-19 index with no desktop packages at all. |
| 26.04.20261022 | 2026-10-22 | server, desktop | both image sets from f6b6654 (sha256: server ISO a6ec62…, server qcow2 884fd4…, desktop ISO 8aef27…, desktop qcow2 4bdb1f…); tagged at d9f34ae | Third desktop release and the first with fresh server images since 26.04.20261019 (the server now carries maluos-gateway 0.3.3, maluos-vault 0.3.0, maluos-agent 0.2.0). Phase 12 slice 5: installed systems now actually receive updates (unattended-upgrades is a hard dependency and apt.maluos.com stays enabled after install; earlier releases never installed it and left the MaluOS source disabled), Firefox from packages.mozilla.org (maluos-archive-mozilla 0.3.0, Ubuntu's snap shim pinned out), GNOME Software with the deb plugin only, `maluctl update` and the session's update notifications and Desk page (maluos-desktop-session 0.3.1, maluos-firstboot 0.1.7, maluos-branding 0.4.1, maluos-meta 0.2.3). Both images boot-tested on UEFI (TCG: desktop 159 checks, server 114); both ISOs passed the apt replay check including `apt-get update` with the network sources unreachable. The download page lists both. apt.maluos.com republished the same afternoon (Release dated 15:27 UTC) with the full slice 5 set, verified with an `apt-get update` against the 2026 archive key. |
| 26.04.20261023 | 2026-10-23 | server, desktop | both image sets from 235c291 (sha256: server ISO 91345a…, server qcow2 91da5c…, desktop ISO 148219…, desktop qcow2 3f2edc…); tagged at b7902ba | Fourth desktop release. Phase 12 slice 6: desk enrolment (maluos-desk 0.1.1: `maluctl office enroll|status|heartbeat|leave`, the desk token in the vault, the office's model endpoint as a gateway rung, presence from the session, the office on the Desk page; maluos-desktop-session 0.4.0, maluos-agent 0.2.1, maluos-meta 0.2.4) and the kernel half of the same contract in the server images (maludb-os-core 2026.10.22maluos1: the migration, four endpoints, Settings → Desks, the presence sweep). Both images boot-tested on UEFI (TCG: desktop 186 checks, server 122 including the office half against the real kernel); both ISOs passed the apt replay check. Staging, hashing and uploads went through `scripts/gentle.py` after the dev VM was killed by its hypervisor during plain `cp`/`sha256sum` over the images. The first run failed at signing (the pinentry dialog expired unobserved after 60 s); `release.sh` now asks for the passphrase before staging. The download page lists both. apt.maluos.com republished the same night (Release dated 01:26 UTC) with the slice 6 set (maluos-desk 0.1.1, maluos-desktop-session 0.4.0, maluos-agent 0.2.1, the 0.2.4 metapackages, maludb-os-core 2026.10.22maluos1), the signed InRelease verified by `repo/publish-remote.sh`. |
| 26.04.20261025 | 2026-10-25 | server, desktop | both image sets from the slice 9 tree (built from 5511822, tag v26.04.20261025 at c74f16e; sha256: server ISO 1c2f43…, server qcow2 641f1d…, desktop ISO b3b722…, desktop qcow2 79102a…) | Phase 12 slice 9: grant requests decided with level, expiry and budget (Decide…, Choose… on the notification), a request's cause (the model call the gateway was refused a key for), agents' budget alerts to their owners by name, re-authentication through polkit before a reveal, a rotation and a backup (the vault asks; ledgered `reauth: polkit`), streamed answers in the Agents app and `maluctl agent send`, the office's agent page signed in with the desk token, the public MaluApps catalogue signed by the release key and verified on the desk (refused unsigned). Packages: maluos-vault 0.4.0, maluos-gateway 0.3.4, maluos-agent 0.4.0, maluos-agents 0.2.0, maluos-desk 0.4.0, maluos-desktop-session 0.7.0, maluos-meta 0.2.7. Boot tests: desktop UEFI 252 ok, server UEFI 140 ok; both ISOs passed the apt replay check. The release script now signs and publishes apps/catalog.json(.asc). |
| 26.04.20261027 | 2026-10-27 | server, desktop | cloud images from the shared-GPUs tree (tag v26.04.20261027 at ff4b02c; sha256: server qcow2 a7b949…, desktop qcow2 025dc3…); the ISOs were the 10-24 ISOs of 26.04.20261025 again (server 1c2f43…, desktop b3b722…), staged stale by the script: the freshness guard above came from this | Phase 13 shared GPUs (G1, G2, G5): the gateway as an inference node for other machines, the GPU reader and the sharing rule, the System Monitor's GPUs tab and the Network and Queue tabs, the first estate package (maluos-estate 0.1.1 against the mock office); gateway 0.4.1 in the cloud images while the ISOs still carried 0.3.4, and apt.maluos.com lagged at 0.3.4 until the next release. |
| 26.04.20261028 | 2026-10-28 | server, desktop | both image sets rebuilt 2026-10-27 20:22 after the freshness guard (built from fd4b169, tag v26.04.20261028 at a6b7f70; sha256: server ISO 29a97c…, server qcow2 732a47…, desktop ISO 12f394…, desktop qcow2 3942a7…) | The release fallout closed: fresh ISOs for both profiles, guard-clean, apt.maluos.com republished with the production key (gateway 0.4.3, estate 0.1.1, firstboot 0.1.11, vault 0.4.1, agent 0.4.0, maludb-os-core 2026.10.22maluos1). |
| 26.04.20261029 | 2026-10-29 | server, desktop | both image sets built 2026-10-29 11:42–12:25 from 91f301c, boot-tested twice (desktop UEFI, server UEFI; tag v26.04.20261029 at c827536; sha256: server ISO fd24f5…, server qcow2 d7f99b…, desktop ISO 0fb33d…, desktop qcow2 e7d2a1…) | Phase 13 slices 1, 1b and 2, the estate: a server joins an estate (`maluctl estate join`) and a desk enrols with its own signing key; the WireGuard overlay between the estate's machines; the agent directory and delegation (every agent's capabilities in the directory, tasks carried by signed envelopes and leased to the node's inbox, refusals with reasons, approvals and questions through the person's estate inbox, operator actions on remote nodes, the personal agent `maluctl agent create me --personal`); the kernel halves db/188 to db/190 (maludb-os-core 2026.10.28maluos2). Packages: maluos-estate 0.3.1, maluos-agent 0.5.2, maluos-agents 0.3.1, maluos-desk 0.6.0, maluos-desktop-session 0.10.0, maluos-gateway 0.5.2, maluos-vault 0.4.2, maluos-system-monitor 49.1+maluos.4, maluos-apple-t2-support 0.1.3. |
| 26.04.20261031 | 2026-10-31 | server, desktop | both image sets built 2026-10-31 14:06–14:52 from dbf07d3 (the slice 3 tree), desktop boot-tested on UEFI (388 of 389 checks; the one FAIL a timing race in the test's own session-state check, fixed in tests/, the Network tab check of the same data passed), server boot-tested on UEFI after the cut (191 checks, PASS, 17:06 UTC); the owner cut the release at 15:01 while the desktop test ran (tag v26.04.20261031 at 0964d6f; sha256: server ISO 6afed9…, server qcow2 47ad40…, desktop ISO 8fb3a6…, desktop qcow2 2d045a…) | Phase 13 slice 3, shared inference across the estate (G4 / D3): a GPU host that joins the estate is a backend of every desk and server the estate's policy allows, no pairing by hand (the heartbeat carries the gateway's inference facts, the kernel publishes backends and peers, the inference key is the credential; maluos-gateway 0.6.0, maluos-estate 0.4.0, maluos-desk 0.7.0, maluos-desktop-session 0.11.0, maluos-firstboot 0.1.12, maluos-system-monitor 49.1+maluos.5, maludb-os-core 2026.10.29maluos1 with db/191); a desk's GPU lent while idle (the session's idle mark); the `scheduler` entitlement places calls from the live queue; the three-machine runbook (docs/phase13-three-machine-proof.md). apt.maluos.com republished 17:05 UTC with the slice 3 packages. |
| 26.04.20261102 | 2026-11-02 | server, desktop | both image sets built 2026-11-01 19:03–19:51 UTC from the slice 4b tree, committed as 2ee8e31 at 00:52 after the build (release.sh's guard reads the commit time, so it flagged the artefacts as stale; every file of the eight rebuilt packages was checked byte-identical to the commit and the release was cut with --stale-ok); both boot-tested on UEFI from those very images (chain run 8, 2026-11-02 00:29 UTC: desktop 445 checks, server 200, PASS); the owner cut the release at 01:09 UTC (tag v26.04.20261102 at 00f5e17; sha256: server ISO 1dcea5…, server qcow2 caa862…, desktop ISO a578f4…, desktop qcow2 39c19a…); apt.maluos.com carries memory 0.2.1 / gateway 0.6.1 / estate 0.6.0 / desk 0.9.0 / agents 0.5.0 / agent 0.6.1 / kernel 2026.11.01maluos1 | Phase 13 slice 4, federated memory (D4): a memory face per host (maluos-memory, `maluctl memory`) with personal, departmental and organisation scopes under the engine's principal policy, shared and exposed on the overlay by the operator's word, the office publishing holders and peers, agents recalling across the estate under their task's envelope, the Agents app's Memory page; and slice 4b, memory quality: semantic recall through the gateway (`maluctl memory embed`, vectors on the engine's rail, a restricted note embedded on the host or not at all), the office's Memory MCP published to desks under the estate policy, a host with two memberships published once; lintian back on in the package build |
| 26.04.20261106 | 2026-11-06 | server, desktop | cut by the owner at 22:07 UTC (tag v26.04.20261106 at 2a4fdc8) while the release chain was still at its first image step, so it staged what build/ held at that moment: the server qcow2 of 2026-11-05 21:50 (the D1c boot-test image: estate 0.7.0, installer 0.3.6, firstboot 0.1.16, kernel 2026.11.05maluos1; sha256 88c1e4…), the desktop qcow2 of 2026-11-03 (the G5b image, estate 0.6.0; 743a96…), and both ISOs of 26.04.20261102 again (server 1dcea5…, desktop a578f4…); the notes name the server manifest's packages. apt.maluos.com was republished with the production key at 22:17 UTC: estate 0.7.0, kernel 2026.11.06maluos1, installer 0.3.6, firstboot 0.1.16, which is what the three-machine proof needs. The fresh, boot-tested set of the same tree followed as 26.04.20261108. | Phase 13 D1c, the estate behind a proxy (docs/phase13-estate-behind-a-proxy.md): the hub is whichever member the others reach on one UDP port, the role a setting of the running estate (`maluctl estate overlay hub HOST:PORT \| off`, the kernel's `POST /api/v1/estate/overlay/hub`), a reachability verdict from the handshakes in `overlay status` and the report, the office through a forward documented; `components.maludb-os-core.proxy_address` so the office's names under https go to the proxy, never loopback (the component, the kernel's installer `--proxy-address`, the First boot screen, the plan). A mixed set, like 26.04.20261027: the server image carries D1c, the desktop image and the ISOs do not. |
| 26.04.20261108 | 2026-11-08 | server, desktop | both image sets built 2026-11-06 22:10–23:02 UTC from b9e3e68 by the release chain (build/logs/chain-rel06.sh), both boot-tested on UEFI from those very images (server 215 checks, 0 FAIL, 02:06 UTC on 11-07; desktop 455 of 457 on its rerun at 04:16, the two FAILs the VM under TCG load: a systemd state query that timed out while PostgreSQL ran, a notification missed while the session's own heartbeat timed out; the first desktop run's six FAILs all passed on the rerun); the owner cut the release 2026-11-08 14:14 UTC, guard-clean (tag v26.04.20261108 at a8513fa, the notes from 79dd2ee; sha256: server ISO f5d12f…, server qcow2 9004bd…, desktop ISO 91d590…, desktop qcow2 eb0470…); the GitHub release carries the qcow2s and the CI run's server image, download.maluos.com the ISOs and qcow2s (LATEST 26.04.20261108); apt.maluos.com unchanged since 11-06 22:17 (estate 0.7.0, kernel 2026.11.06maluos1, installer 0.3.6, firstboot 0.1.16) | The fresh set of Phase 13 D1c (docs/phase13-estate-behind-a-proxy.md): maluos-estate 0.7.0 with `maluctl estate overlay hub HOST:PORT \| off` and the handshake verdict, the kernel at main 9e931ca (PR #6: the hub endpoint as a setting, the installer's `--proxy-address`), `components.maludb-os-core.proxy_address` in the first-boot component, the installer's First boot screen (0.3.6) and the conffile (0.1.16); the ISOs carry the kernel package rebuilt as 2026.11.06maluos1. Closes the mixed set of 26.04.20261106. |
| 26.04.20261109 | 2026-11-09 | server, desktop | both image sets built 2026-11-09 13:26–14:20 UTC from 76b4fee by the release chain (build/logs/chain-rel09.sh), both boot-tested on UEFI from those very images in one pass, no rerun (desktop 457 checks, 0 FAIL, 16:18 UTC; server 215 checks, 0 FAIL, 17:13 UTC); the owner cut the release 2026-11-09 20:54 UTC, guard-clean (tag v26.04.20261109 at 18779f0; sha256: server ISO 35f8ee…, server qcow2 4458a2…, desktop ISO 7cbadc…, desktop qcow2 92690d…); download.maluos.com carries the ISOs and qcow2s (LATEST 26.04.20261109); apt.maluos.com republished the same evening (maluos-office-setup 0.1.0, maluos-business-os 0.2.18) | The office set up by Claude Code (docs/office-setup.md, maluos PR #6): `maluos-office-setup` 0.1.0, the handbook's plugin (skills /office-setup, /office-providers, /office-check; eight scripts behind one sudoers rule; a local plugin marketplace; `maluctl office-setup`), a dependency of `maluos-business-os` (maluos-meta 0.2.18), so on the server image and not on the desktop image. Claude Code itself is not on the image: `maluctl office-setup` installs it per user. Nothing else changed since 26.04.20261108. |
| 26.04.20261112 | 2026-11-12 | server, desktop | both image sets (tag v26.04.20261112 at 9c5c777; sha256: server ISO 0bc476…, server qcow2 6412d6…, desktop ISO 3e5fb8…, desktop qcow2 ea3b5b…) | The landing page as a starter (copied once by the component; `/office-website` makes it the business's), office setup knows the database server (the export names it by its LAN name), the download page published by `release.sh` (scripts/publish-download-page.sh). Phase 14 slice 3 design notes only. Server UEFI boot test 248 ok, 0 FAIL. apt.maluos.com republished 2026-11-12 20:02 UTC. |
| 26.04.20261113 | 2026-11-13 | server, desktop | both image sets (tag v26.04.20261113 at 9266e69; sha256: server ISO ac5607…, server qcow2 2c7624…, desktop ISO 9b9727…, desktop qcow2 8b8495…) | Phase 14 slices 3 and 3b (application servers: the role at first boot, per-server names on the database server, the door, `maluctl app install`, office setup for application servers) and slice 4 (a database server joins the estate as a bare node; the collectors, the watching agents and their node actions). maluos-estate 0.10.1, maluos-firstboot 0.1.22, maludb-os-core 2026.11.13maluos1, maluos-office-setup 0.1.4, maludb-api 0.4.1maluos8. apt.maluos.com was NOT republished for this release. |
| 26.04.20261203 | 2026-12-03 | server, desktop | both image sets built 2026-12-02 from c0b7005 (tag v26.04.20261203 at cc0cf99, cut 21:21 UTC; sha256: server ISO 01412c…, server qcow2 a614d6…, desktop ISO e669c5…, desktop qcow2 7c5f8a…) | TLS without a proxy in front: on the gateway's network listener (maluos-gateway 0.7.1) and on the office's own web server (`maluctl web tls`, docs/web-tls.md; maluos-estate 0.10.3, maluos-firstboot 0.1.24, maluos-installer 0.3.9); the kernel at its `gateway-tls` branch (maludb-os-core 2026.11.19maluos1, 0e10ec7: the Linux administrator watches a node's certificates; the kernel's pull request #10 was still open at the cut); maluos-office-setup 0.1.5. New package `maluos-database-setup` 0.1.0 (docs/database-setup.md) is in the tree and built, but in no seed and so on neither image: it reaches machines through apt. Boot tests on the released images, UEFI under TCG: server 642 ok, 0 FAIL; desktop first run 1 FAIL (the failing agent's alert arrived just after a 180 s wait; the wait is now 480 s, 7abdca3), rerun 467 ok, 0 FAIL. The engine packages are still 0.106.0-1: the listener fixes of maludb-core-26 (0.106.0-2: `HOST` honoured, a token required off loopback) and extension 0.107.1 are not vendored yet. apt.maluos.com: not republished at the time of writing (last publish 2026-11-12 20:02 UTC: gateway 0.6.2, estate 0.7.1, kernel 2026.11.12maluos1), so installed machines do not get this release's packages, or `maluos-database-setup`, until `repo/publish.sh --public` and `repo/publish-remote.sh` run. |
| 26.04.20261024 | 2026-10-24 | server, desktop | both image sets from the slice 8 tree plus maluos-desktop-session 0.6.1 (commit 27eb819, tag v26.04.20261024; sha256: server ISO 4da6b3…, server qcow2 4af130…, desktop ISO 1a215c…, desktop qcow2 ca9feb…) | Fifth desktop release, two slices in one. Phase 12 slice 7: the power defaults (no screen blank, no automatic suspend, maluos-desktop-branding 0.4.2), the Upgrade Manager (`maluctl update auto`, polkit action com.maluos.admin, maluos-firstboot 0.1.8), the Tools Installer (maluos-tools 0.1.0: Chrome, VS Code, Claude Code, Codex, Ollama), MaluApps from the office's catalogue and the public one (maluos-desk 0.2.0, download.maluos.com/apps/catalog.json), the Credential Manager, five windows in maluos-desktop-session 0.5.0. Phase 12 slice 8: the Agents app (maluos-agents 0.1.0, a WebKitGTK window over an HTML/JS UI: Talk, Control, Policy, Memory, Activity for local and office agents), the agent task interface (maluos-agent 0.3.0: maluos_agent_tasks on the unit's socket, `maluctl agent card|send|tasks`), the office's agent directory (maluos-desk 0.3.0: `maluctl office agents`, `office agent ID send|activity`), the agent icons in the grid's Agents folder and ~/Desktop/Agents kept by the session (maluos-desktop-session 0.6.0; 0.6.1 re-reads the MaluApps catalogue after each heartbeat). Servers gain maluos-firstboot 0.1.8 and maluos-agent 0.3.0. Boot tests: desktop UEFI 230 ok (slice 8 chain) and 231 ok with 0.6.1 (14:31 UTC), server UEFI 138 ok, server BIOS in CI; both ISOs passed the apt replay check. The dev VM was OOM-killed by its Proxmox host during slice 7 (host out of memory); it now runs with a 16 GB cap and an 8 GB balloon floor and the chains throttle their copies. Not possible on 26.04: agent icons on the desktop background (no desktop-icons extension in the archive). |
