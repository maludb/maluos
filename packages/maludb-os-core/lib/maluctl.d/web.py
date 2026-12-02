"""maluctl web: the office's own TLS, for an office with no reverse proxy in front (docs/web-tls.md).

  maluctl web tls [status] [--json]            whether this server ends TLS itself, how, and the certificate it presents
  sudo maluctl web tls install --cert F --key F
                                               replace the company's certificate (mode files): checked as a pair,
                                               copied to /etc/maluos/web-tls, Apache reloaded; calls in flight finish
  sudo maluctl web tls renew                   a new self-signed certificate (mode self-signed); for ACME, a reload
                                               so a certificate Apache has obtained is used now
  sudo maluctl web tls refresh                 the TLS front written again for the office's names as they are now
                                               (after an application was added on another server)

TLS is turned on, or its mode changed, in /etc/maluos/firstboot.yaml (components.maludb-os-core: scheme: https and
tls.mode: acme | files | self-signed), then `sudo maluctl provision --force`: the scheme is part of every URL the
office registers, so it is first boot's to set.
"""
import json, os, subprocess, sys

sys.path.insert(0, "/usr/lib/maluos")


def opt(a, name):
    if name in a:
        i = a.index(name)
        if i + 1 >= len(a):
            raise ValueError(f"{name} needs a value")
        v = a[i + 1]; del a[i:i + 2]
        return v
    return None


def words(st):
    if not st.get("enabled"):
        return ["web tls:     off (this server serves plain HTTP: a proxy in front ends TLS, or the office is on http)"]
    out = [f"web tls:     on, mode {st.get('mode')}, port {st.get('port')}; port 80 redirects to https"]
    c = st.get("certificate")
    if not c:
        return out + [f"certificate: {st.get('error') or 'not readable'}"]
    if c.get("pending"):
        out.append("certificate: waiting for the authority; Apache presents a temporary one until it is issued (the names must resolve "
                   "to this server from the authority and port 80 must be reachable; /var/log/apache2/error.log)")
    else:
        out.append(f"certificate: {'self-signed' if c['self_signed'] else 'issued by ' + c['issuer']}, until {c['not_after']} ({c['days_left']} days)")
    out.append(f"fingerprint: {c['fingerprint']}")
    out.append("names:       " + " ".join(n[4:] for n in c["names"] if n.startswith("DNS:")))
    if c.get("missing") and not c.get("pending"):
        out.append("not covered: " + " ".join(c["missing"]) + "  (browsers will refuse these names)")
    if c["self_signed"] and not c.get("pending"):
        out.append("             browsers and other servers must be told to trust this certificate: /etc/maluos/web-tls/server.crt")
    return out


def main(args):
    import maludb_os_webtls as W
    import maludb_os_apps as A
    a = list(args)
    if not a or a[0] in ("-h", "--help", "help") or a[0] != "tls":
        print(__doc__); return 0 if a and a[0] != "tls" or not a else 2
    a.pop(0)
    sub = a.pop(0) if a and not a[0].startswith("-") else "status"
    if sub == "status":
        st = W.status()
        if "--json" in a:
            print(json.dumps(st, indent=1)); return 0
        print("\n".join(words(st))); return 0
    if sub not in ("install", "renew", "refresh"):
        print(__doc__); return 2
    if os.geteuid() != 0:
        print(f"maluctl web tls {sub}: run it with sudo", file=sys.stderr); return 1
    st = W.load_state()
    if not st or not os.path.exists(W.ENABLED):
        print("maluctl web tls: this server does not end TLS itself. Set scheme: https and tls.mode under components.maludb-os-core in "
              "/etc/maluos/firstboot.yaml, then sudo maluctl provision --force", file=sys.stderr)
        return 1
    domain, mode = st["domain"], st["mode"]
    settings = {"mode": mode, "email": st.get("email"), "authority": st.get("authority"), "hsts": st.get("hsts"), "cert": None, "key": None}
    ups = A.office_upstreams(domain)
    names = [n for n, _u in ups]
    try:
        if sub == "install":
            cert, key = opt(a, "--cert"), opt(a, "--key")
            if mode != "files":
                print(f"maluctl web tls install: this office's mode is {mode}; the company's own certificate is tls.mode: files in firstboot.yaml", file=sys.stderr)
                return 1
            if not cert or not key:
                print("maluctl web tls install --cert F --key F", file=sys.stderr); return 2
            W.install_files(cert, key, names)
        elif sub == "renew" and mode == "self-signed":
            W.self_signed(domain, names, renew=True)
        elif sub == "renew" and mode == "files":
            print("maluctl web tls renew: the certificate is the company's: sudo maluctl web tls install --cert F --key F", file=sys.stderr); return 1
        W.apply(domain, ups, settings)
    except (W.WebTlsError, ValueError) as e:
        print(f"maluctl web tls: {e}", file=sys.stderr); return 1
    r = subprocess.run(["systemctl", "reload", "apache2"], capture_output=True, text=True)
    if r.returncode != 0:
        print(f"maluctl web tls: apache did not reload: {r.stderr.strip()[-200:]}", file=sys.stderr); return 1
    import time
    time.sleep(2)
    print("\n".join(words(W.status()))); return 0
