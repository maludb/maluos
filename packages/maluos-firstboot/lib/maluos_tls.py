"""Certificates for MaluOS listeners (the gateway's network port today; the applications' door and the internal
ports with Phase 14 slice 5). One place that makes a self-signed certificate, reads what a certificate says and
compares fingerprints, so every listener and every client that pins one agree on the format.

Uses the openssl command (as first boot does for the database server) and the ssl module; no other dependency."""
import hashlib, os, re, socket, ssl, subprocess, time

PEM = re.compile(r"-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----", re.S)


class TlsError(Exception):
    pass


def _openssl(args, timeout=60):
    try:
        r = subprocess.run(["openssl"] + list(args), capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise TlsError(f"openssl: {e}")
    if r.returncode != 0:
        raise TlsError("openssl " + args[0] + ": " + (r.stderr.strip().splitlines() or ["failed"])[-1][:200])
    return r.stdout


def host_names(extra=()):
    """The names this host answers to: its short name, <name>.internal, its full name, localhost, and the extras."""
    host = socket.gethostname().split(".")[0]
    names = [host, f"{host}.internal", socket.getfqdn(), "localhost"] + [str(n).strip() for n in extra]
    return [n for n in dict.fromkeys(names) if n and not is_address(n)]


def host_addresses(extra=()):
    """Loopback, the addresses on this host's interfaces, and the extras (never a wildcard)."""
    found = []
    try:
        found = subprocess.run(["hostname", "-I"], capture_output=True, text=True, timeout=10).stdout.split()
    except (OSError, subprocess.TimeoutExpired):
        pass
    out = ["127.0.0.1"] + found + [str(a).strip() for a in extra]
    return [a for a in dict.fromkeys(out) if a and is_address(a) and a not in ("0.0.0.0", "::")]


def is_address(s):
    s = str(s)
    for fam in (socket.AF_INET, socket.AF_INET6):
        try:
            socket.inet_pton(fam, s.split("%")[0]); return True
        except (OSError, ValueError):
            pass
    return False


def san(names, addresses):
    return ",".join([f"DNS:{n}" for n in dict.fromkeys(names) if n] + [f"IP:{a.split('%')[0]}" for a in dict.fromkeys(addresses) if a])


def self_signed(cert, key, names=None, addresses=None, cn=None, days=3650):
    """Make a self-signed certificate and its key (RSA 3072, ten years by default) for these names and addresses.
    The files are written as the caller; the caller sets their owner and mode. Returns the subjectAltName."""
    names = list(names) if names is not None else host_names()
    addresses = list(addresses) if addresses is not None else host_addresses()
    alt = san(names, addresses)
    if not alt:
        raise TlsError("a certificate needs at least one name or address")
    cn = cn or (names[0] if names else addresses[0])
    old = os.umask(0o077)
    try:
        _openssl(["req", "-x509", "-newkey", "rsa:3072", "-nodes", "-days", str(int(days)), "-subj", f"/CN={cn}",
                  "-addext", f"subjectAltName={alt}", "-keyout", key, "-out", cert], timeout=300)
    finally:
        os.umask(old)
    return alt


def first_pem(path_or_pem):
    """The first certificate of a PEM file (or of PEM text)."""
    text = path_or_pem
    if "-----BEGIN" not in str(path_or_pem):
        try:
            with open(path_or_pem) as f:
                text = f.read()
        except OSError as e:
            raise TlsError(f"{path_or_pem}: {e.strerror or e}")
    m = PEM.search(text)
    if not m:
        raise TlsError("no certificate (PEM) found" + ("" if "-----BEGIN" in str(path_or_pem) else f" in {path_or_pem}"))
    return m.group(0) + "\n"


def all_pem(path_or_pem):
    text = path_or_pem
    if "-----BEGIN" not in str(path_or_pem):
        try:
            with open(path_or_pem) as f:
                text = f.read()
        except OSError as e:
            raise TlsError(f"{path_or_pem}: {e.strerror or e}")
    found = PEM.findall(text)
    if not found:
        raise TlsError("no certificate (PEM) found")
    return "\n".join(found) + "\n"


def fingerprint(path_or_pem, colons=False):
    """SHA-256 of the certificate (DER): lower-case hex, or AA:BB:… as openssl prints it."""
    h = hashlib.sha256(ssl.PEM_cert_to_DER_cert(first_pem(path_or_pem))).hexdigest()
    return ":".join(h[i:i + 2] for i in range(0, 64, 2)).upper() if colons else h


def norm_fingerprint(text):
    """A SHA-256 fingerprint as a person pastes it (colons, spaces, a 'sha256:' or 'SHA256 Fingerprint=' prefix) to
    64 lower-case hex digits. Raises TlsError for anything else: a SHA-1 or MD5 fingerprint is refused."""
    t = str(text or "").strip()
    t = re.sub(r"^(sha-?256)\s*(fingerprint)?\s*[:=]\s*", "", t, flags=re.I)
    t = re.sub(r"[\s:]", "", t).lower()
    if not re.fullmatch(r"[0-9a-f]{64}", t):
        raise TlsError("a certificate fingerprint is the SHA-256 of the certificate: 64 hex digits (maluctl gateway status prints it)")
    return t


def describe(path, now=None):
    """What a certificate file says: fingerprint, subject, issuer, self_signed, names, not_after (UTC ISO), days_left."""
    pem = first_pem(path)
    try:
        out = subprocess.run(["openssl", "x509", "-noout", "-enddate", "-subject", "-issuer", "-ext", "subjectAltName", "-nameopt", "RFC2253"],
                             input=pem, capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.TimeoutExpired) as e:
        raise TlsError(f"openssl: {e}")
    m = re.search(r"notAfter=(.+)", out)
    if not m:
        raise TlsError(f"{path}: not a readable certificate")
    end = time.mktime(time.strptime(m.group(1).strip(), "%b %d %H:%M:%S %Y %Z")) - time.timezone
    subject = (re.search(r"^subject=(.*)$", out, re.M) or [None, ""])[1].strip()
    issuer = (re.search(r"^issuer=(.*)$", out, re.M) or [None, ""])[1].strip()
    names = [n.strip().replace("IP Address:", "IP:") for line in out.splitlines() if "DNS:" in line or "IP Address:" in line for n in line.split(",")]
    return {"fingerprint": fingerprint(pem), "subject": subject, "issuer": issuer, "self_signed": bool(subject) and subject == issuer,
            "names": names, "not_after": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(end)),
            "days_left": int((end - (now or time.time())) // 86400)}


def check_pair(cert, key):
    """The certificate and the key belong together and load as a server pair. Raises TlsError."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    try:
        ctx.load_cert_chain(cert, key)
    except (ssl.SSLError, OSError, ValueError) as e:
        raise TlsError(f"the certificate and the key do not load as a pair: {getattr(e, 'reason', None) or e}")
    return True


def server_context(cert, key, min_version="1.2"):
    """A server context: TLS 1.2 at least (1.3 preferred by the library), the pair loaded."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3 if str(min_version) in ("1.3", "TLSv1.3") else ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(cert, key)
    return ctx


def client_context(ca_pem=None):
    """A client context that verifies the server's name against these authorities (PEM text), or the system's when
    none is given. A self-signed server certificate is its own authority."""
    ctx = ssl.create_default_context()
    if ca_pem:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.load_verify_locations(cadata=ca_pem)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    return ctx
