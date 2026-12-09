"""maluctl database-setup: make this MaluOS server the database server of an office (the plugin maluos-dbserver-setup,
vendored from github.com/maludb/maluos-dbserver-setup).

  maluctl database-setup [run]          install Claude Code for you if missing (Anthropic's native installer,
                                        ~/.local/bin/claude), then start it with the plugin loaded and
                                        /dbserver-setup running. As the operator, not as root.
  maluctl database-setup shell          Claude Code with the plugin loaded, no skill started
  maluctl database-setup status         the state, readable, without Claude (scripts/preflight.py --human)
  maluctl database-setup check          the completion report and the verification, without Claude
                                        (scripts/preflight.py --report, scripts/verify.py); exit 1 when not ready
  maluctl database-setup configure [--show | --check … | --apply …]
                                        the role, who may connect, the names in the certificate
                                        (scripts/configure.py; --help there for the arguments)
  maluctl database-setup provision      first boot again for the edited configuration (scripts/provision.sh)
  maluctl database-setup verify         the path an office takes, proven on this host (scripts/verify.py)
  maluctl database-setup export [DIR]   the files for the office's operator (scripts/export.sh; /root/db-export)
  maluctl database-setup roles [--fix]  superuser logins an earlier first boot made for this host's accounts
                                        (scripts/roles.py; provision runs --fix)
  maluctl database-setup connect …      the connection instructions for another server (scripts/handoff.py;
                                        --kernel ADDRESS | --app ADDRESS, --operator NAME, --write)

Without Claude, the whole setup is four commands:

  maluctl database-setup configure --apply --clients 192.168.100.20 --names db-1.example.lan
  maluctl database-setup provision
  maluctl database-setup verify
  maluctl database-setup export

The plugin is /usr/share/maluos/claude-plugins/maluos-dbserver-setup; its sudoers rule lets members of sudo
run its scripts as root without a password.
"""
import os, pwd, shutil, subprocess, sys

ROOT = os.environ.get("MALUOS_DATABASE_SETUP_ROOT", "/usr/share/maluos/claude-plugins/maluos-dbserver-setup")
INSTALLER = "https://claude.ai/install.sh"
PATH_MARK = "# added by maluctl database-setup: Claude Code lives in ~/.local/bin"


def home():
    return os.environ.get("HOME") or pwd.getpwuid(os.getuid()).pw_dir


def claude_path():
    return shutil.which("claude", path=os.environ.get("PATH", "") + ":" + os.path.join(home(), ".local", "bin"))


def ensure_on_path():
    """Anthropic's installer puts claude in ~/.local/bin, which a shell opened before the install does not search."""
    local = os.path.join(home(), ".local", "bin")
    if local in os.environ.get("PATH", "").split(":"):
        return
    rc = os.path.join(home(), ".bashrc")
    try:
        text = open(rc).read() if os.path.exists(rc) else ""
        if "Claude Code lives in ~/.local/bin" not in text:
            with open(rc, "a") as f:
                f.write(f'\n{PATH_MARK}\ncase ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH" ;; esac\n')
    except OSError as e:
        print(f"(could not add ~/.local/bin to {rc}: {e})", file=sys.stderr)
    print("Note: `claude` is installed in ~/.local/bin, which this shell does not search yet. A new terminal finds it;\n"
          "      `maluctl database-setup` always finds it.", flush=True)


def ensure_claude():
    if os.geteuid() == 0:
        sys.exit("maluctl database-setup: run this as the operator account (maluos), not as root; the plugin's scripts elevate themselves")
    c = claude_path()
    if not c:
        print(f"Claude Code is not installed for {pwd.getpwuid(os.getuid()).pw_name}; installing with Anthropic's native installer ({INSTALLER}) ...", flush=True)
        r = subprocess.run(["bash", "-c", f"curl -fsSL {INSTALLER} | bash"], env=dict(os.environ, HOME=home()))
        if r.returncode != 0:
            sys.exit("the Claude Code installer failed; see its output above (this server needs to reach claude.ai).\n"
                     "Without Claude the setup is four commands: maluctl database-setup --help")
        c = claude_path()
        if not c:
            sys.exit("claude is not on PATH after the install; add ~/.local/bin to PATH and run again")
    ensure_on_path()
    return c


def as_root(cmd):
    if os.geteuid() == 0:
        return subprocess.call(cmd)
    if subprocess.call(["sudo", "-n", "true"], stderr=subprocess.DEVNULL) == 0:
        return subprocess.call(["sudo", "-n", *cmd])
    return subprocess.call(["sudo", *cmd])              # the operator's own terminal answers the prompt


def main(args):
    if not os.path.isdir(ROOT):
        print(f"the plugin is not installed at {ROOT} (apt install maluos-database-setup)", file=sys.stderr); return 1
    if args and args[0] in ("-h", "--help", "help"):
        print(__doc__); return 0
    verb, rest = (args[0] if args else "run"), args[1:]
    s = lambda name: os.path.join(ROOT, "scripts", name)
    if verb in ("run", "shell"):
        c = ensure_claude()
        os.environ["PATH"] = os.environ.get("PATH", "") + ":" + os.path.join(home(), ".local", "bin")
        os.execv(c, [c, "--plugin-dir", ROOT] + ([] if verb == "shell" else [rest[0] if rest else "/dbserver-setup"]))
    if verb == "status":
        return as_root([s("preflight.py"), "--human"])
    if verb == "check":
        a = as_root([s("preflight.py"), "--report"])
        print()
        b = as_root([s("verify.py")])
        return 1 if (a or b) else 0
    if verb == "configure":
        return as_root([s("configure.py"), *(rest or ["--show"])])
    if verb == "provision":
        return as_root([s("provision.sh"), *rest])
    if verb == "verify":
        return as_root([s("verify.py")])
    if verb == "export":
        return as_root([s("export.sh"), *rest])
    if verb == "roles":
        return as_root([s("roles.py"), *(rest or ["--check"])])
    if verb == "connect":
        return as_root([s("handoff.py"), *rest])
    print(__doc__); return 2
