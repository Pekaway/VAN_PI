"""Read-only BLE telemetry for JBD and Supervolt/Flybat."""

import argparse
import asyncio
import contextlib
import datetime
import fcntl
import json
import logging
import os
import re
import sys

from bleak import BleakClient
from bleJBD import RX, TX, Reader as JbdReader, decode as jbd_decode
from ble_connection_priority import ble_connection_slot
from bleMppt import cached_bluez_device, _install_stop_handlers, _stop_with_parent


MAC = re.compile(r"(?:[0-9A-F]{2}:){5}[0-9A-F]{2}")
NORDIC_RX = "6e400003-b5a3-f393-e0a9-e50e24dcca9e"
NORDIC_TX = "6e400002-b5a3-f393-e0a9-e50e24dcca9e"
LOG = logging.getLogger("bleBms")
REPLY_TIMEOUT = 6
SAMPLE_INTERVAL = 18


def publish(mac, event, **fields):
    print(json.dumps({"mac": mac, "event": event, **fields}, allow_nan=False, separators=(",", ":")), flush=True)


def jbd_values(basic, cells):
    data = jbd_decode(basic, cells)
    return {
        "voltageV": data["Vmain"], "currentA": data["Imain"], "powerW": data["PowerW"],
        "socPct": data["SoC"], "remainingAh": data["RemainAh"], "nominalAh": data["NominalAh"],
        "cellsV": data["CellVoltages"], "temperaturesC": data["Temperatures"],
        "cycles": data["NumberCycles"], "protectionCode": data["ProtectState"],
        "protections": data["ProtectStateText"].split(",") if data["ProtectState"] else [],
        "chargingEnabled": data["ChargingEnabled"], "dischargingEnabled": data["DischargingEnabled"],
        "firmware": data["SoftwareVersion"],
    }


def supervolt_values(frame):
    if len(frame) != 128 or frame[:1] != b":" or frame[-1:] != b"~":
        raise ValueError("Invalid Supervolt realtime frame")
    number = lambda start, end: int(frame[start:end], 16)
    slots = [number(start, start + 4) for start in range(25, 89, 4)]
    populated = [index + 1 for index, value in enumerate(slots) if 0 < value <= 6000]
    if not populated:
        raise ValueError("Supervolt cell slots are empty")
    cells = [value / 1000 for value in slots[:max(4, max(populated))]]
    charging, discharging = number(89, 93) / 100, number(93, 97) / 100
    soc, alarm = number(123, 125), number(109, 111)
    if max(cells) > 6 or max(charging, discharging) > 500 or soc > 100:
        raise ValueError("Implausible Supervolt telemetry")
    voltage, current = round(sum(cells), 3), round(charging - discharging, 2)
    return {
        "voltageV": voltage, "currentA": current, "powerW": round(voltage * current, 2),
        "socPct": soc, "cellsV": cells,
        "temperaturesC": [number(start, start + 2) - 40 for start in range(97, 105, 2)],
        "protectionCode": alarm, "protections": [f"Alarm 0x{alarm:02X}"] if alarm else [],
        "workingState": number(105, 109),
    }


class SupervoltReader:
    def __init__(self, client, writer):
        self.client, self.writer = client, writer
        self.buffer = bytearray()
        self.pending = None
        self.capacities = {}
        self.next_capacity_read = 0

    def notification(self, _, value):
        if not self.pending:
            return
        length, future = self.pending
        self.buffer.extend(value)
        while b"~" in self.buffer:
            end = self.buffer.index(b"~") + 1
            start = self.buffer.rfind(b":", 0, end)
            frame = bytes(self.buffer[start:end]) if start >= 0 else b""
            del self.buffer[:end]
            if len(frame) == length and not future.done():
                future.set_result(frame)
        if len(self.buffer) > 256:
            self.buffer.clear()

    async def request(self, request, length):
        self.buffer.clear()
        future = asyncio.get_running_loop().create_future()
        self.pending = length, future
        try:
            response = "write-without-response" not in self.writer.properties
            await asyncio.wait_for(self.client.write_gatt_char(self.writer, request, response=response), REPLY_TIMEOUT)
            return await asyncio.wait_for(future, REPLY_TIMEOUT)
        finally:
            self.pending = None

    async def sample(self):
        values = supervolt_values(await self.request(b":000250000E03~", 128))
        return {**values, **self.capacities}

    async def refresh_capacity(self):
        now = asyncio.get_running_loop().time()
        if now < self.next_capacity_read:
            return
        self.next_capacity_read = now + 300
        try:
            frame = await self.request(b":001031000E05~", 30)
            remaining, complete, nominal = (int(frame[pos:pos + 4], 16) / 10 for pos in (15, 19, 23))
            self.capacities = {"remainingAh": remaining, "nominalAh": nominal or complete or None}
        except (TimeoutError, ValueError):
            LOG.debug("Supervolt capacity response unavailable")


async def read_jbd(reader):
    basic = await reader.query(3)
    cells = await reader.query(4)
    return jbd_values(basic, cells)


async def first_jbd_sample(reader, notify):
    # Some JBD modules need time after enabling notifications before UART replies arrive.
    await asyncio.sleep(0.6)
    try:
        return await read_jbd(reader)
    except TimeoutError:
        with contextlib.suppress(Exception):
            await asyncio.wait_for(reader.client.read_gatt_char(notify), 2)
        return await read_jbd(reader)


async def discover_reader(client, profile):
    candidates = [
        ("jbd", RX, TX),
        ("supervolt-flybat", NORDIC_RX, NORDIC_TX),
        ("supervolt-flybat", RX, TX),
        ("supervolt-flybat", TX, RX),
    ]
    candidates.sort(key=lambda entry: entry[0] != profile)
    for kind, notify_uuid, write_uuid in candidates:
        notify = client.services.get_characteristic(notify_uuid)
        writer = client.services.get_characteristic(write_uuid)
        if not notify or not writer or not {"notify", "indicate"}.intersection(notify.properties):
            continue
        if not {"write", "write-without-response"}.intersection(writer.properties):
            continue
        reader = JbdReader(client, REPLY_TIMEOUT) if kind == "jbd" else SupervoltReader(client, writer)
        sample = (lambda: read_jbd(reader)) if kind == "jbd" else reader.sample
        try:
            await asyncio.wait_for(client.start_notify(notify, reader.notification), REPLY_TIMEOUT)
            if kind == "jbd":
                values = await asyncio.wait_for(first_jbd_sample(reader, notify), REPLY_TIMEOUT * 4 + 6)
            else:
                values = await asyncio.wait_for(sample(), REPLY_TIMEOUT * 2 + 2)
            return kind, reader, sample, values
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            LOG.debug("%s did not return valid telemetry: %s", kind, exc)
            if not client.is_connected:
                raise
            with contextlib.suppress(Exception):
                await asyncio.wait_for(client.stop_notify(notify), 3)
    raise ValueError("No supported BMS telemetry response")


async def disconnect_address(mac):
    with contextlib.suppress(OSError):
        proc = await asyncio.create_subprocess_exec(
            "bluetoothctl", "disconnect", mac,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
        )
        try:
            await asyncio.wait_for(proc.wait(), 4)
        except TimeoutError:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
            await proc.wait()


async def session(mac, profile, stop):
    disconnected = asyncio.Event()
    client = None
    lost = False

    async def prepare():
        await disconnect_address(mac)
        await asyncio.sleep(5)

    try:
        async with ble_connection_slot(mac, stop, prepare=prepare) as adapter:
            target = await cached_bluez_device(mac, adapter)
            client = BleakClient(target, timeout=20, bluez={"adapter": adapter} if adapter else {},
                                 disconnected_callback=lambda _: disconnected.set())
            await asyncio.wait_for(client.connect(), 22)
            kind, reader, sample, values = await discover_reader(client, profile)
        while not stop.is_set():
            publish(mac, "sample", protocol=kind, data=values,
                    receivedAt=datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds"))
            if isinstance(reader, SupervoltReader):
                await reader.refresh_capacity()
            try:
                await asyncio.wait_for(disconnected.wait(), SAMPLE_INTERVAL)
                raise ConnectionError("BLE link lost")
            except TimeoutError:
                pass
            values = await asyncio.wait_for(sample(), REPLY_TIMEOUT * 2 + 2)
    except asyncio.CancelledError:
        raise
    except Exception as error:
        lost = not stop.is_set()
        if lost:
            LOG.warning("%s: %s: %s", mac, type(error).__name__, error)
            publish(mac, "unavailable", reason="telemetry" if client and client.is_connected else "connection")
    finally:
        if client is not None:
            with contextlib.suppress(Exception):
                await asyncio.wait_for(client.disconnect(), 6)
        if lost:
            await disconnect_address(mac)
    return 1 if lost else 0


async def run(mac, profile, node_red):
    stop = asyncio.Event()
    _install_stop_handlers(stop)
    if node_red:
        _stop_with_parent(stop)
    if stop.is_set():
        return 0
    publish(mac, "started", pid=os.getpid())
    task = asyncio.create_task(session(mac, profile, stop))
    stop_task = asyncio.create_task(stop.wait())
    try:
        await asyncio.wait((task, stop_task), return_when=asyncio.FIRST_COMPLETED)
        if task.done():
            return await task
        task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await task
        return 0
    finally:
        stop_task.cancel()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mac", type=str.upper)
    parser.add_argument("--profile", required=True, choices=("jbd", "supervolt-flybat"))
    parser.add_argument("--node-red", action="store_true")
    args = parser.parse_args()
    if not MAC.fullmatch(args.mac):
        parser.error("invalid BLE MAC address")
    logging.basicConfig(level=logging.INFO)
    lock = "/run/lock/vanpi-bms-" + args.mac.replace(":", "") + ".lock"
    fd = os.open(lock, os.O_RDONLY | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            LOG.info("Reader für %s läuft bereits", args.mac)
            return os.EX_TEMPFAIL
        return asyncio.run(run(args.mac, args.profile, args.node_red))
    finally:
        os.close(fd)


if __name__ == "__main__":
    sys.exit(main())
