"""Install the dashboard WebSocket proxy and the Nginx log rotation timer."""

import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile


SITE = Path("/etc/nginx/sites-enabled/pekaway1").resolve(strict=True)
HTTP_MAP = Path("/etc/nginx/conf.d/vanpi-websocket.conf")
LOGS = Path("/etc/logrotate.d/nginx")
UNIT = "vanpi-nginx-logrotate"
SERVICE = Path(f"/etc/systemd/system/{UNIT}.service")
TIMER = Path(f"/etc/systemd/system/{UNIT}.timer")
PROXY = r"(?m)^([ \t]*)proxy_pass http://127\.0\.0\.1:1880/ui/;[ \t]*$"


def run(*args):
    subprocess.run(args, check=True, timeout=30)


def read(path):
    if path.exists():
        info = path.stat()
        if not stat.S_ISREG(info.st_mode):
            raise ValueError(f"Expected a regular file at {path}")
        return (path.read_bytes(), stat.S_IMODE(info.st_mode), info.st_uid, info.st_gid)
    return None


def write(path, saved):
    if saved is None:
        path.unlink(missing_ok=True)
        return
    contents, mode, owner, group = saved
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f".{path.name}.", delete=False) as tmp:
        staged = Path(tmp.name)
        try:
            tmp.write(contents)
            tmp.flush()
            os.fchown(tmp.fileno(), owner, group)
            os.fchmod(tmp.fileno(), mode)
            os.fsync(tmp.fileno())
            os.replace(staged, path)
        finally:
            staged.unlink(missing_ok=True)


def proxy_headers(contents):
    matches = list(re.finditer(PROXY, contents))
    if len(matches) != 2:
        raise ValueError(f"Expected two dashboard proxy locations in {SITE}")
    for match in reversed(matches):
        indent = match.group(1)
        addition = "".join("\n" + indent + line for line in (
            "proxy_http_version 1.1;",
            "proxy_set_header Upgrade $http_upgrade;",
            "proxy_set_header Connection $vanpi_connection_upgrade;",
        ))
        end = match.end()
        if contents.startswith(addition, end):
            continue
        block_start = contents.rfind("{", 0, match.start())
        block_end = contents.find("}", end)
        if block_start < 0 or block_end < 0 or re.search(
            r"(?m)^\s*(?:proxy_http_version|proxy_set_header\s+(?:Upgrade|Connection))\b",
            contents[block_start:block_end], re.IGNORECASE,
        ):
            raise ValueError(f"Dashboard proxy headers in {SITE} need a manual merge")
        contents = contents[:end] + addition + contents[end:]
    return contents


def rotate_config(contents):
    contents, rotations = re.subn(r"(?m)^([ \t]*)rotate[ \t]+\d+[ \t]*$", r"\g<1>rotate 3", contents)
    if rotations != 1:
        raise ValueError(f"Expected one rotation count in {LOGS}")
    if re.search(r"(?m)^\s*maxsize\s+", contents):
        return re.sub(r"(?m)^([ \t]*)maxsize[ \t]+\S+[ \t]*$", r"\g<1>maxsize 10M", contents)
    contents, schedule = re.subn(r"(?m)^([ \t]*)daily[ \t]*$", r"\g<0>\n\g<1>maxsize 10M", contents)
    if schedule != 1:
        raise ValueError(f"Expected one daily log rule in {LOGS}")
    return contents


def main():
    if os.geteuid() != 0:
        raise SystemExit("Run this installer as root.")
    originals = {path: read(path) for path in (SITE, HTTP_MAP, LOGS, SERVICE, TIMER)}
    contents = {
        SITE: proxy_headers(originals[SITE][0].decode()),
        HTTP_MAP: "map $http_upgrade $vanpi_connection_upgrade {\n    default upgrade;\n    '' close;\n}\n",
        LOGS: rotate_config(originals[LOGS][0].decode()),
        SERVICE: "[Unit]\nDescription=Rotate VanPi Nginx logs\n\n[Service]\nType=oneshot\n"
                 "ExecStart=/usr/sbin/logrotate --wait-for-state-lock /etc/logrotate.d/nginx\n",
        TIMER: f"[Unit]\nDescription=Check VanPi Nginx log size every 15 minutes\n\n[Timer]\n"
               f"OnCalendar=*-*-* *:07/15:00\nAccuracySec=30s\nPersistent=true\nUnit={UNIT}.service\n\n"
               "[Install]\nWantedBy=timers.target\n",
    }
    changes = {path: (value.encode(), *(originals[path][1:] if originals[path] else (0o644, 0, 0)))
               for path, value in contents.items()}
    changes = {path: entry for path, entry in changes.items() if entry != originals[path]}
    enabled = subprocess.run(["systemctl", "is-enabled", "--quiet", TIMER.name],
                             stderr=subprocess.DEVNULL).returncode == 0
    running = subprocess.run(["systemctl", "is-active", "--quiet", "nginx.service"]).returncode == 0
    reloaded = False
    try:
        for path, entry in changes.items():
            write(path, entry)
        run("/usr/sbin/nginx", "-t")
        run("/usr/sbin/logrotate", "--wait-for-state-lock", "-d", str(LOGS))
        run("systemd-analyze", "verify", str(SERVICE), str(TIMER))
        if running and (SITE in changes or HTTP_MAP in changes):
            run("systemctl", "reload", "nginx.service")
            reloaded = True
        run("systemctl", "daemon-reload")
        run("systemctl", "enable", "--now", TIMER.name)
    except Exception:
        if not enabled:
            subprocess.run(["systemctl", "disable", "--now", TIMER.name], check=False)
        for path in changes:
            write(path, originals[path])
        subprocess.run(["systemctl", "daemon-reload"], check=False)
        if reloaded:
            subprocess.run(["systemctl", "reload", "nginx.service"], check=False)
        raise


if __name__ == "__main__":
    main()
