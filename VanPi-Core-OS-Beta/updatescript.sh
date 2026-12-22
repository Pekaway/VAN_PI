#!/bin/bash
# Update an existing VanPi installation. Run as pi, with passwordless sudo.
# Dashboard entry point: bash updatescript.sh node-red-auto-update
# Keep this file self-contained: the dashboard downloads only this script.

set -Eeuo pipefail
umask 022

Version='v2.1.3'
NSPanelVersion='0.0.1'
TouchdisplayVersion='2.1.1'
Server='https://raw.githubusercontent.com/Pekaway/VAN_PI/main/VanPi-Core-OS-Beta/'
LfsServerFiles='https://media.githubusercontent.com/media/Pekaway/VAN_PI/main/VanPi-Core-OS-Beta/'
PekawayDir="$HOME/pekaway"
NodeRedDir="$HOME/.node-red"
Progress='/var/log/pekaway-update_progress.log'
MIN_KERNEL_VERSION='6.1'
MIN_PYTHON_VERSION='3.11'
MIN_LOG_FREE_KIB=16384
currentStep=0
steps=14
AutoUpdate=false
NodeRedWasActive=false
NodeRedStopped=false
UpdateComplete=false
StageDir=''
BackupDir=''
LOG_FILE=''
StatusStarted=false
NginxTimerWasActive=''
WifiAlternativeMode=''
WifiAlternativeValue=''
declare -a WifiAlternativesAdded=()
declare -a ChangedTargets=()
declare -a PackageFailures=()
declare -A BackedUp=()
PythonFiles=(
    data/ads_py/simplelevel.py data/ads_py/web2.py data/ds18b20_py/ds18b20.py
    data/ble_py/bleBms.py data/ble_py/bleJBD.py data/ble_py/bleMppt.py
    data/ble_py/bleRuuvi.py data/ble_py/bleShunt.py data/ble_py/SetEsp32shunt.py
    data/ble_py/ble_publish.py data/ble_py/ble_connection_priority.py
    data/ble_py/pu_ble_mqtt.py data/ble_py/jbd_bms_reader2.py
    data/gpio/gpio27.py data/gpio/gpio27off.py
    data/mpu_py/mpuAngle.py data/bmi270_project/bmiAngle.py)

die() { echo "Error: $*" >&2; exit 1; }
warn() { echo "Warning: $*" >&2; }

record_package_failure() {
    local message=$1
    PackageFailures+=("$message")
    if ! printf '%s\n' "$message" >> "$BackupDir/package-failures.log"; then
        warn 'Could not write the package warnings file; keeping warnings in memory.'
    fi
    warn "$message; the update will continue."
}

report_package_failures() {
    local line
    if (( ${#PackageFailures[@]} > 0 )); then
        echo 'Package installation and runtime warnings:'
        for line in "${PackageFailures[@]}"; do
            printf '  - %s\n' "$line"
        done
        echo "Warning file, if writable: $BackupDir/package-failures.log; full output: $LOG_FILE"
    fi
}

write_progress() {
    local message=$1 fallback="$BackupDir/update-progress.log"
    if printf '%s\n' "$message" | sudo -n tee "$Progress"; then
        return 0
    fi
    if [[ $Progress == "$fallback" ]]; then
        warn "Could not write progress to $fallback; continuing without a progress file."
        return 0
    fi
    warn "Could not write progress to $Progress; using $fallback. Dashboard progress may be unavailable."
    Progress=$fallback
    if ! printf '%s\n' "$message" | sudo -n tee "$Progress"; then
        warn "Could not write progress to $fallback; continuing without a progress file."
    fi
    return 0
}

show_progress() {
    currentStep=$((currentStep + 1))
    write_progress "Step $currentStep/$steps: $1"
    update_web_status running "$1"
}

update_web_status() {
    [[ $StatusStarted == true ]] || return 0
    python3 "$BackupDir/update-status.py" write "$BackupDir" "$Version" "$currentStep" "$steps" "$1" "$2" ||
        warn 'Could not refresh the update status page.'
}

write_status_server() {
    cat <<'VANPI_STATUS_PY'
#!/usr/bin/env python3
"""Serve one update's progress and log independently of Node-RED."""

import json
import os
from pathlib import Path
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


PAGE = """<!doctype html>
<html lang="de"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>VAN PI Update</title>
<style>
body{margin:0;background:#101918;color:#e4eeeb;font:16px system-ui,sans-serif}
main{max-width:1000px;margin:40px auto;padding:0 24px}h1{font-size:30px}
progress{width:100%;height:12px;accent-color:#69d8ad}#status{font-size:20px}
ol{padding-left:24px;line-height:1.8}pre{background:#07100f;padding:20px;
height:40vh;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;font-size:13px}
a{color:#91e7c4}#dashboard{display:block;width:fit-content;background:#91e7c4;
color:#07100f;text-decoration:none;padding:14px 22px;border-radius:6px;margin:28px 0}
[hidden]{display:none!important}.muted{color:#a1b7b0}#dashboard:disabled{opacity:.55;cursor:not-allowed}
</style><main><h1>VAN PI Update <span id="version"></span></h1>
<p id="status" role="status">Status wird geladen …</p><progress id="progress" value="0" max="14"></progress>
<ol id="steps"></ol><p id="connection" class="muted"></p>
<h2>Protokoll</h2><a href="/log" download="vanpi-update.log">Logdatei herunterladen</a>
<pre id="log" tabindex="0"></pre><button id="dashboard" type="button" hidden disabled>Zur&#252;ck zum Node-RED-Dashboard (60 s)</button></main>
<script>
const text=(id,value)=>document.getElementById(id).textContent=value;
let rebootTimer=null,dashboardTarget='';
function startDashboardCountdown(rebootAt){
 const button=document.getElementById('dashboard');
 if(rebootTimer)return;
 const tick=()=>{
  const remaining=Math.max(0,Math.ceil(rebootAt-Date.now()/1000));
  button.textContent=remaining?`Zurück zum Node-RED-Dashboard (${remaining} s)`:'Zurück zum Node-RED-Dashboard';
  button.disabled=remaining>0;
  if(remaining===0)clearInterval(rebootTimer);
 };
 button.onclick=()=>{if(!button.disabled)location.assign(dashboardTarget);};
 tick();rebootTimer=setInterval(tick,250);
}
async function poll(){
 try{
  const response=await fetch('/api/status',{cache:'no-store'});
  if(!response.ok)throw Error();
  const state=await response.json();
  text('version',state.version);text('status',state.message);
  const bar=document.getElementById('progress');bar.max=state.total;bar.value=state.step;
  document.getElementById('steps').replaceChildren(...state.history.map(step=>{
   const item=document.createElement('li');item.textContent=step;return item;
  }));
  const log=document.getElementById('log'),bottom=log.scrollHeight-log.scrollTop-log.clientHeight<50;
  log.textContent=state.log;if(bottom)log.scrollTop=log.scrollHeight;
  text('connection',state.result==='running'?'Wird alle zwei Sekunden aktualisiert.':
   state.result==='success'?'Update abgeschlossen. Automatischer Neustart läuft.':'Details stehen im Protokoll.');
  const link=document.getElementById('dashboard');link.hidden=state.result!=='success';
  const target=new URL(location.href);target.port='1880';target.pathname='/ui';target.search='';target.hash='';
  dashboardTarget=target.href;if(state.result==='success')startDashboardCountdown(state.reboot_at);
 }catch{ text('connection','Verbindung unterbrochen. Der Status wird erneut abgefragt.'); }
 setTimeout(poll,2000);
}poll();
</script></html>"""


def write_state(directory, version, step, total, result, message):
    state_file = directory / "status.json"
    previous = json.loads(state_file.read_text(encoding="utf-8")) if state_file.exists() else {}
    history = previous.get("history", [])
    if result == "running" and step > previous.get("step", 0):
        history.append(message)
    state = dict(version=version, step=step, total=total, result=result,
                 message=message, history=history, updated=time.time())
    if result == "success":
        state["reboot_at"] = time.time() + 60
    temporary = directory / "status.json.tmp"
    temporary.write_text(json.dumps(state), encoding="utf-8")
    temporary.replace(state_file)


def serve(directory, port):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            route = self.path.split("?", 1)[0]
            if route == "/":
                data, kind = PAGE.encode("utf-8"), "text/html; charset=utf-8"
            elif route == "/api/status":
                state = json.loads((directory / "status.json").read_text(encoding="utf-8"))
                with (directory / "update.log").open("rb") as log:
                    log.seek(max(0, os.fstat(log.fileno()).st_size - 131072))
                    state["log"] = log.read().decode("utf-8", errors="replace")
                data, kind = json.dumps(state).encode(), "application/json; charset=utf-8"
            elif route == "/log":
                with (directory / "update.log").open("rb") as log:
                    length = os.fstat(log.fileno()).st_size
                    self.headers_for("text/plain; charset=utf-8", length)
                    # Bound the response to the size advertised while the log grows.
                    while length:
                        chunk = log.read(min(length, 65536))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        length -= len(chunk)
                return
            else:
                self.send_error(404)
                return
            self.headers_for(kind, len(data))
            self.wfile.write(data)

        def headers_for(self, kind, length):
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(length))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy",
                             "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'")
            self.end_headers()

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(("0.0.0.0", port), Handler) as server:
        (directory / "status-ready").touch()
        server.serve_forever()


if __name__ == "__main__":
    mode, folder, *arguments = sys.argv[1:]
    folder = Path(folder)
    if mode == "write":
        version, step, total, result, message = arguments
        write_state(folder, version, int(step), int(total), result, message)
    elif mode == "serve":
        serve(folder, int(arguments[0]))

VANPI_STATUS_PY
}

start_status_page() {
    write_status_server > "$BackupDir/update-status.py"
    python3 "$BackupDir/update-status.py" write "$BackupDir" "$Version" 0 "$steps" running 'Update wird vorbereitet'
    sudo -n systemctl stop vanpi-update-status.service 2>/dev/null || true
    sudo -n systemctl reset-failed vanpi-update-status.service 2>/dev/null || true
    sudo -n systemd-run --quiet --collect --unit=vanpi-update-status --property=Type=exec \
        --property=RuntimeMaxSec=86400 --uid="$(id -u)" --gid="$(id -g)" \
        /usr/bin/python3 "$BackupDir/update-status.py" serve "$BackupDir" 18833
    local attempt
    for attempt in {1..30}; do
        if [[ -f $BackupDir/status-ready ]]; then
            StatusStarted=true
            echo 'Update status is available at http://<Pi-IP>:18833'
            return 0
        fi
        sleep 0.1
    done
    die 'Could not start the update status page on port 18833.'
}

snapshot_user_data() {
    node - "$NodeRedDir" "$PekawayDir" > "$BackupDir/snapshot-paths" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const [userDir, dataDir] = process.argv.slice(2);
const settings = require(path.join(userDir, 'settings.js'));
const roots = new Set([userDir, dataDir]);
for (const store of Object.values(settings.contextStorage || {})) {
    if (store?.module === 'localfilesystem') {
        roots.add(path.resolve(path.dirname(userDir), store.config?.dir || userDir, store.config?.base || 'context'));
    }
}
for (const root of roots) {
    if (fs.existsSync(root)) process.stdout.write(root.replace(/^\//, '') + '\0');
}
JS
    sudo -n tar -C / --exclude='node_modules' --exclude='nrbackups' --exclude='pkwUpdate' \
        --exclude='.update-*' --exclude='.update.lock' \
        -czf "$BackupDir/user-data.tar.gz.partial" --null -T "$BackupDir/snapshot-paths"
    sudo -n tar -tzf "$BackupDir/user-data.tar.gz.partial" >/dev/null
    sudo -n mv -- "$BackupDir/user-data.tar.gz.partial" "$BackupDir/user-data.tar.gz"
    echo "User data and Node-RED context saved in $BackupDir/user-data.tar.gz"
}

log_free_kib() {
    LC_ALL=C df -Pk -- "$1" | awk 'NR == 2 {print $4}'
}

prepare_log_storage() {
    local log_dir=$1 free file relative destination log_dev backup_dev
    echo "Preparing log storage at $log_dir before starting the update."
    # Vacuum archived journals only; never truncate active binary journal files.
    if command -v journalctl >/dev/null 2>&1; then
        sudo -n journalctl --vacuum-size=32M || warn 'Could not vacuum archived journals.'
        # Even on a full filesystem, rotation may succeed and make the former
        # active journal eligible for vacuuming. Failure is non-fatal.
        sudo -n journalctl --rotate || warn 'Could not rotate the journal.'
        sudo -n journalctl --vacuum-size=32M || warn 'Could not vacuum rotated journals.'
    fi
    free=$(log_free_kib "$log_dir") || free=0
    [[ $free =~ ^[0-9]+$ ]] || free=0
    if (( free < MIN_LOG_FREE_KIB )); then
        echo "Log filesystem has ${free} KiB free; looking for large text logs to preserve and clear."
        log_dev=$(stat -c %d -- "$log_dir") || log_dev=''
        backup_dev=$(stat -c %d -- "$BackupDir") || backup_dev=''
        if [[ -n $log_dev && -n $backup_dev && $log_dev != "$backup_dev" ]]; then
            while IFS= read -r -d '' file; do
                relative=${file#"$log_dir"/}
                destination="$BackupDir/log-recovery/$relative"
                if sudo -n mkdir -p -- "$(dirname "$destination")" && \
                   sudo -n cp -p -- "$file" "$destination" && \
                   sudo -n truncate -s 0 -- "$file"; then
                    echo "Saved and cleared $file (backup: $destination)."
                else
                    warn "Could not preserve and clear $file."
                fi
                free=$(log_free_kib "$log_dir") || free=0
                [[ $free =~ ^[0-9]+$ ]] || free=0
                (( free < MIN_LOG_FREE_KIB )) || break
            done < <(sudo -n find "$log_dir" -xdev -type f -size +1M \
                ! -path "$log_dir/journal/*" \
                \( -name '*.log' -o -name '*.log.1' -o -name 'syslog' -o -name 'syslog.1' \) -print0)
        else
            warn 'Log backup is not on a separate filesystem; skipping text-log clearing.'
        fi
    fi
    free=$(log_free_kib "$log_dir") || free=0
    [[ $free =~ ^[0-9]+$ ]] || free=0
    if (( free >= MIN_LOG_FREE_KIB )); then
        if [[ -x /usr/sbin/logrotate && -f /etc/logrotate.conf ]]; then
            sudo -n /usr/sbin/logrotate -f /etc/logrotate.conf || warn 'Log rotation did not complete; see the maintenance log.'
        else
            warn 'logrotate or its configuration is unavailable.'
        fi
    else
        warn "Log filesystem still has only ${free} KiB free; update logs will also be stored in the backup directory."
    fi
    echo "Log storage preparation finished; $(log_free_kib "$log_dir" || echo unknown) KiB free."
}

normalize_version() {
    local value=${1//$'\r'/}
    if [[ $value =~ ^[bv]?([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        printf '%d.%d.%d\n' "$((10#${BASH_REMATCH[1]}))" \
            "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[3]}))"
    else
        return 1
    fi
}

version_greater_equal() {
    [[ $(printf '%s\n' "$1" "$2" | sort -V | head -n 1) == "$2" ]]
}

confirm() {
    local answer
    [[ -t 0 ]] || die 'Confirmation requires a terminal; use node-red-auto-update for dashboard updates.'
    while read -r -p "$1 [y/n] " answer; do
        case "$answer" in
            [yY]|[yY][eE][sS]) return 0 ;;
            [nN]|[nN][oO]) return 1 ;;
        esac
    done
    return 1
}

backup_target() {
    local target=$1
    [[ ${BackedUp[$target]:-} ]] && return 0
    if [[ -e $target || -L $target ]]; then
        sudo -n mkdir -p -- "$BackupDir/files$(dirname "$target")"
        sudo -n cp -a -- "$target" "$BackupDir/files$target"
        BackedUp[$target]=existing
    else
        BackedUp[$target]=missing
    fi
    ChangedTargets+=("$target")
}

install_managed() {
    local source=$1 target=$2 mode=${3:-0644} owner=${4:-user}
    local temporary="${target}.vanpi-update.$$"
    backup_target "$target"
    if [[ $owner == root || $owner == firmware ]]; then
        sudo -n mkdir -p -- "$(dirname "$target")"
        if [[ $owner == firmware ]]; then
            # VFAT ownership and mode come from mount options. Copy content only.
            sudo -n cp -- "$source" "$temporary"
        else
            sudo -n install -m "$mode" -- "$source" "$temporary"
        fi
        sudo -n mv -f -- "$temporary" "$target"
    else
        mkdir -p -- "$(dirname "$target")"
        install -m "$mode" -- "$source" "$temporary"
        mv -f -- "$temporary" "$target"
    fi
}

finish() {
    local status=$? target index firmware registered
    trap - EXIT ERR INT TERM
    set +e
    if (( status != 0 )) && [[ $UpdateComplete != true ]]; then
        echo "Update failed. Restoring managed files from $BackupDir."
        if [[ $NodeRedStopped == true ]]; then
            sudo -n systemctl stop nodered.service || warn 'Could not stop Node-RED before restoring files.'
        fi
        if [[ $NginxTimerWasActive == false ]]; then
            sudo -n systemctl stop vanpi-nginx-logrotate.timer || true
        fi
        if (( ${#WifiAlternativesAdded[@]} > 0 )); then
            registered=$(update-alternatives --list cyfmac43455-sdio.bin 2>/dev/null || true)
            for firmware in "${WifiAlternativesAdded[@]}"; do
                if grep -Fxq -- "$firmware" <<< "$registered"; then
                    sudo -n update-alternatives --remove cyfmac43455-sdio.bin "$firmware" ||
                        warn 'Could not remove the added Wi-Fi firmware alternative.'
                fi
            done
        fi
        # APT/pip/npm changes are not transactional; keep their full output in the log.
        for ((index=${#ChangedTargets[@]}-1; index>=0; index--)); do
            target=${ChangedTargets[index]}
            sudo -n rm -f -- "${target}.vanpi-update.$$"
            if [[ ${BackedUp[$target]} == existing ]]; then
                if [[ $target == /boot/* ]]; then
                    sudo -n cp -f --no-preserve=all -- "$BackupDir/files$target" "$target" || warn "Restore failed: $target"
                else
                    sudo -n cp -a --remove-destination -- "$BackupDir/files$target" "$target" || warn "Restore failed: $target"
                fi
            else
                sudo -n rm -f -- "$target" || warn "Cleanup failed: $target"
            fi
        done
        if [[ $WifiAlternativeMode == auto ]]; then
            sudo -n update-alternatives --auto cyfmac43455-sdio.bin || warn 'Could not restore Wi-Fi firmware selection.'
        elif [[ $WifiAlternativeMode == manual && -n $WifiAlternativeValue && $WifiAlternativeValue != none ]]; then
            sudo -n update-alternatives --set cyfmac43455-sdio.bin "$WifiAlternativeValue" || warn 'Could not restore Wi-Fi firmware selection.'
        fi
        sudo -n systemctl daemon-reload
        if [[ $NodeRedStopped == true && $NodeRedWasActive == true ]]; then
            sudo -n systemctl start nodered.service || warn 'Could not restart the previous Node-RED installation.'
        fi
        sudo -n nginx -t && sudo -n systemctl reload nginx
        sudo -n udevadm control --reload-rules
        write_progress "Error: update failed; see $LOG_FILE"
        echo 'Package changes may require repair; the OS version has not been advanced.'
        report_package_failures
        update_web_status error "Update fehlgeschlagen. Die verwalteten Dateien wurden zurückgespielt. Details im Protokoll."
    fi
    if [[ $UpdateComplete == true ]]; then
        update_web_status success "Update auf $Version abgeschlossen."
    fi
    if [[ -n $StageDir && $StageDir == "$PekawayDir"/.update-* && -d $StageDir ]]; then
        rm -rf -- "$StageDir"
    fi
    exit "$status"
}

download_file() {
    local relative=$1 kind=${2:-raw} destination="$StageDir/$1" base=$Server attempt
    [[ $kind == lfs ]] && base=$LfsServerFiles
    mkdir -p -- "$(dirname "$destination")"
    for attempt in {1..5}; do
        echo "Downloading $relative (attempt $attempt/5)"
        if wget --quiet --timeout=60 --tries=1 -O "$destination.part" "${base}${relative}" \
            && [[ -s $destination.part ]] \
            && ! head -c 512 "$destination.part" | grep -aqE 'git-lfs.github.com/spec/v1|<!DOCTYPE html|<html'; then
            mv -f -- "$destination.part" "$destination"
            return 0
        fi
        rm -f -- "$destination.part"
        sleep 3
    done
    die "Download failed or returned a pointer/error page: $relative"
}

validate_downloads() {
    python3 - "$StageDir" "$TouchdisplayVersion" <<'PY'
import ast
import hashlib
import json
import pathlib
import sqlite3
import sys

root = pathlib.Path(sys.argv[1])
for path in root.rglob('*.py'):
    ast.parse(path.read_text(encoding='utf-8-sig'), filename=str(path))
for name in ('node-red/package.json', 'node-red/flows_pekaway.json'):
    with (root / name).open(encoding='utf-8-sig') as handle:
        value = json.load(handle)
    if name.endswith('package.json'):
        if not isinstance(value, dict) or not isinstance(value.get('dependencies'), dict):
            raise SystemExit('Downloaded package.json has no dependencies object')
    else:
        if not isinstance(value, list) or not value:
            raise SystemExit('Downloaded flows must be a non-empty array')
        ids = [node.get('id') for node in value if isinstance(node, dict)]
        if len(ids) != len(value) or any(not isinstance(i, str) or not i for i in ids) or len(set(ids)) != len(ids):
            raise SystemExit('Downloaded flows contain invalid or duplicate IDs')
for name in (f'touchdisplay/PekawayTouch{sys.argv[2]}.tft',
             f'touchdisplay/PekawayTouch{sys.argv[2]}_180.tft',
             'data/userdata/NSPanel/VanPI_NSPANEL.tft'):
    if (root / name).stat().st_size < 1024:
        raise SystemExit(f'Firmware download is suspiciously small: {name}')
for filename, expected in {
    'PekawayTouch2.1.1.tft': '6ea1c103ef6e0826f51354d9d0657799504f96e571c66d48b51d3ddb2ee3f767',
    'PekawayTouch2.1.1_180.tft': 'e56472557f1f4744d7137a3d90b67dcf4931834bd5324edfc546b0465ea11736',
}.items():
    with (root / 'touchdisplay' / filename).open('rb') as handle:
        if hashlib.file_digest(handle, 'sha256').hexdigest() != expected:
            raise SystemExit(f'Unexpected display firmware content: {filename}')
with (root / 'misc/cyfmac43455-sdio-vanpi-7.45.265.bin').open('rb') as handle:
    if hashlib.file_digest(handle, 'sha256').hexdigest() != 'd608f866582519c0a28d86db43040f4f1b98dd1d153e72e9752586546b4a36c3':
        raise SystemExit('Unexpected BCM43455 firmware content')
for name in ('data/bmi270_project/bmi270_demo', 'data/ci2mqtt/ci_mqtt_bridge'):
    with (root / name).open('rb') as handle:
        if handle.read(4) != b'\x7fELF':
            raise SystemExit(f'Invalid executable: {name}')
database = sqlite3.connect((root / 'misc/pythonsqlite.db').absolute().as_uri() + '?mode=ro', uri=True)
if database.execute('PRAGMA integrity_check').fetchone()[0] != 'ok':
    raise SystemExit('Downloaded SQLite database failed integrity_check')
database.close()
print('Downloaded Python, JSON, firmware, binaries and database validated.')
PY
}

merge_flows() {
    python3 - "$1" "$2" "$3" <<'PY'
import json
import pathlib
import re
import sys
import uuid

def load(name):
    nodes = json.loads(pathlib.Path(name).read_text(encoding='utf-8-sig'))
    if not isinstance(nodes, list):
        raise SystemExit(f'Flows are not an array: {name}')
    ids = [n.get('id') for n in nodes if isinstance(n, dict)]
    if len(ids) != len(nodes) or any(not isinstance(i, str) or not i for i in ids) or len(ids) != len(set(ids)):
        raise SystemExit(f'Flows contain invalid or duplicate IDs: {name}')
    return nodes

old, new = load(sys.argv[1]), load(sys.argv[2])
old_by_id = {n['id']: n for n in old}
new_by_id = {n['id']: n for n in new}
core_ids = set(new_by_id)
tabs = {n['id'] for n in old if n.get('type') == 'tab' and
        re.search(r'user[\s_-]*flow', n.get('label', ''), re.I)}
selected = {n['id'] for n in old if n['id'] in tabs or n.get('z') in tabs}
connection_types = {'mqtt-broker', 'tls-config', 'serial-port', 'zigbee2mqtt-server'}

def config_node(node):
    return not node.get('z') and node.get('type') != 'tab' and 'x' not in node and 'y' not in node

def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, dict):
        for item in value.values():
            yield from strings(item)

# Preserve connection configuration, including types which do not end in -config.
selected.update(n['id'] for n in old if config_node(n) and
                (n.get('type') in connection_types or n.get('type', '').endswith('-config')))
pending = list(selected)
while pending:
    ident = pending.pop()
    node = old_by_id[ident]
    refs = list(strings(node))
    kind = node.get('type', '')
    if kind.startswith('subflow:'):
        refs.append(kind[8:])
    for ref in refs:
        if ref in old_by_id and ref not in selected:
            dependency = old_by_id[ref]
            if config_node(dependency) or dependency.get('type') == 'subflow':
                selected.add(ref)
                pending.append(ref)
    if node.get('type') == 'subflow':
        for child in old:
            if child.get('z') == ident and child['id'] not in selected:
                selected.add(child['id'])
                pending.append(child['id'])

# Keep customer IDs so their credentials and persisted context stay attached.
# Move colliding release nodes and their release-side references together.
aliases = {}
occupied = set(old_by_id) | core_ids
for ident in sorted(selected & core_ids):
    if old_by_id[ident] == new_by_id[ident] or old_by_id[ident].get('type') in connection_types:
        continue
    attempt = 0
    while True:
        replacement = uuid.uuid5(uuid.NAMESPACE_URL, f'vanpi-release-node:{ident}:{attempt}').hex[:16]
        # A previous update may already have installed this release-side alias.
        if replacement not in core_ids and replacement not in selected and (
                replacement not in occupied or replacement in old_by_id):
            break
        attempt += 1
    aliases[ident] = replacement
    occupied.add(replacement)

def release_references(value):
    if isinstance(value, str):
        if value.startswith('subflow:'):
            return 'subflow:' + aliases.get(value[8:], value[8:])
        return aliases.get(value, value)
    if isinstance(value, list):
        return [release_references(item) for item in value]
    if isinstance(value, dict):
        return {key: release_references(item) for key, item in value.items()}
    return value

new = [release_references(node) for node in new]
new_by_id = {node['id']: node for node in new}
core_ids = set(new_by_id)
if aliases:
    print(f'Assigned new release IDs for {len(aliases)} customer node conflicts.')

for ident in selected:
    saved = old_by_id[ident]
    if ident not in new_by_id:
        new_by_id[ident] = saved
    elif saved.get('type') in connection_types:
        if new_by_id[ident].get('type') != saved.get('type'):
            raise SystemExit(f'Configuration type conflict: {ident}')
        new_by_id[ident] = {**new_by_id[ident], **saved}
    elif saved != new_by_id[ident] and (ident in tabs or saved.get('z') in tabs):
        raise SystemExit(f'User flow ID conflicts with a new core node: {ident}')

# Keep new core ordering; append preserved user nodes in their previous order.
order = [n['id'] for n in new] + [n['id'] for n in old if n['id'] not in core_ids and n['id'] in selected]
result = [new_by_id[ident] for ident in order]
pathlib.Path(sys.argv[3]).write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
print(f'Prepared {len(result)} nodes; preserved {len(tabs)} user tabs and their dependencies.')
PY
}

prepare_settings() {
    node - "$1" "$2" <<'JS'
const fs = require('fs');
const vm = require('vm');
const [input, output] = process.argv.slice(2);
let source = fs.readFileSync(input, 'utf8').replace(/\r\n/g, '\n');
new vm.Script(source, { filename: input });
source = source.replace(/\n\/\/ BEGIN VANPI UPDATE SETTINGS\n[\s\S]*?\/\/ END VANPI UPDATE SETTINGS\n?/g, '\n');
// Assign exported properties after the original object. Preserve arbitrary
// user settings, comments and functions without rewriting JavaScript with sed.
source = source.trimEnd() + `

// BEGIN VANPI UPDATE SETTINGS
;(() => {
    const settings = module.exports;
    settings.functionGlobalContext = {
        ...(settings.functionGlobalContext || {}), zlib: require('zlib')
    };
    const stores = settings.contextStorage || {};
    const name = typeof stores.default === 'string' ? stores.default : null;
    const previous = (name ? stores[name] : stores.default) || {};
    const persistent = {
        ...previous, module: 'localfilesystem',
        config: { ...(previous.config || {}), flushInterval: 3600 }
    };
    settings.contextStorage = name
        ? { ...stores, [name]: persistent }
        : { ...stores, default: persistent };
})();
// END VANPI UPDATE SETTINGS
`;
new vm.Script(source, { filename: output });
fs.writeFileSync(output, source, 'utf8');
JS
}

prepare_python_requirements() {
    python3 - "$1" "$2" <<'PY'
import pathlib
import re
import sys

# Supplied by APT (or installer tooling), not rebuilt from PyPI.
system = {'python-apt', 'pygobject', 'pycairo', 'smbus', 'ssh-import-id',
          'pip', 'setuptools', 'wheel', 'rpi-gpio', 'rpi-lgpio'}
result = []
for raw in pathlib.Path(sys.argv[1]).read_text(encoding='utf-8-sig').splitlines():
    line = raw.split('#', 1)[0].strip()
    if not line:
        continue
    match = re.match(r'^([A-Za-z0-9][A-Za-z0-9_.-]*)(?:\s|[<>=!~;\[]|$)', line)
    if not match:
        raise SystemExit(f'Unexpected requirement: {line}')
    name = re.sub(r'[-_.]+', '-', match.group(1)).lower()
    if name not in system and name != 'paho-mqtt':
        result.append(line)
result.append('paho-mqtt>=2,<3')
pathlib.Path(sys.argv[2]).write_text('\n'.join(result) + '\n', encoding='utf-8')
PY
}

install_apt_packages() {
    local group=$1 package
    shift
    (( $# > 0 )) || return 0
    if sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::='--force-confold' "$@"; then
        return 0
    fi
    warn "APT $group batch failed; retrying packages individually."
    for package in "$@"; do
        if ! sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::='--force-confold' "$package"; then
            record_package_failure "APT $group: $package"
        fi
    done
}

install_system_packages() {
    if ! sudo -n env DEBIAN_FRONTEND=noninteractive apt-get update; then
        record_package_failure 'APT repository refresh failed; package lists may be outdated'
    fi
    # Keep the previous updater's OS upgrade behaviour, preserving local configs.
    if ! sudo -n env DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -o Dpkg::Options::='--force-confold'; then
        record_package_failure 'APT upgrade failed; see the full log for affected packages'
    fi
    local -a required=(python3-pip python3-apt python3-gi python3-gi-cairo python3-cairo
        python3-smbus python3-dbus python3-dev python-is-python3 bluez can-utils
        i2c-tools iw ethtool jq logrotate nginx mosquitto mosquitto-clients)
    if ! python3 -c 'import RPi.GPIO' >/dev/null 2>&1; then
        if grep -aq 'Raspberry Pi 5' /proc/device-tree/model; then
            required+=(python3-rpi-lgpio)
        else
            required+=(python3-rpi.gpio)
        fi
    fi
    install_apt_packages 'required' "${required[@]}"

    # packages.txt is an image inventory, not an instruction to reinstall old
    # kernels or foreign-architecture libraries on every Raspberry Pi.
    if python3 - "$StageDir/packages.txt" "$StageDir/apt-missing.txt" "$BackupDir/packages-skipped.log" <<'PY'
import apt
import pathlib
import re
import subprocess
import sys

cache = apt.Cache()
architecture = subprocess.check_output(['dpkg', '--print-architecture'], text=True).strip()
installed = set(subprocess.check_output(
    ['dpkg-query', '-W', '-f=${binary:Package}\t${db:Status-Status}\n'], text=True).splitlines())
missing, skipped, seen = [], [], set()
for raw in pathlib.Path(sys.argv[1]).read_text(encoding='utf-8-sig').splitlines():
    package = raw.split('#', 1)[0].strip()
    if not package or package in seen:
        continue
    seen.add(package)
    if not re.fullmatch(r'[a-z0-9][a-z0-9+.-]*(?::[a-z0-9-]+)?', package):
        raise SystemExit(f'Invalid APT package name: {package}')
    base, _, arch = package.partition(':')
    if arch and arch not in (architecture, 'all', 'native'):
        skipped.append(f'{package}: foreign architecture')
    elif re.match(r'^linux-(?:image|headers|kbuild)-[0-9]', base):
        skipped.append(f'{package}: historical kernel; use the kernel metapackage')
    elif f'{package}\tinstalled' in installed or f'{base}\tinstalled' in installed or f'{base}:{architecture}\tinstalled' in installed:
        continue
    elif re.match(r'^libcamera[0-9]', base):
        # Old ABI packages can remain in the repository while requiring an IPA
        # version replaced by a newer camera stack. Let camera applications pull
        # in their matching libraries instead of replaying the image's ABI list.
        skipped.append(f'{package}: historical camera ABI; resolved by camera application dependencies')
    elif package not in cache or cache[package].candidate is None:
        skipped.append(f'{package}: no installation candidate')
    else:
        missing.append(package)
pathlib.Path(sys.argv[2]).write_text('\n'.join(missing) + ('\n' if missing else ''), encoding='utf-8')
pathlib.Path(sys.argv[3]).write_text('\n'.join(skipped) + '\n', encoding='utf-8')
print(f'APT inventory: {len(missing)} missing packages; {len(skipped)} skipped entries.')
for item in skipped:
    print('Skipped:', item)
PY
    then
        local -a missing=()
        mapfile -t missing < "$StageDir/apt-missing.txt"
        install_apt_packages 'inventory' "${missing[@]}"
    else
        record_package_failure 'APT inventory could not be evaluated; see the full log'
    fi
    if ! sudo -n apt-get clean; then
        record_package_failure 'APT cache cleanup failed'
    fi
    # Do not autoremove packages during an application update.
}

verify_python_runtime() {
    "$@" - <<'PY'
import importlib
import importlib.metadata
errors = []
try:
    import paho.mqtt.client as mqtt
    version = importlib.metadata.version('paho-mqtt')
    if version.split('.')[0] != '2':
        raise ValueError(f'paho-mqtt 2.x required, got {version} from {mqtt.__file__}')
    mqtt.Client(mqtt.CallbackAPIVersion.VERSION2)
    print(f'Paho MQTT runtime OK; version {version} from {mqtt.__file__}')
except Exception as exc:
    errors.append(('paho-mqtt>=2,<3', exc))
for name in ('bleak', 'dbus_fast', 'ruuvitag_sensor.ruuvi', 'smbus2', 'pexpect', 'gi', 'cairo', 'bottle'):
    try:
        module = importlib.import_module(name)
        if name == 'ruuvitag_sensor.ruuvi' and not hasattr(module.RuuviTagSensor, 'get_data_async'):
            raise ValueError('RuuviTagSensor does not provide get_data_async')
    except Exception as exc:
        errors.append((name, exc))
if errors:
    for name, exc in errors:
        print(f'PACKAGE WARNING: {name}: {type(exc).__name__}: {exc}')
    raise SystemExit(1)
print('Python runtime OK')
PY
}

check_python_runtime() {
    local scope=$1 line output found=false
    shift
    if output=$(verify_python_runtime "$@" 2>&1); then
        printf '%s\n' "$output"
        return 0
    fi
    printf '%s\n' "$output"
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == 'PACKAGE WARNING: '* ]]; then
            record_package_failure "Python $scope: ${line#PACKAGE WARNING: }"
            found=true
        fi
    done <<< "$output"
    if [[ $found == false ]]; then
        record_package_failure "Python $scope runtime verification failed; see the full log"
    fi
}

install_pip_requirements() {
    local scope=$1 requirement
    local -a command=(python3 -m pip install --break-system-packages --upgrade)
    if [[ $scope == root ]]; then
        command=(sudo -n -H "${command[@]}")
    else
        command+=(--user)
    fi
    if "${command[@]}" -r "$StageDir/python-requirements.txt"; then
        return 0
    fi
    warn "pip $scope batch failed; retrying requirements individually."
    while IFS= read -r requirement || [[ -n $requirement ]]; do
        [[ -n $requirement ]] || continue
        if ! "${command[@]}" "$requirement"; then
            record_package_failure "pip $scope: $requirement"
        fi
    done < "$StageDir/python-requirements.txt"
}

install_python_packages() {
    prepare_python_requirements "$StageDir/piplist.txt" "$StageDir/python-requirements.txt"
    # Install in /usr/local, leaving the Debian-owned paho 1.x files intact.
    # paho has no dependencies. Limit --ignore-installed deliberately to it.
    if ! sudo -n -H python3 -m pip install --break-system-packages --ignore-installed --no-deps 'paho-mqtt>=2,<3'; then
        warn 'Initial Paho MQTT installation failed; the requirements installation and runtime checks will retry it.'
    fi
    install_pip_requirements root
    # Update stale user-site packages which otherwise shadow system packages.
    install_pip_requirements user
    check_python_runtime root sudo -n -H python3
    check_python_runtime user python3
}

install_node_red_modules() {
    install_managed "$StageDir/package.json" "$NodeRedDir/package.json"
    if ! (cd "$NodeRedDir" && npm install --no-audit --no-fund); then
        record_package_failure 'npm install failed; see the full log for affected modules'
    fi
    if ! (cd "$NodeRedDir" && npm ls --omit=dev --depth=0); then
        record_package_failure 'npm dependency verification failed; see the full log for affected modules'
    fi
}

prepare_input_defaults() {
    local i file type prepared
    for i in {1..16}; do
        file="$PekawayDir/mcpinput$i"
        prepared="$StageDir/mcpinput$i"
        # Preserve existing mappings and only add absent keys. Invalid non-empty
        # configuration is an error rather than permission to erase user data.
        python3 - "$file" "$prepared" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
data = json.loads(path.read_text()) if path.exists() and path.read_text().strip() else {}
if not isinstance(data, dict):
    raise SystemExit(f'Input configuration must be an object: {path}')
data.setdefault('relays', dict.fromkeys(('one','two','three','four','five','six','seven','eight'), False))
data.setdefault('dimmers', {f'd{i}': False for i in range(1, 8)})
pathlib.Path(sys.argv[2]).write_text(json.dumps(data) + '\n')
PY
        install_managed "$prepared" "$file"
        type=''
        if [[ -f ${file}_type ]]; then type=$(tr -d '\r\n' < "${file}_type"); fi
        if [[ $type != switch && $type != button ]]; then
            printf 'button\n' > "$StageDir/input_type"
            install_managed "$StageDir/input_type" "${file}_type"
        fi
    done
    local name value
    for name in combined_temp_chart combined_ruuvi_chart relayboard_core trumaCi dimmyProRgbw1 dimmyProRgbw2; do
        [[ -e $PekawayDir/$name ]] && continue
        case "$name" in
            relayboard_core|trumaCi) value='false' ;;
            dimmyProRgbw1) value='{"isRgbw":true,"name":"Dimmy Pro RGBW 1"}' ;;
            dimmyProRgbw2) value='{"isRgbw":true,"name":"Dimmy Pro RGBW 2"}' ;;
            *) value='' ;;
        esac
        printf '%s\n' "$value" > "$StageDir/default"
        install_managed "$StageDir/default" "$PekawayDir/$name"
    done
}

configure_logs_and_wifi() {
    local file
    for file in /etc/logrotate.conf /etc/log2ram.conf; do
        if [[ ! -f $file ]]; then
            warn "$file is absent; skipping this optional configuration."
            continue
        fi
        python3 - "$file" "$StageDir/log-config" <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
source = path.read_text()
key, value, sep = ('maxsize', '60M', ' ') if path.name == 'logrotate.conf' else ('LOG_DISK_SIZE', '256M', '=')
pattern = rf'(?m)^[ \t]*{key}[ \t]*{re.escape(sep)}.*$'
line = f'{key}{sep}{value}'
source = re.sub(pattern, lambda _: line, source) if re.search(pattern, source) else source.rstrip() + '\n' + line + '\n'
pathlib.Path(sys.argv[2]).write_text(source)
PY
        install_managed "$StageDir/log-config" "$file" 0644 root
    done
    if [[ -f /proc/device-tree/model ]] && grep -aq '^Raspberry' /proc/device-tree/model \
        && [[ -d /sys/class/net/wlan0 ]]; then
        file=/etc/systemd/system/wifi-powersave-off.service
        if [[ ! -e $file ]]; then
            cat > "$StageDir/wifi-powersave-off.service" <<'UNIT'
[Unit]
Description=Disable WiFi Power Save Mode
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/iw dev wlan0 set power_save off
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
            sed -i "s|/usr/sbin/iw|$(command -v iw)|" "$StageDir/wifi-powersave-off.service"
            install_managed "$StageDir/wifi-powersave-off.service" "$file" 0644 root
        fi
        sudo -n systemctl daemon-reload
        sudo -n systemctl enable wifi-powersave-off.service
        sudo -n systemctl start wifi-powersave-off.service || warn 'Could not disable WiFi power saving now; service is enabled for boot.'
    else
        echo 'Skipping WiFi power-save service: no Raspberry Pi wlan0 interface.'
    fi
    echo 'log2ram size changes take effect at the next reboot.'
}

jbd_module_compatible() {
    [[ -f $1 ]] || return 1
    python3 - "$1" <<'PY'
import ast
import pathlib
import sys

try:
    tree = ast.parse(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8-sig"))
except (OSError, SyntaxError, UnicodeError):
    raise SystemExit(1)
constants = {target.id for stmt in tree.body if isinstance(stmt, ast.Assign)
             for target in stmt.targets if isinstance(target, ast.Name)}
reader = next((node for node in tree.body if isinstance(node, ast.ClassDef) and node.name == 'Reader'), None)
decode = next((node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == 'decode'), None)
methods = {node.name for node in reader.body if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))} if reader else set()
raise SystemExit(0 if {'RX', 'TX'} <= constants and decode and {'query', 'notification'} <= methods else 1)
PY
}

install_payload() {
    local relative destination mode old
    for relative in "${PythonFiles[@]}" data/bmi270_project/bmi270_demo data/ci2mqtt/ci_mqtt_bridge; do
        destination="$PekawayDir/${relative#data/}"
        mode=0644
        [[ $relative != *.py ]] && mode=0755
        if [[ $relative == data/ble_py/bleJBD.py ]] && jbd_module_compatible "$destination"; then
            echo 'Preserving compatible existing bleJBD.py.'
            continue
        fi
        install_managed "$StageDir/$relative" "$destination" "$mode"
    done
    # Configuration and state defaults are created only when missing.
    [[ -e $PekawayDir/ci2mqtt/.env ]] || install_managed "$StageDir/data/ci2mqtt/.env" "$PekawayDir/ci2mqtt/.env" 0600
    [[ -e $PekawayDir/pythonsqlite.db ]] || install_managed "$StageDir/misc/pythonsqlite.db" "$PekawayDir/pythonsqlite.db"
    [[ -e /boot/firmware/config.txt ]] || install_managed "$StageDir/misc/boot_config.txt" /boot/firmware/config.txt 0644 firmware
    install_managed "$StageDir/misc/98-pekaway-tty.rules" /etc/udev/rules.d/98-pekaway-tty.rules 0644 root
    install_managed "$StageDir/nginx/pekaway1" /etc/nginx/sites-available/pekaway1 0644 root
    destination=/etc/nginx/sites-enabled/pekaway1
    backup_target "$destination"
    sudo -n ln -sfn /etc/nginx/sites-available/pekaway1 "$destination"
    local nginx_path
    for nginx_path in /etc/nginx/conf.d/vanpi-websocket.conf /etc/logrotate.d/nginx \
        /etc/systemd/system/vanpi-nginx-logrotate.service /etc/systemd/system/vanpi-nginx-logrotate.timer \
        /etc/systemd/system/timers.target.wants/vanpi-nginx-logrotate.timer; do
        backup_target "$nginx_path"
    done
    NginxTimerWasActive=false
    if sudo -n systemctl is-active --quiet vanpi-nginx-logrotate.timer; then NginxTimerWasActive=true; fi
    sudo -n /usr/bin/python3 "$StageDir/nginx/configure-vanpi-nginx.py"

    local normal="PekawayTouch${TouchdisplayVersion}.tft" rotated="PekawayTouch${TouchdisplayVersion}_180.tft"
    local required_kb available_kb
    required_kb=$(du -ck "$StageDir/touchdisplay/$normal" "$StageDir/touchdisplay/$rotated" | tail -n 1 | awk '{print $1}')
    available_kb=$(df -Pk /boot/firmware | awk 'NR==2 {print $4}')
    (( available_kb > required_kb + 1024 )) || die 'Insufficient space in /boot/firmware for both display files.'
    install_managed "$StageDir/touchdisplay/$normal" "/boot/firmware/$normal" 0644 firmware
    install_managed "$StageDir/touchdisplay/$rotated" "/boot/firmware/$rotated" 0644 firmware
    # Only remove obsolete Pekaway firmware after BOTH replacements succeeded.
    for old in /boot/PekawayTouch*.tft /boot/firmware/PekawayTouch*.tft; do
        [[ -e $old ]] || continue
        [[ $old == "/boot/firmware/$normal" || $old == "/boot/firmware/$rotated" ]] && continue
        backup_target "$old"
        sudo -n rm -f -- "$old"
    done
    install_managed "$StageDir/data/userdata/NSPanel/VanPI_NSPANEL.tft" "$PekawayDir/VanPI_NSPANEL.tft"
    install_managed "$StageDir/data/userdata/NSPanel/VanPI_NSPANEL.tft" "$PekawayDir/userdata/NSPanel/VanPI_NSPANEL${NSPanelVersion}.tft"
    install_managed "$StageDir/data/userdata/NSPanel/autoexec.be" "$PekawayDir/autoexec.be"
    install_managed "$StageDir/data/userdata/NSPanel/autoexec.be" "$PekawayDir/userdata/NSPanel/autoexec.be"
}

install_wifi_bt_coexistence() {
    local board alternative firmware
    [[ -r /proc/device-tree/compatible ]] || return 0
    board=$(tr '\000' '\n' < /proc/device-tree/compatible | sed -n '1p')
    case "$board" in raspberrypi,4-model-b|raspberrypi,5-model-b) ;; *) return 0 ;; esac

    alternative=$(LC_ALL=C update-alternatives --query cyfmac43455-sdio.bin 2>/dev/null || true)
    WifiAlternativeMode=$(sed -n 's/^Status: //p' <<< "$alternative")
    WifiAlternativeValue=$(sed -n 's/^Value: //p' <<< "$alternative")
    for firmware in /lib/firmware/cypress/cyfmac43455-sdio-{standard,vanpi-7.45.265}.bin; do
        if ! grep -Fxq "Alternative: $firmware" <<< "$alternative"; then
            WifiAlternativesAdded+=("$firmware")
        fi
    done
    backup_target /lib/firmware/cypress/cyfmac43455-sdio-vanpi-7.45.265.bin
    backup_target /lib/firmware/cypress/cyfmac43455-sdio-vanpi-7.45.265.LICENSE
    backup_target /lib/firmware/cypress/cyfmac43455-sdio.bin
    backup_target "/lib/firmware/brcm/brcmfmac43455-sdio.$board.bin"
    backup_target /usr/local/sbin/vanpi-wifi-bt-coexistence
    backup_target /etc/systemd/system/vanpi-ble-priority.service
    backup_target /etc/NetworkManager/dispatcher.d/70-vanpi-wifi-bt-coexistence
    sudo -n /bin/sh "$StageDir/misc/update-wifi-bt-coexistence.sh"
}

install_ble_migration() {
    local source target mode
    while IFS= read -r -d '' source && IFS= read -r -d '' target; do
        mode=0600
        if [[ -f $target ]]; then mode=$(stat -c '%a' -- "$target"); fi
        install_managed "$source" "$target" "$mode"
    done < "$StageDir/ble-migration"
}

launch_dashboard_worker() {
    # A child of nodered.service would be killed when that service is stopped.
    # Start a separate systemd unit, with a stable snapshot of this script.
    sudo -n true || die 'Dashboard updates require passwordless sudo.'
    command -v systemd-run >/dev/null || die 'systemd-run is required for dashboard updates.'
    local snapshot unit
    mkdir -p "$PekawayDir/nrbackups"
    snapshot=$(mktemp "$PekawayDir/nrbackups/updatescript-${Version}-XXXXXX.sh")
    cp -- "${BASH_SOURCE[0]}" "$snapshot"
    chmod 0700 "$snapshot"
    unit="pekaway-update-$(date +%Y%m%d%H%M%S)-$$"
    sudo -n systemd-run --quiet --collect --unit="$unit" \
        --uid="$(id -u)" --gid="$(id -g)" --working-directory="$HOME" \
        --setenv="HOME=$HOME" --setenv="USER=$(id -un)" \
        --setenv='PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
        /bin/bash "$snapshot" node-red-auto-update --worker
    echo "Update started as $unit; progress: $Progress"
}

main() {
    (( EUID != 0 )) || die 'Run as pi with sudo permissions, not as root or with sudo bash.'
    if [[ -n ${VANPI_UPDATE_COMMIT:-} ]]; then
        local source_repo=${VANPI_UPDATE_REPOSITORY:-Pekaway/VAN_PI}
        [[ $VANPI_UPDATE_COMMIT =~ ^[0-9a-f]{40}$ ]] || die 'VANPI_UPDATE_COMMIT must be a full Git commit ID.'
        [[ $source_repo =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] ||
            die 'VANPI_UPDATE_REPOSITORY must be a GitHub owner/repository.'
        Server="https://raw.githubusercontent.com/$source_repo/$VANPI_UPDATE_COMMIT/VanPi-Core-OS-Beta/"
        LfsServerFiles="https://media.githubusercontent.com/media/$source_repo/$VANPI_UPDATE_COMMIT/VanPi-Core-OS-Beta/"
    fi
    case "${1:-}" in
        node-red-auto-update)
            AutoUpdate=true
            if [[ ${2:-} != --worker ]]; then launch_dashboard_worker; return; fi
            ;;
        '') ;;
        *) die "Unknown argument: $1" ;;
    esac
    sudo -n true || die 'Passwordless sudo is required for this updater.'
    local command
    for command in python3 node npm wget flock dpkg tar systemd-run; do
        command -v "$command" >/dev/null || die "Required command not found: $command"
    done
    [[ -d $PekawayDir && -d $NodeRedDir && -d /boot/firmware ]] || die 'Existing VanPi installation and /boot/firmware are required.'
    [[ -f $NodeRedDir/settings.js && -f $NodeRedDir/flows_pekaway.json && -f $NodeRedDir/package.json ]] || die 'Node-RED settings, flows or package.json are missing.'
    exec 9> "$PekawayDir/.update.lock"
    flock -n 9 || die 'Another VanPi update is already running.'

    local os_major os_id kernel python_version current_version normalized_current normalized_target
    # shellcheck source=/dev/null
    os_id=$(. /etc/os-release; printf '%s' "$ID")
    [[ $os_id == debian || $os_id == raspbian ]] || die 'Debian/Raspberry Pi OS is required.'
    # shellcheck source=/dev/null
    os_major=$(. /etc/os-release; printf '%s' "${VERSION_ID%%.*}")
    if [[ ! $os_major =~ ^[0-9]+$ ]] || (( os_major < 12 )); then
        die 'Debian/Raspberry Pi OS 12 or newer is required.'
    fi
    kernel=$(uname -r); kernel=${kernel%%-*}
    python_version=$(python3 -c 'import platform; print(platform.python_version())')
    version_greater_equal "$kernel" "$MIN_KERNEL_VERSION" || die "Kernel $MIN_KERNEL_VERSION or newer required."
    version_greater_equal "$python_version" "$MIN_PYTHON_VERSION" || die "Python $MIN_PYTHON_VERSION or newer required."
    current_version=$(cat "$PekawayDir/version" 2>/dev/null || true)
    normalized_target=$(normalize_version "$Version")
    if normalized_current=$(normalize_version "$current_version"); then
        echo "Current version: $current_version; update target: $Version"
        if [[ $AutoUpdate != true ]] && version_greater_equal "$normalized_current" "$normalized_target"; then
            confirm "Install $Version over $current_version?" || return 0
        fi
    else
        echo "No valid current version found; preparing installation of $Version."
    fi

    mkdir -p "$PekawayDir/nrbackups" "$PekawayDir/pkwUpdate"
    BackupDir=$(mktemp -d "$PekawayDir/nrbackups/update-${Version}-$(date +%Y%m%d-%H%M%S)-XXXXXX")
    chmod 0700 "$BackupDir"
    StageDir=$(mktemp -d "$PekawayDir/.update-XXXXXX")
    # Log maintenance, progress and logging are best effort: a full log disk
    # must not itself stop the update. The persistent copy is preferred.
    local var_log_file="/var/log/pekaway-update_$(date +%Y_%m_%d-%H_%M_%S).log" var_log_enabled=false
    local maintenance_log="$BackupDir/log-maintenance.log" persistent_log="$BackupDir/update.log"
    local -a log_destinations=()
    if : > "$maintenance_log"; then
        prepare_log_storage /var/log >> "$maintenance_log" 2>&1 || \
            warn "Log preparation encountered an error; see $maintenance_log."
    else
        warn 'Cannot create the log maintenance file; attempting log preparation without it.'
        prepare_log_storage /var/log || warn 'Log preparation encountered an error.'
    fi
    LOG_FILE='unavailable; see service journal or console'
    if printf 'Initializing update log...\n' >> "$persistent_log"; then
        LOG_FILE=$persistent_log
        log_destinations+=("$persistent_log")
    else
        warn "Cannot write $persistent_log; continuing without this log copy."
    fi
    if ! sudo -n touch "$Progress" || ! sudo -n chmod 0644 "$Progress" || \
       ! printf 'Starting update...\n' | sudo -n tee "$Progress" >/dev/null; then
        warn "Cannot write dashboard progress to $Progress; using the backup directory."
        Progress="$BackupDir/update-progress.log"
    fi
    if sudo -n touch "$var_log_file" && \
       sudo -n chown "$(id -u):$(id -g)" "$var_log_file" && \
       sudo -n chmod 0644 "$var_log_file" && \
       printf 'Initializing update log...\n' >> "$var_log_file"; then
        var_log_enabled=true
        log_destinations+=("$var_log_file")
        if [[ $LOG_FILE != "$persistent_log" ]]; then LOG_FILE=$var_log_file; fi
    else
        warn "Cannot write $var_log_file; continuing without this log copy."
    fi
    # Keep draining the pipe even if every tee output fails, avoiding SIGPIPE.
    exec > >(tee -p -a "${log_destinations[@]}" || cat >/dev/null) 2>&1
    trap 'echo "Update failed at line $LINENO (exit $?)." >&2' ERR
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    start_status_page
    if [[ -f $maintenance_log ]]; then
        cat "$maintenance_log" || warn "Cannot read $maintenance_log."
    fi
    write_progress "PID=$$"
    # Give the existing dashboard file watcher time to read the PID-only entry.
    sleep 7
    echo "Log: $LOG_FILE; file backups: $BackupDir"
    if [[ $var_log_enabled == true && $LOG_FILE != "$var_log_file" ]]; then
        echo "Additional log copy: $var_log_file"
    fi
    echo 'Existing boot config, SQLite data and CI-bridge settings will be preserved.'

    show_progress 'downloading and validating update files'
    local relative
    for relative in packages.txt piplist.txt "${PythonFiles[@]}" \
        data/bmi270_project/bmi270_demo data/ci2mqtt/ci_mqtt_bridge data/ci2mqtt/.env \
        data/userdata/NSPanel/autoexec.be misc/boot_config.txt misc/98-pekaway-tty.rules \
        misc/pythonsqlite.db misc/migrate-ble-settings.js misc/update-wifi-bt-coexistence.sh \
        misc/cyfmac43455-sdio-vanpi-7.45.265.LICENSE \
        misc/vanpi-ble-priority.service misc/wifi-bt-coexistence.py nginx/pekaway1 \
        nginx/configure-vanpi-nginx.py; do
        download_file "$relative"
    done
    for relative in node-red/package.json node-red/flows_pekaway.json \
        data/userdata/NSPanel/VanPI_NSPANEL.tft \
        misc/cyfmac43455-sdio-vanpi-7.45.265.bin \
        "touchdisplay/PekawayTouch${TouchdisplayVersion}.tft" \
        "touchdisplay/PekawayTouch${TouchdisplayVersion}_180.tft"; do
        download_file "$relative" lfs
    done
    validate_downloads
    node --check "$StageDir/misc/migrate-ble-settings.js"
    /bin/sh -n "$StageDir/misc/update-wifi-bt-coexistence.sh"

    show_progress 'checking Node-RED settings and package changes'
    prepare_settings "$NodeRedDir/settings.js" "$StageDir/settings.js"
    node --check "$StageDir/settings.js"
    python3 - "$NodeRedDir/package.json" "$StageDir/node-red/package.json" "$StageDir/package.json" <<'PY'
import json
import pathlib
import sys

old, new = [json.loads(pathlib.Path(p).read_text(encoding='utf-8-sig')) for p in sys.argv[1:3]]
dependencies = old.get('dependencies', {})
if not isinstance(dependencies, dict):
    raise SystemExit('Existing package.json dependencies must be an object')
extra = sorted(set(dependencies) - set(new['dependencies']))
new['dependencies'] = {**dependencies, **new['dependencies']}
pathlib.Path(sys.argv[3]).write_text(json.dumps(new, indent=2) + '\n')
print('Preserving additional user modules:', ', '.join(extra) or '(none)')
PY
    # Validate before stopping services; recompute after stopping Node-RED so
    # a last-second deploy is included in the actual installation.
    merge_flows "$NodeRedDir/flows_pekaway.json" "$StageDir/node-red/flows_pekaway.json" "$StageDir/flows_pekaway.json"

    show_progress 'backing up and stopping Node-RED'
    local running_pid runtime_registry=''
    if sudo -n systemctl is-active --quiet nodered.service; then NodeRedWasActive=true; fi
    running_pid=$(systemctl show -p MainPID --value nodered.service)
    if [[ $running_pid =~ ^[1-9][0-9]*$ && -r /proc/$running_pid/environ ]]; then
        runtime_registry=$(tr '\000' '\n' < "/proc/$running_pid/environ" |
            sed -n 's/^BLE_DEVICE_REGISTRY=//p') || die 'Could not read the Node-RED BLE registry setting.'
    fi
    backup_target "$NodeRedDir/settings.js"
    backup_target "$NodeRedDir/package.json"
    backup_target "$NodeRedDir/package-lock.json"
    [[ ! -e $NodeRedDir/flows_pekaway_cred.json ]] || cp -p "$NodeRedDir/flows_pekaway_cred.json" "$BackupDir/flows_pekaway_cred.json"
    NodeRedStopped=true
    sudo -n systemctl stop nodered.service
    snapshot_user_data
    backup_target "$NodeRedDir/flows_pekaway.json"
    merge_flows "$NodeRedDir/flows_pekaway.json" "$StageDir/node-red/flows_pekaway.json" "$StageDir/flows_pekaway.json"
    show_progress 'preparing existing BLE devices and settings for migration'
    node "$StageDir/misc/migrate-ble-settings.js" "$PekawayDir" "$NodeRedDir" "$StageDir" "$runtime_registry"

    show_progress 'installing system packages'
    install_system_packages
    install_wifi_bt_coexistence

    show_progress 'installing Python packages and verifying MQTT v2'
    install_python_packages
    python3 -c 'import bleak, dbus_fast, paho.mqtt.client as mqtt; mqtt.Client(mqtt.CallbackAPIVersion.VERSION2)' ||
        die 'Required BLE Python dependencies are unavailable.'

    show_progress 'installing Node-RED modules'
    install_node_red_modules

    show_progress 'installing Python scripts and both display firmware files'
    install_payload

    show_progress 'updating input defaults'
    prepare_input_defaults

    show_progress 'configuring log limits and WiFi power saving'
    configure_logs_and_wifi

    show_progress 'installing validated Node-RED settings and merged flows'
    install_ble_migration
    install_managed "$StageDir/settings.js" "$NodeRedDir/settings.js"
    install_managed "$StageDir/flows_pekaway.json" "$NodeRedDir/flows_pekaway.json"

    show_progress 'validating and reloading system services'
    sudo -n nginx -t
    sudo -n systemctl reload nginx
    sudo -n udevadm control --reload-rules
    sudo -n udevadm trigger

    show_progress 'starting Node-RED and checking service state'
    # Node-RED reads these files during startup. They remain part of the rollback
    # until the new service has passed its health check.
    printf '%s\n' "$Version" > "$StageDir/version"
    printf '1\n' > "$StageDir/update"
    install_managed "$StageDir/version" "$PekawayDir/version"
    install_managed "$StageDir/update" "$PekawayDir/update"
    sudo -n systemctl start nodered.service
    sleep 10
    sudo -n systemctl is-active --quiet nodered.service || die 'Node-RED did not remain active after the update.'

    show_progress 'recording successful update'
    report_package_failures
    UpdateComplete=true
    NodeRedStopped=false
    echo "Update to $Version completed. Backups: $BackupDir"
    if (( ${#PackageFailures[@]} > 0 )); then
        local warning_summary
        warning_summary=$(
            echo 'Update completed with package warnings:'
            printf '%s\n' "${PackageFailures[@]}"
            printf 'Warning file, if writable: %s; full log: %s\n' "$BackupDir/package-failures.log" "$LOG_FILE"
        )
        write_progress "$warning_summary"
    else
        sudo -n truncate -s 0 "$Progress" || warn "Could not clear progress at $Progress."
    fi
    update_web_status success "Update auf $Version abgeschlossen."
    echo 'Update completed successfully. The system will reboot in 60 seconds.'
    sudo -n systemd-run --unit=vanpi-update-reboot --on-active=60s /usr/bin/systemctl reboot ||
        warn 'Update succeeded, but automatic reboot could not be scheduled. Reboot manually.'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
