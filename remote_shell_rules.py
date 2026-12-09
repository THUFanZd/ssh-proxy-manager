import base64
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path


BEGIN = b"# >>> SSH Proxy Manager >>>"
END = b"# <<< SSH Proxy Manager <<<"
METADATA = re.compile(rb"# proxy-manager port=(\d+) codex=([01]) antigravity=([01])")
PROXY_ASSIGNMENT = re.compile(rb"^\s*(?:(?:export|typeset(?:\s+-x)?)\s+)?(?:https?_proxy|all_proxy)\s*=", re.I)
PORT_ADDRESS = re.compile(rb"(?:127\.0\.0\.1|localhost):(\d+)", re.I)


class ConfigConflict(Exception):
    pass


def managed_block(port, codex, antigravity):
    checks = []
    if codex:
        checks.append(b'[ -n "${CODEX_REMOTE_PAYLOAD:-}" ]')
    if antigravity:
        checks.append(b'[ "${ANTIGRAVITY_RESOLVING_ENVIRONMENT:-}" = 1 ]')
    lines = [
        BEGIN,
        b"# proxy-manager port=%d codex=%d antigravity=%d" % (port, codex, antigravity),
    ]
    if checks:
        address = b"http://127.0.0.1:%d" % port
        lines.extend([
            b"if { " + b" || ".join(checks) + b"; } &&",
            b"   command -v ss >/dev/null 2>&1 &&",
            b"   ss -Hltn 'sport = :%d' 2>/dev/null |" % port,
            b"""   awk '$4 == "127.0.0.1:%d" { found=1 } END { exit !found }'; then""" % port,
            b"    export HTTP_PROXY='%s' HTTPS_PROXY='%s'" % (address, address),
            b"    export http_proxy='%s' https_proxy='%s'" % (address, address),
            b"fi",
        ])
    lines.append(END)
    return b"\n".join(lines) + b"\n"


def split_managed_block(content):
    if BEGIN not in content and END not in content:
        return content, None, None
    if content.count(BEGIN) != 1 or content.count(END) != 1:
        raise ConfigConflict("There are duplicate or incomplete proxy manager markers.")
    block = re.search(
        rb"(?m)^" + re.escape(BEGIN) + rb"\n.*?^" + re.escape(END) + rb"\n?",
        content,
        flags=re.S,
    )
    if not block:
        raise ConfigConflict("The proxy manager markers have an unexpected format.")
    metadata = METADATA.fullmatch(block.group().splitlines()[1])
    if not metadata:
        raise ConfigConflict("The managed proxy settings have been edited manually.")
    port, codex, antigravity = map(int, metadata.groups())
    if block.group() != managed_block(port, bool(codex), bool(antigravity)):
        raise ConfigConflict("The managed proxy block has been edited manually.")
    return content[:block.start()] + content[block.end():], (port, bool(codex), bool(antigravity)), block.span()


def read_owned_file(path):
    if path.is_symlink():
        raise ConfigConflict(f"{path.name} is a symlink. Configure its startup rules manually.")
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return b"", None
    with os.fdopen(descriptor, "rb") as stream:
        metadata = os.fstat(stream.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.getuid():
            raise ConfigConflict(f"{path.name} is not a regular file owned by the SSH user.")
        return stream.read(), metadata


def startup_files(home, shell):
    if shell == "bash":
        login_names = (".bash_profile", ".bash_login", ".profile")
        login_file = next((home / name for name in login_names if (home / name).is_file()), None)
        return home / ".bashrc", [login_file] if login_file else []
    if shell == "zsh":
        root = Path(os.environ.get("ZDOTDIR") or home).resolve()
        if root != home and home not in root.parents:
            raise ConfigConflict("ZDOTDIR is outside the SSH user's home directory.")
        return root / ".zshrc", [root / name for name in (".zshenv", ".zprofile", ".zlogin")]
    raise ConfigConflict(f"Only Bash and Zsh startup files are supported. Detected: {shell or 'unknown'}.")


def loopback_assignments(content, ports):
    return any(
        PROXY_ASSIGNMENT.match(line)
        and any(int(match.group(1)) in ports for match in PORT_ADDRESS.finditer(line))
        for line in content.splitlines()
    )


def bash_login_startup(home, login_files):
    files = list(login_files)
    seen = set()
    sources_bashrc = False
    while files:
        login_file = files.pop()
        if login_file in seen or not login_file.is_file():
            continue
        seen.add(login_file)
        content = login_file.read_bytes()
        for name in (".bashrc", ".profile", ".bash_profile", ".bash_login"):
            source = (
                rb"(?m)^[ \t]*(?:\.|source)[ \t]+[^\r\n#;]*"
                + re.escape(name.encode("ascii"))
                + rb"""(?:["']|[ \t;\r]|$)"""
            )
            if re.search(source, content):
                if name == ".bashrc":
                    sources_bashrc = True
                else:
                    files.append(home / name)
    return sorted(seen), sources_bashrc


def write_checked(path, old_content, metadata, new_content, shell):
    syntax = subprocess.run(
        [shell, "-n", "-s"], input=new_content, capture_output=True, timeout=5, check=False
    )
    if syntax.returncode:
        raise ConfigConflict(f"{path.name} failed the {Path(shell).name} syntax check.")

    current, current_metadata = read_owned_file(path)
    if current != old_content or bool(current_metadata) != bool(metadata):
        raise ConfigConflict(f"{path.name} changed while the tool was reading it. Apply again.")

    backup = None
    if metadata:
        suffix = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
        backup = path.with_name(f"{path.name}.before-ssh-proxy-manager-{suffix}")
        descriptor = os.open(backup, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(old_content)

    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".ssh-proxy-manager-", delete=False) as stream:
        os.fchmod(stream.fileno(), stat.S_IMODE(metadata.st_mode) if metadata else 0o600)
        if metadata and os.fstat(stream.fileno()).st_gid != metadata.st_gid:
            os.fchown(stream.fileno(), -1, metadata.st_gid)
        stream.write(new_content)
        stream.flush()
        os.fsync(stream.fileno())
        candidate = Path(stream.name)
    current, current_metadata = read_owned_file(path)
    if current != old_content or bool(current_metadata) != bool(metadata):
        raise ConfigConflict(f"{path.name} changed concurrently. The new copy is at {candidate.name}.")
    os.replace(candidate, path)
    return str(backup) if backup else None


def result(status, message, **updates):
    return {
        "Status": status,
        "Message": message,
        "Scope": "Unknown",
        "Codex": None,
        "Antigravity": None,
        "RemotePort": None,
        "Changed": False,
        "RemoteFile": None,
        "Backup": None,
        **updates,
    }


def app_scope(codex, antigravity):
    apps = [name for enabled, name in ((codex, "Codex"), (antigravity, "Antigravity")) if enabled]
    if not apps:
        return "Unconfigured", "No selected service uses the tunnel."
    return "SelectedServices", " and ".join(apps) + " select the tunnel when it is listening."


def run(request):
    home = Path.home().resolve()
    shell_path = os.environ.get("SHELL", "")
    shell_name = Path(shell_path).name
    rc, other_files = startup_files(home, shell_name)
    action = request["action"]
    if action not in {"read", "write"}:
        raise ConfigConflict("Unknown startup rules action.")
    port = int(request["remote_port"])
    if not 1024 <= port <= 65535:
        raise ConfigConflict("Remote port must be between 1024 and 65535.")

    original, metadata = read_owned_file(rc)
    unmanaged, settings, span = split_managed_block(original)
    if shell_name == "bash":
        other_files, bashrc_sourced = bash_login_startup(home, other_files)
    ports_to_check = {port}
    if settings:
        ports_to_check.add(settings[0])
    conflicts = [
        path.name
        for path in other_files
        if path.is_file() and loopback_assignments(path.read_bytes(), ports_to_check)
    ]
    if loopback_assignments(unmanaged, ports_to_check):
        conflicts.insert(0, rc.name)
    codex_env = home / ".codex" / ".env"
    codex_settings = codex_env.read_bytes() if codex_env.is_file() else b""
    if loopback_assignments(codex_settings, ports_to_check):
        conflicts.append("~/.codex/.env")
    if conflicts:
        return result(
            "Conflict" if settings or action == "write" else "Unknown",
            "Separate startup settings use a tunnel port: " + ", ".join(conflicts) + ".",
            RemotePort=settings[0] if settings else port, RemoteFile=rc.name,
        )

    if action == "read":
        if settings:
            configured_port, codex, antigravity = settings
            if (codex or antigravity) and shell_name == "bash" and not bashrc_sourced:
                return result(
                    "Conflict", "The Bash login file does not appear to source ~/.bashrc.",
                    RemotePort=configured_port, RemoteFile=rc.name,
                )
            if codex and any(PROXY_ASSIGNMENT.match(line) for line in codex_settings.splitlines()):
                return result(
                    "Conflict", "~/.codex/.env sets a proxy that may override the configured Codex startup rule.",
                    RemotePort=configured_port, RemoteFile=rc.name,
                )
            scope, detail = app_scope(codex, antigravity)
            return result("Configured", f"{rc.name}: {detail}", Scope=scope, Codex=codex,
                          Antigravity=antigravity, RemotePort=configured_port, RemoteFile=rc.name)
        return result("NotConfigured", f"No managed startup rule is configured in {rc.name}.",
                      Scope="Unconfigured", Codex=False, Antigravity=False, RemoteFile=rc.name)

    codex = bool(request["codex"])
    antigravity = bool(request["antigravity"])
    if (codex or antigravity) and shell_name == "bash" and not bashrc_sourced:
        raise ConfigConflict("The Bash login file does not appear to source ~/.bashrc. Source it from your login file before applying the service rules.")
    if codex and any(PROXY_ASSIGNMENT.match(line) for line in codex_settings.splitlines()):
        raise ConfigConflict("~/.codex/.env sets a proxy for Codex. Review it before enabling the managed rule.")

    block = managed_block(port, codex, antigravity)
    if span:
        new_content = original[:span[0]] + block + original[span[1]:]
    else:
        if unmanaged and not unmanaged.endswith(b"\n"):
            unmanaged += b"\n"
        new_content = unmanaged + block

    changed = new_content != original
    backup = write_checked(rc, original, metadata, new_content, shell_path) if changed else None
    if changed:
        message = f"Startup rules saved in {rc.name}. Restart the affected apps to use them."
        if backup:
            message += f" Backup: {backup}"
    else:
        message = f"Startup rules in {rc.name} are already up to date."
    scope, detail = app_scope(codex, antigravity)
    return result("Configured", f"{message} {detail}", Scope=scope, Codex=codex, Antigravity=antigravity, RemotePort=port,
                  Changed=changed, RemoteFile=rc.name, Backup=backup)


if __name__ == "__main__":
    try:
        response = run(json.loads(base64.b64decode(sys.argv[1])))
    except ConfigConflict as exc:
        response = result("Conflict", str(exc))
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        response = result("Error", str(exc))
    print("SSH_PROXY_MANAGER_RESULT=" + json.dumps(response), flush=True)
