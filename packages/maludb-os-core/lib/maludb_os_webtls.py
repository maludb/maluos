"""TLS on the office's own web server, for an office with no reverse proxy in front (docs/web-tls.md).

Apache gets a TLS front on port 443: one virtual host for the names this server serves, and one per application
server for the names served there. The front ends TLS and passes each request to the virtual hosts on port 80,
which stay exactly as they are behind an external proxy (the Host kept, X-Forwarded-Proto https). Port 80 then
redirects every caller that is not this host to https.

The certificate comes one of three ways (components.maludb-os-core.tls.mode):
  acme          issued and renewed by Apache's mod_md from Let's Encrypt, or from the authority at tls.authority
                (a company's own ACME authority); the names must resolve to this server and port 80 must be reachable
  files         the company's certificate and key (tls.cert, tls.key: the full chain and its key)
  self-signed   made here for the office's names and *.<domain>, and added to this host's own trust store so the
                office's calls to its own URLs verify; every browser must be told to trust it

Certificates are made, read and checked through maluos_tls (maluos-firstboot), as for the gateway's listener."""
import json, os, shutil, ssl, subprocess, sys, time

sys.path.insert(0, "/usr/lib/maluos")

MODES = ("acme", "files", "self-signed")
SITE_NAME = "maludb-os-tls"
SITE = f"/etc/apache2/sites-available/{SITE_NAME}.conf"
ENABLED = f"/etc/apache2/sites-enabled/{SITE_NAME}.conf"
TLS_DIR = os.environ.get("MALUOS_WEB_TLS_DIR", "/etc/maluos/web-tls")
STATE = os.environ.get("MALUOS_WEB_TLS_STATE", "/var/lib/maluos/business-os/web-tls.json")
TRUST = "/usr/local/share/ca-certificates/maluos-web.crt"
MD_STORE = "/var/lib/apache2/md"
SELF_SIGNED_DAYS = 825               # the longest life browsers accept for a server certificate
SELF_SIGNED_RENEW = 30               # made again by `maluctl provision` or `maluctl web tls renew` under this many days


class WebTlsError(Exception):
    pass


def tls():
    import maluos_tls
    return maluos_tls


def wanted(cfg):
    """The tls block of the kernel's component configuration as (settings, reason). settings is None when the office
    does not serve TLS itself: http, a proxy in front, or no mode. A mistake raises WebTlsError."""
    blk = cfg.get("tls")
    if blk in (None, False, "", {}):
        return None, "no tls block"
    if isinstance(blk, str):
        blk = {"mode": blk}
    if not isinstance(blk, dict):
        raise WebTlsError("tls: a mapping with mode: acme | files | self-signed")
    mode = str(blk.get("mode") or "").strip().lower().replace("_", "-")
    if mode in ("", "off", "none", "proxy"):
        return None, "tls.mode is off"
    if mode == "selfsigned":
        mode = "self-signed"
    if mode not in MODES:
        raise WebTlsError(f"tls.mode {mode!r}: one of {', '.join(MODES)}")
    if str(cfg.get("scheme") or "http").lower() != "https":
        raise WebTlsError("tls needs scheme: https")
    if cfg.get("proxy_address"):
        raise WebTlsError("tls and proxy_address are two different offices: TLS ends on this server (tls) or at the proxy (proxy_address)")
    out = {"mode": mode, "email": str(blk.get("email") or "").strip() or None, "authority": str(blk.get("authority") or "").strip() or None,
           "cert": str(blk.get("cert") or "").strip() or None, "key": str(blk.get("key") or "").strip() or None,
           "hsts": blk.get("hsts", mode != "self-signed") is not False and mode != "self-signed"}
    if mode == "files" and bool(out["cert"]) != bool(out["key"]):
        raise WebTlsError("tls.cert and tls.key go together")
    if mode == "files" and not out["cert"] and not os.path.exists(os.path.join(TLS_DIR, "server.crt")):
        raise WebTlsError("tls.mode files needs tls.cert and tls.key (the certificate with its chain, and its key)")
    return out, None


def covers(cert_names, name):
    """Whether a certificate's names (DNS:… entries of describe()) cover this DNS name, a one-label wildcard included."""
    dns = [n[4:].lower() for n in cert_names if n.startswith("DNS:")]
    name = name.lower()
    return name in dns or ("." in name and "*." + name.split(".", 1)[1] in dns)


def paths(tls_dir=None):
    d = tls_dir or TLS_DIR
    return os.path.join(d, "server.crt"), os.path.join(d, "server.key")


def self_signed(domain, names, tls_dir=None, renew=False, log=print):
    """The office's own certificate: the names it has today and *.<domain>, so an application installed later is
    covered. Kept while it covers every name and has more than SELF_SIGNED_RENEW days left. Returns (cert, made)."""
    T = tls()
    crt, key = paths(tls_dir)
    if not renew and os.path.exists(crt) and os.path.exists(key):
        try:
            d = T.describe(crt)
            if d["self_signed"] and d["days_left"] > SELF_SIGNED_RENEW and all(covers(d["names"], n) for n in names):
                return crt, False
        except T.TlsError:
            pass
    os.makedirs(os.path.dirname(crt), mode=0o755, exist_ok=True)
    tmp_c, tmp_k = crt + ".new", key + ".new"
    T.self_signed(tmp_c, tmp_k, names=list(dict.fromkeys(list(names) + [f"*.{domain}"])), addresses=[], cn=f"app.{domain}", days=SELF_SIGNED_DAYS)
    os.chmod(tmp_k, 0o600); os.chmod(tmp_c, 0o644)
    os.replace(tmp_k, key); os.replace(tmp_c, crt)
    log(f"web tls: a self-signed certificate for {domain} and *.{domain} ({SELF_SIGNED_DAYS} days), fingerprint {T.fingerprint(crt)}")
    return crt, True


def install_files(cert, key, names=(), tls_dir=None, log=print):
    """The company's certificate and key, checked as a pair before anything is touched, then copied beside the
    configuration (the key 0600 root: Apache reads it as root). Names it does not cover are a warning."""
    T = tls()
    crt, k = paths(tls_dir)
    try:
        T.check_pair(cert, key)
        d = T.describe(cert)
    except T.TlsError as e:
        raise WebTlsError(str(e))
    if d["days_left"] < 0:
        raise WebTlsError(f"{cert} expired on {d['not_after']}")
    missing = [n for n in names if not covers(d["names"], n)]
    if missing:
        log(f"warning: web tls: the certificate does not cover {' '.join(missing)}: browsers will refuse those names")
    os.makedirs(os.path.dirname(crt), mode=0o755, exist_ok=True)
    if os.path.abspath(cert) != crt:
        shutil.copyfile(cert, crt + ".new"); os.chmod(crt + ".new", 0o644)
    if os.path.abspath(key) != k:
        with open(os.open(k + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as fh:
            fh.write(open(key).read())
    for p in (k, crt):
        if os.path.exists(p + ".new"):
            os.replace(p + ".new", p)
    return crt, missing


def trust(cert, run=subprocess.run, log=print):
    """A self-signed certificate into this host's trust store, so the office's calls to its own https URLs verify
    (curl, PHP, Python). Removed again with cert None."""
    if cert is None:
        if os.path.exists(TRUST):
            os.remove(TRUST)
            run(["update-ca-certificates", "--fresh"], check=False, capture_output=True)
        return False
    pem = tls().first_pem(cert)
    if os.path.exists(TRUST) and open(TRUST).read() == pem:
        return False
    os.makedirs(os.path.dirname(TRUST), exist_ok=True)
    with open(TRUST, "w") as fh:
        fh.write(pem)
    run(["update-ca-certificates"], check=False, capture_output=True)
    log("web tls: the certificate is in this host's trust store")
    return True


def render(domain, upstreams, settings, cert=None, key=None, tls_port=443, http_port=80, inner=None, md_store=MD_STORE):
    """The Apache site: the ACME settings, the TLS front (one virtual host for this server's names, one per
    application server), and the redirect of port 80. upstreams is maludb_os_apps.office_upstreams: [(name, "kernel"
    or an address)]."""
    mode = settings["mode"]
    inner = inner or f"127.0.0.1:{http_port}"
    local = [n for n, u in upstreams if u == "kernel"]
    far = {}
    for n, u in upstreams:
        if u != "kernel" and u and u != "?":
            far.setdefault(u, []).append(n)
    # app.<domain> first: it is the name a client without SNI gets, and the one the estate's members join
    local.sort(key=lambda n: 0 if n == f"app.{domain}" else 1)
    out = ["# written by MaluOS (maludb_os_webtls, docs/web-tls.md): the office's own TLS, with no proxy in front.",
           "# Not to be edited: components.maludb-os-core.tls in /etc/maluos/firstboot.yaml and `maluctl web tls`.", ""]
    if mode == "acme":
        out += ["MDCertificateAgreement accepted", f"MDStoreDir {md_store}"]
        if settings.get("email"):
            out.append(f"MDContactEmail {settings['email']}")
        if settings.get("authority"):
            out.append(f"MDCertificateAuthority {settings['authority']}")
        out += ["MDomain " + " ".join(local + [n for ns in far.values() for n in ns]), ""]

    def front(names, target):
        v = [f"<VirtualHost *:{tls_port}>", f"\tServerName {names[0]}"]
        if names[1:]:
            v.append("\tServerAlias " + " ".join(names[1:]))
        v += ["\tSSLEngine on", "\tSSLProtocol -all +TLSv1.2 +TLSv1.3"]
        if mode != "acme":
            v += [f"\tSSLCertificateFile {cert}", f"\tSSLCertificateKeyFile {key}"]
        if settings.get("hsts"):
            v.append('\tHeader always set Strict-Transport-Security "max-age=15552000"')
        v += ['\tRequestHeader set X-Forwarded-Proto "https"', f'\tRequestHeader set X-Forwarded-Port "{tls_port}"',
              # One hop's worth of X-Forwarded-*: the virtual hosts of port 80 proxy again and Apache APPENDS, and
              # a doubled X-Forwarded-Host ("app.x, app.x") is no name the kernel's web app knows (it answered 307
              # to itself). So this front adds none of its own; the visitor's address is set, never taken from them.
              "\tProxyAddHeaders Off", '\tRequestHeader set X-Forwarded-For "expr=%{REMOTE_ADDR}"',
              "\tRequestHeader unset X-Forwarded-Host", "\tRequestHeader unset X-Forwarded-Server",
              "\tProxyPreserveHost On", "\tProxyTimeout 3600", "\tLimitRequestBody 536870912",
              f"\tProxyPass / http://{target}/ flushpackets=on upgrade=websocket connectiontimeout=10 timeout=3600",
              f"\tProxyPassReverse / http://{target}/",
              "\tErrorLog ${APACHE_LOG_DIR}/tls-error.log", "\tCustomLog ${APACHE_LOG_DIR}/tls-access.log combined",
              "</VirtualHost>", ""]
        return v
    out += front(local, inner)
    for addr, names in far.items():
        out += front(names, addr if ":" in addr and not addr.count(":") > 1 else f"{addr}:80")
    port = "" if tls_port == 443 else f":{tls_port}"
    out += ["# port 80: every caller but this host goes to https (the front above calls port 80 from loopback)",
            f"<If \"%{{SERVER_PORT}} == '{http_port}' && ! -R '127.0.0.0/8' && ! -R '::1' && %{{REQUEST_URI}} !~ m#^/\\.well-known/acme-challenge/#\">",
            f"\tRedirect 308 \"https://%{{SERVER_NAME}}{port}%{{REQUEST_URI}}\"",
            "</If>", ""]
    return "\n".join(out)


def save_state(state):
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    with open(STATE + ".new", "w") as fh:
        json.dump(state, fh, indent=1)
    os.replace(STATE + ".new", STATE)


def load_state():
    try:
        return json.load(open(STATE))
    except (OSError, ValueError):
        return None


def disable(run=subprocess.run, log=print):
    """The office no longer serves TLS itself (http, or a proxy in front): the site off, the trust anchor gone."""
    was = os.path.exists(ENABLED)
    if was:
        run(["a2dissite", "-q", SITE_NAME], check=False, capture_output=True)
        log("web tls: off (the TLS front is disabled)")
    trust(None, run=run, log=log)
    if os.path.exists(STATE):
        os.remove(STATE)
    return was


def apply(domain, upstreams, settings, run=subprocess.run, log=print):
    """The certificate, the site and the modules. Returns (state, changed); Apache is restarted by the caller when
    changed. A site that fails Apache's configuration test is disabled again and raises: port 80 keeps answering."""
    mode = settings["mode"]
    names = [n for n, _u in upstreams]
    cert = key = None
    made = False
    if mode == "self-signed":
        cert, made = self_signed(domain, names, log=log)
        key = paths()[1]
        made = trust(cert, run=run, log=log) or made
    elif mode == "files":
        if settings.get("cert"):
            T = tls()
            cur = paths()[0]
            same = os.path.exists(cur) and T.fingerprint(cur) == T.fingerprint(settings["cert"])
            if not same:
                install_files(settings["cert"], settings["key"], names, log=log); made = True
        cert, key = paths()
        trust(None, run=run, log=log)
    else:
        trust(None, run=run, log=log)
        os.makedirs(MD_STORE, mode=0o700, exist_ok=True)
    mods = ["ssl", "headers", "proxy", "proxy_http", "proxy_wstunnel"] + (["md"] if mode == "acme" else [])
    en = run(["a2enmod", "-q"] + mods, check=False, capture_output=True, text=True)
    text = render(domain, upstreams, settings, cert, key)
    old = open(SITE).read() if os.path.exists(SITE) else None
    with open(SITE, "w") as fh:
        fh.write(text)
    was = os.path.exists(ENABLED)
    run(["a2ensite", "-q", SITE_NAME], check=False, capture_output=True)
    r = run(["apache2ctl", "configtest"], capture_output=True, text=True)
    if r.returncode != 0:
        run(["a2dissite", "-q", SITE_NAME], check=False, capture_output=True)
        raise WebTlsError("apache refused the TLS site (it is disabled again; port 80 still answers): " + (r.stderr or "")[-300:])
    state = {"mode": mode, "domain": domain, "names": names, "email": settings.get("email"), "authority": settings.get("authority"),
             "hsts": bool(settings.get("hsts")), "applied_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
    save_state(state)
    return state, bool(made or old != text or not was)


def served(host="127.0.0.1", port=443, name=None, timeout=5):
    """The certificate the listener presents (PEM), without verifying it; None when nothing answers."""
    import socket
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    try:
        with socket.create_connection((host, port), timeout=timeout) as s, ctx.wrap_socket(s, server_hostname=name) as t:
            return ssl.DER_cert_to_PEM_cert(t.getpeercert(True))
    except (OSError, ssl.SSLError, ValueError):
        return None


def wait_issued(domain, timeout=180, sleep=time.sleep, run=subprocess.run, log=print, port=443):
    """ACME: mod_md obtains the certificate in the background and uses it after a reload. Wait for it, reload, and
    say whether the listener now presents an authority's certificate for app.<domain>."""
    name, T = f"app.{domain}", tls()
    end = time.time() + timeout
    while True:
        staged = any(os.path.exists(os.path.join(MD_STORE, d, name, "pubcert.pem")) for d in ("staging", "domains"))
        if staged:
            run(["systemctl", "reload", "apache2"], check=False, capture_output=True)
            sleep(3)
            pem = served(port=port, name=name)
            if pem:
                try:
                    d = T.describe(pem)
                    if not d["self_signed"] and covers(d["names"], name):
                        return d
                except T.TlsError:
                    pass
        if time.time() >= end:
            return None
        sleep(5)


def status(port=443):
    """What `maluctl web tls status` and the estate's report read: the state and the certificate presented."""
    st = load_state()
    if not st or not os.path.exists(ENABLED):
        return {"enabled": False}
    out = {"enabled": True, "mode": st.get("mode"), "domain": st.get("domain"), "names": st.get("names") or [], "port": port, "certificate": None}
    pem = served(port=port, name=f"app.{st.get('domain')}")
    if pem:
        try:
            d = tls().describe(pem)
            d["missing"] = [n for n in out["names"] if not covers(d["names"], n)]
            d["pending"] = st.get("mode") == "acme" and d["self_signed"]
            out["certificate"] = d
        except Exception as e:                                   # noqa: BLE001 (a status never raises)
            out["error"] = str(e)
    else:
        out["error"] = f"nothing answers TLS on port {port}"
    return out
