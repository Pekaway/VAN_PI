#!/usr/bin/python3
"""Control the tested BCM43455 coexistence setting for a bounded BLE window."""

import os
import signal
import socket
import struct
import subprocess
import sys
from pathlib import Path


BOARDS = {b"raspberrypi,4-model-b", b"raspberrypi,5-model-b"}
FIRMWARE = "01-b677b91b"  # Cypress 7.45.265
DEFAULT = 0x190
TARGET = 0x1F0


def command(*args):
    return subprocess.run(args, check=True, capture_output=True, timeout=5).stdout


def btc_parameter(interface, value=None):
    payload = b"btc_params\0" + struct.pack("<I", 51)
    writing = value is not None
    if writing:
        payload += struct.pack("<I", value)
    header = struct.pack("<IIIII", 263 if writing else 262,
                         len(payload) if writing else 64, 20, int(writing), 0)
    reply = command("/usr/sbin/iw", "dev", interface, "vendor", "recvbin",
                    "0x001018", "0x1", *(hex(byte) for byte in header + payload))
    if writing:
        return None

    offset = 0
    while offset + 4 <= len(reply):
        length, kind = struct.unpack_from("<HH", reply, offset)
        if length < 4 or offset + length > len(reply):
            raise RuntimeError("Invalid brcmfmac vendor reply")
        if (kind & 0x3FFF) == 2 and length >= 8:
            return struct.unpack_from("<I", reply, offset + 4)[0]
        offset += (length + 3) & ~3
    raise RuntimeError("brcmfmac vendor reply contained no parameter value")


def main(args):
    if len(args) != 2 or args[0] != "wlan0" or args[1] not in ("check", "reset", "boost"):
        return 0
    interface, action = args
    device_tree = Path("/proc/device-tree/compatible")
    if not device_tree.is_file() or BOARDS.isdisjoint(device_tree.read_bytes().split(b"\0")):
        return 2 if action != "reset" else 0
    if not (Path("/sys/class/net") / interface).exists():
        return 2 if action != "reset" else 0
    driver = dict(line.split(": ", 1) for line in
                  command("/usr/sbin/ethtool", "-i", interface).decode().splitlines()
                  if ": " in line)
    if driver.get("driver") != "brcmfmac" or driver.get("firmware-version") != FIRMWARE:
        return 2 if action != "reset" else 0

    before = btc_parameter(interface)
    if action != "reset" and before not in (DEFAULT, TARGET):
        raise RuntimeError(f"Unexpected btc_params[51]={before:#x}, expected {DEFAULT:#x} or {TARGET:#x}")
    if action == "check":
        print(f"vanpi-wifi-bt-coexistence: btc_params[51]={before:#x}")
        return 0

    target = TARGET if action == "boost" else DEFAULT
    address = os.environ.get("NOTIFY_SOCKET")
    if action == "boost" and not address:
        raise RuntimeError("BLE priority must be started by its systemd service")
    if before != target:
        btc_parameter(interface, target)
    after = btc_parameter(interface)
    if after != target:
        raise RuntimeError(f"btc_params[51] read back {after:#x}, expected {target:#x}")
    print(f"vanpi-wifi-bt-coexistence: btc_params[51] {before:#x} -> {after:#x}", flush=True)
    if action == "boost":
        if address.startswith("@"):
            address = "\0" + address[1:]
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as notify:
            notify.sendto(b"READY=1", address)
        while True:
            signal.pause()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except subprocess.CalledProcessError as error:
        print(f"vanpi-wifi-bt-coexistence: {error.stderr.decode(errors='replace').strip()}", file=sys.stderr)
        sys.exit(1)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        print(f"vanpi-wifi-bt-coexistence: {error}", file=sys.stderr)
        sys.exit(1)
