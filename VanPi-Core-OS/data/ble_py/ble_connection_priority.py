"""Use the central Node-RED priority window for internal Bluetooth connections."""

import asyncio
import contextlib
import fcntl
import json
import logging
import os
import time
import uuid
from pathlib import Path

import paho.mqtt.client as mqtt
from bleak.backends.bluezdbus.manager import get_global_bluez_manager
from bleak.exc import BleakError


REQUEST = "pkw/cmnd/hw/ble/priority"
RESPONSE = "pkw/stat/hw/ble/priority"
SERVICE = Path("/etc/systemd/system/vanpi-ble-priority.service")
LOG = logging.getLogger(__name__)


def internal_adapter(adapter):
    if not adapter:
        return False
    controller = Path("/sys/class/bluetooth") / adapter
    if not controller.is_dir():
        return False
    bus_path = controller.resolve().parts
    return any(part.startswith("serial") for part in bus_path) and not any(
        part.startswith("usb") for part in bus_path
    )


async def connection_adapter(adapter=None, device=None):
    details = getattr(device, "details", None)
    if isinstance(details, dict):
        path = details.get("path", "")
        if isinstance(path, str) and path.startswith("/org/bluez/hci"):
            return path.split("/")[3]
    if adapter:
        return adapter
    try:
        manager = await asyncio.wait_for(get_global_bluez_manager(), 3)
        return manager.get_default_adapter().rsplit("/", 1)[-1]
    except (BleakError, OSError, TimeoutError) as error:
        LOG.debug("Cannot resolve Bluetooth adapter for priority: %s", error)
        return None


def exchange(action, request_id, mac):
    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2)
    client.connect_timeout = 2
    result = None

    def received(_client, _userdata, message):
        nonlocal result
        try:
            data = json.loads(message.payload)
        except (ValueError, UnicodeError):
            return
        if (not message.retain and isinstance(data, dict)
                and data.get("requestId") == request_id and data.get("action") == action):
            result = data.get("ok") is True

    def subscribed(connection, _userdata, _mid, reasons, _properties):
        if reasons and not reasons[0].is_failure:
            connection.publish(REQUEST, json.dumps({
                "action": action, "requestId": request_id, "mac": mac.upper(),
            }), qos=1, retain=False)

    client.on_connect = lambda connection, _, __, reason, ___: (
        connection.subscribe(RESPONSE, qos=1) if not reason.is_failure else None
    )
    client.on_subscribe = subscribed
    client.on_message = received
    try:
        client.connect("127.0.0.1", 1883, keepalive=15)
        deadline = time.monotonic() + 8
        while result is None and time.monotonic() < deadline:
            if client.loop(timeout=0.2) != mqtt.MQTT_ERR_SUCCESS:
                break
    except (OSError, ValueError) as error:
        LOG.debug("BLE priority MQTT exchange failed: %s", error)
    finally:
        client.disconnect()
    return result is True


async def exchange_priority(action, request_id, mac):
    # A cancelled startup still sends its matching end after begin has finished.
    pending = asyncio.create_task(asyncio.to_thread(exchange, action, request_id, mac))
    try:
        return await asyncio.shield(pending)
    except asyncio.CancelledError:
        await pending
        raise


@contextlib.asynccontextmanager
async def ble_connection_slot(mac, stop_event, adapter=None, prepare=None, device=None):
    fd = os.open("/run/lock/vanpi-ble-connect.lock", os.O_RDONLY | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    try:
        while not stop_event.is_set():
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                await asyncio.sleep(0.2)
            else:
                break
        if stop_event.is_set():
            raise asyncio.CancelledError
        if prepare is not None:
            await prepare()
        if stop_event.is_set():
            raise asyncio.CancelledError

        selected = await connection_adapter(adapter, device)
        if not SERVICE.is_file() or not internal_adapter(selected):
            yield selected
            return

        request_id = uuid.uuid4().hex
        try:
            if not await exchange_priority("begin", request_id, mac):
                LOG.warning("No BLE priority confirmation for %s, connecting with the current setting", mac)
            if stop_event.is_set():
                raise asyncio.CancelledError
            yield selected
        finally:
            if not await exchange_priority("end", request_id, mac):
                LOG.debug("No BLE priority release confirmation for %s", mac)
    finally:
        os.close(fd)
