#!/usr/bin/env python3
"""Publish an expiring MQTT object for each discovered BLE device."""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import signal
import sys
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone

import paho.mqtt.client as mqtt
from bleak import BleakScanner
from bleak.backends.device import BLEDevice
from bleak.backends.scanner import AdvertisementData
from bleak.exc import BleakError
from paho.mqtt.packettypes import PacketTypes
from paho.mqtt.properties import Properties

if sys.platform == "linux":
    from dbus_fast import BusType, Message, MessageType, Variant
    from dbus_fast.aio import MessageBus
    from dbus_fast.errors import DBusError

    try:
        from ble_connection_priority import SERVICE, ble_connection_slot, internal_adapter
    except ImportError:
        ble_connection_slot = None

DEVICE_ROOT = "pkw/tele/hw/ble/devices"
REGISTERED_TOPIC = "pkw/tele/hw/ble/registered"
DISCOVERY_REQUEST_TOPIC = "pkw/cmnd/hw/ble/discovery"
GOVEE_TOPIC_ROOT = "pkw/tele/sw/temp/govee/"
DEVICE_EXPIRY = 180
DEVICE_REFRESH = 30
DISCOVERY_INTERVAL = 120
DISCOVERY_START_DELAY = 5
DISCOVERY_WINDOW = 8
DISCOVERY_MIN_INTERVAL = 3
PUBLISH_CHECK_INTERVAL = 0.5
GOVEE_SCAN_INTERVAL = 10 * 60
GOVEE_SCAN_WINDOW = 20
BLUEZ = "org.bluez"
BLUEZ_ADAPTER = "org.bluez.Adapter1"
BLUEZ_LISTENER_PATTERN = "00:00:00:00:00:00"
DBUS_TIMEOUT = 5
POWER_UNIT_PREFIX = "JNB-T3-"
BATTERY_GUARD_UUID = "0000fff0-0000-1000-8000-00805f9b34fb"
BATTERY_GUARD_PROFILE = "intact-battery-monitor"
BATTERY_GUARD_FRAME_LIMIT = 8
MQTT_HOST = os.getenv("BLE_MQTT_HOST", "127.0.0.1")
MQTT_PORT = int(os.getenv("BLE_MQTT_PORT", "1883"))
MAC_RE = re.compile(r"(?:[0-9A-F]{2}:){5}[0-9A-F]{2}")
LOG = logging.getLogger("ble_publish")


@dataclass
class DiscoveredDevice:
    last_seen: float
    received_at: float = 0.0
    rssi: int | None = None
    last_published: float = float("-inf")
    pending: bool = True
    name: str | None = None
    service_uuids: set[str] = field(default_factory=set)
    service_data: dict[str, bytes] = field(default_factory=dict)
    manufacturer_data: dict[int, bytes] = field(default_factory=dict)
    service_data_timestamps: dict[str, float] = field(default_factory=dict)
    manufacturer_data_timestamps: dict[int, float] = field(default_factory=dict)


@dataclass
class GoveeTiming:
    next_scan: float
    last_measurement: float = 0.0


def iso_timestamp(seconds: float) -> str:
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


class BlueZDiscoveryError(Exception):
    pass


class BlueZDiscovery:
    """Give each Pattern its own D-Bus client because BlueZ merges client filters."""

    def __init__(self) -> None:
        self.path = ""
        self.sessions: dict[str, MessageBus] = {}

    async def call(self, bus: MessageBus, member: str, signature: str = "", body: list | None = None,
                   *, path: str | None = None, interface: str = BLUEZ_ADAPTER) -> list:
        reply = await asyncio.wait_for(bus.call(Message(
            destination=BLUEZ, path=path or self.path, interface=interface,
            member=member, signature=signature, body=body or [],
        )), DBUS_TIMEOUT)
        if reply.message_type == MessageType.ERROR:
            raise BlueZDiscoveryError(f"{member}: {reply.error_name} ({reply.body})")
        return reply.body

    async def connect(self) -> MessageBus:
        bus = MessageBus(bus_type=BusType.SYSTEM)
        try:
            return await asyncio.wait_for(bus.connect(), DBUS_TIMEOUT)
        except BaseException:
            bus.disconnect()
            raise

    async def adapter(self, require_pattern: bool = True) -> str:
        bus = await self.connect()
        try:
            objects, = await self.call(bus, "GetManagedObjects", path="/",
                                        interface="org.freedesktop.DBus.ObjectManager")
            for path, interfaces in sorted(objects.items()):
                properties = interfaces.get(BLUEZ_ADAPTER)
                if properties and properties["Powered"].value:
                    self.path = path
                    if require_pattern:
                        filters, = await self.call(bus, "GetDiscoveryFilters")
                        if "Pattern" not in filters:
                            raise BlueZDiscoveryError("BlueZ does not support the Pattern discovery filter")
                    return path.rsplit("/", 1)[1]
            raise BlueZDiscoveryError("No powered BlueZ adapter found")
        finally:
            bus.disconnect()

    async def sync(self, patterns: set[str]) -> None:
        for pattern in sorted(patterns - self.sessions.keys()):
            bus = await self.connect()
            self.sessions[pattern] = bus
            await self.call(bus, "SetDiscoveryFilter", "a{sv}", [{
                "Transport": Variant("s", "le"),
                "DuplicateData": Variant("b", True),
                "Pattern": Variant("s", pattern),
            }])
            await self.call(bus, "StartDiscovery")
        for pattern in self.sessions.keys() - patterns:
            bus = self.sessions.pop(pattern)
            try:
                await self.call(bus, "StopDiscovery")
            finally:
                bus.disconnect()

    def close(self) -> None:
        for bus in self.sessions.values():
            bus.disconnect()
        self.sessions.clear()


class BlueZManufacturerReports:
    """Receive actual ManufacturerData changes for registered Govee devices."""

    def __init__(self, adapter: str, receive) -> None:
        self.adapter = adapter
        self.receive = receive
        self.bus = None
        self.addresses: set[str] = set()

    def on_signal(self, message) -> None:
        if message.message_type != MessageType.SIGNAL or message.member != "PropertiesChanged":
            return
        address = message.path.rsplit("/dev_", 1)[-1].replace("_", ":")
        if address not in self.addresses:
            return
        manufacturer = message.body[1].get("ManufacturerData")
        if manufacturer is not None:
            self.receive(address, {company: bytes(value.value) for company, value in manufacturer.value.items()})

    async def sync(self, addresses: set[str]) -> None:
        if addresses == self.addresses:
            return
        if not addresses:
            self.close()
            return
        controller = BlueZDiscovery()
        if self.bus is None:
            self.bus = await controller.connect()
            self.bus.add_message_handler(self.on_signal)

        async def change_match(method, address):
            path = f"/org/bluez/{self.adapter}/dev_{address.replace(':', '_')}"
            rule = ("type='signal',sender='org.bluez',interface='org.freedesktop.DBus.Properties',"
                    f"member='PropertiesChanged',path='{path}',arg0='org.bluez.Device1'")
            reply = await asyncio.wait_for(self.bus.call(Message(
                destination="org.freedesktop.DBus", path="/org/freedesktop/DBus", interface="org.freedesktop.DBus",
                member=method, signature="s", body=[rule],
            )), DBUS_TIMEOUT)
            if reply.message_type == MessageType.ERROR:
                raise BlueZDiscoveryError(f"{method}: {reply.error_name}")

        for address in self.addresses - addresses:
            await change_match("RemoveMatch", address)
            self.addresses.remove(address)
        for address in addresses - self.addresses:
            await change_match("AddMatch", address)
            self.addresses.add(address)

    def close(self) -> None:
        if self.bus is not None:
            self.bus.disconnect()
            self.bus = None
        self.addresses.clear()


class Publisher:
    def __init__(self) -> None:
        self.mqtt = mqtt.Client(
            mqtt.CallbackAPIVersion.VERSION2, client_id="ble-publish", protocol=mqtt.MQTTv5
        )
        self.mqtt.enable_logger(LOG)
        self.devices: dict[str, DiscoveredDevice] = {}
        self.registered: set[str] = set()
        self.battery_guards: set[str] = set()
        self.govee: dict[str, GoveeTiming] = {}
        self.govee_reports: BlueZManufacturerReports | None = None
        self.govee_priority_after = 0.0
        self.last_discovery = float("-inf")
        self.next_discovery = time.monotonic() + DISCOVERY_START_DELAY
        self.discovery_requested = False
        self.discovery_window: float | None = None
        self.filtered = False
        self.device_properties = Properties(PacketTypes.PUBLISH)
        self.device_properties.MessageExpiryInterval = DEVICE_EXPIRY

    def mqtt_message(self, topic: str, payload: bytes, retained: bool) -> None:
        now = time.monotonic()
        if topic.startswith(GOVEE_TOPIC_ROOT):
            if not retained:
                self.govee_measurement(topic, payload, now)
            return
        if topic == DISCOVERY_REQUEST_TOPIC:
            if not retained:
                self.discovery_requested = True
            return

        if topic != REGISTERED_TOPIC:
            return
        try:
            profiles = json.loads(payload)["devices"]
            if not isinstance(profiles, dict) or any(not isinstance(devices, dict) for devices in profiles.values()):
                raise ValueError("invalid profiles")
            registered = {
                address.upper() for devices in profiles.values() for address in devices
                if MAC_RE.fullmatch(address.upper())
            }
        except (ValueError, KeyError, TypeError):
            LOG.warning("Ignoring invalid BLE registry snapshot")
            return
        added = registered - self.registered
        self.registered = registered
        self.battery_guards = {
            address.upper() for address in profiles.get(BATTERY_GUARD_PROFILE, {})
            if address.upper() in registered
        }
        govee = {
            address.upper(): self.govee.get(address.upper(), GoveeTiming(now + GOVEE_SCAN_INTERVAL))
            for address in profiles.get("govee", {}) if address.upper() in registered
        }
        for address in govee.keys() - self.govee.keys():
            device = self.devices.get(address)
            if device is not None and self.govee_reports is not None:
                device.manufacturer_data.clear()
                device.manufacturer_data_timestamps.clear()
        self.govee = govee
        for address in added:
            device = self.devices.get(address)
            if device and now - device.last_seen < DEVICE_EXPIRY:
                device.pending = True
                if self.mqtt.is_connected():
                    self.publish_device(address, device, now)

    def govee_measurement(self, topic: str, payload: bytes, now: float) -> None:
        try:
            data = json.loads(payload)
            address = data["mac"]
            timing = self.govee.get(address)
            if timing is None or topic != GOVEE_TOPIC_ROOT + address.replace(":", ""):
                return
            measured = datetime.fromisoformat(data["timestamp"].replace("Z", "+00:00")).timestamp()
        except (ValueError, KeyError, TypeError, AttributeError, OverflowError):
            return
        age = time.time() - measured
        if measured <= timing.last_measurement or age < -5 or age >= 30 * 60:
            return
        timing.last_measurement = measured
        timing.next_scan = now + max(0, GOVEE_SCAN_INTERVAL - age)

    def govee_manufacturer(self, address: str, manufacturer: dict[int, bytes]) -> None:
        if address not in self.govee or not manufacturer:
            return
        now = time.monotonic()
        device = self.devices.setdefault(address, DiscoveredDevice(last_seen=now))
        device.last_seen = now
        device.received_at = time.time()
        device.manufacturer_data.update(manufacturer)
        device.manufacturer_data_timestamps.update(dict.fromkeys(manufacturer, device.received_at))
        if manufacturer.keys() & {1, 0x8801, 0xec88}:
            device.pending = True

    def advertisement(self, scanner_device: BLEDevice, data: AdvertisementData) -> None:
        address = scanner_device.address.strip().replace("-", ":").upper()
        if not MAC_RE.fullmatch(address) or not self.mqtt.is_connected():
            return
        registered = address in self.registered
        if self.filtered and not registered and self.discovery_window is None:
            return

        now = time.monotonic()
        device = self.devices.get(address)
        if device is None or now - device.last_seen >= DEVICE_EXPIRY:
            device = self.devices[address] = DiscoveredDevice(last_seen=now)
        device.last_seen = now
        received_at = device.received_at = time.time()
        device.rssi = data.rssi
        name = data.local_name
        if name and name.upper().startswith(POWER_UNIT_PREFIX):
            suffix = name[len(POWER_UNIT_PREFIX):].lstrip()
            name = f"Pekaway Power Unit - {suffix}"
        if name and name != device.name:
            device.name = name
            device.pending = True
        for uuid in data.service_uuids:
            uuid = uuid.lower()
            if uuid not in device.service_uuids:
                device.service_uuids.add(uuid)
                device.pending = True
        for uuid, value in data.service_data.items():
            uuid = uuid.lower()
            device.service_data_timestamps[uuid] = received_at
            if device.service_data.get(uuid) != value:
                device.service_data[uuid] = value
                device.pending = True
        manufacturer = {} if address in self.govee and self.govee_reports is not None else data.manufacturer_data
        for company, value in manufacturer.items():
            device.manufacturer_data_timestamps[company] = received_at
            if device.manufacturer_data.get(company) != value:
                device.manufacturer_data[company] = value
                device.pending = True
        if data.manufacturer_data and (address in self.battery_guards or (
            (device.name or "").strip().casefold() == "battery guard" and BATTERY_GUARD_UUID in device.service_uuids
        )):
            self.limit_battery_guard_frames(device)

        if registered and (device.pending or now - device.last_published >= DEVICE_REFRESH):
            self.publish_device(address, device, now)

    def limit_battery_guard_frames(self, device: DiscoveredDevice) -> None:
        # Battery Guard reuses the ID bytes as part of the encrypted frame.
        candidates = [company for company, value in device.manufacturer_data.items()
                      if company != 0x004C and len(value) == 14]
        if len(candidates) <= BATTERY_GUARD_FRAME_LIMIT:
            return
        candidates.sort(key=device.manufacturer_data_timestamps.__getitem__, reverse=True)
        for company in candidates[BATTERY_GUARD_FRAME_LIMIT:]:
            del device.manufacturer_data[company]
            del device.manufacturer_data_timestamps[company]

    def publish_device(self, address: str, device: DiscoveredDevice, now: float) -> None:
        # Encode only the snapshot that goes to MQTT. Raw bytes and per-field
        # reception times were updated as packets arrived, including duplicates.
        payload = {
            "mac": address,
            "name": device.name,
            "rssi": device.rssi,
            "timestamp": iso_timestamp(device.received_at),
            "service_uuids": sorted(device.service_uuids),
            "service_data_uuids": sorted(device.service_data),
            "manufacturer_ids": sorted(device.manufacturer_data),
            "service_data": {uuid: value.hex() for uuid, value in device.service_data.items()},
            "manufacturer_data_by_id": {company: value.hex() for company, value in device.manufacturer_data.items()},
            "service_data_timestamps": {
                uuid: iso_timestamp(stamp) for uuid, stamp in device.service_data_timestamps.items()
            },
            "manufacturer_data_timestamps": {
                company: iso_timestamp(stamp) for company, stamp in device.manufacturer_data_timestamps.items()
            },
        }
        topic = f"{DEVICE_ROOT}/{address.replace(':', '')}"
        # A discovery request can resend a previously seen device. Its broker
        # lifetime still ends three minutes after the last real reception.
        expiry = DEVICE_EXPIRY - int(now - device.last_seen)
        properties = self.device_properties
        if expiry < DEVICE_EXPIRY:
            properties = Properties(PacketTypes.PUBLISH)
            properties.MessageExpiryInterval = max(1, expiry)
        result = self.mqtt.publish(
            topic,
            json.dumps(payload, ensure_ascii=False, separators=(",", ":")),
            qos=0,
            retain=True,
            properties=properties,
        )
        if result.rc == mqtt.MQTT_ERR_SUCCESS:
            device.pending = False
            device.last_published = now

    def publish_due(self, now: float) -> None:
        connected = self.mqtt.is_connected()
        for address, device in list(self.devices.items()):
            if now - device.last_seen >= DEVICE_EXPIRY:
                del self.devices[address]
                continue
            if connected and address in self.registered and device.pending:
                self.publish_device(address, device, now)

    def publish_discovery(self, now: float, observed_since: float = float("-inf")) -> None:
        if not self.mqtt.is_connected():
            return
        for address, device in self.devices.items():
            if address in self.registered or device.last_seen < observed_since:
                continue
            if now - device.last_seen < DEVICE_EXPIRY:
                self.publish_device(address, device, now)
        self.last_discovery = now

    async def update_discovery(self, now: float, controller: BlueZDiscovery | None) -> None:
        # Coalesce dashboard requests, but return the cached observations before a fresh window.
        requested = self.discovery_requested and now - self.last_discovery >= DISCOVERY_MIN_INTERVAL
        if requested:
            self.discovery_requested = False
            self.publish_discovery(now)
        if controller is None:
            if now >= self.next_discovery:
                if not requested:
                    self.publish_discovery(now)
                self.next_discovery = now + DISCOVERY_INTERVAL
            return

        if self.discovery_window is not None and now - self.discovery_window >= DISCOVERY_WINDOW:
            started = self.discovery_window
            self.discovery_window = None
            self.publish_discovery(now, observed_since=started)
        if self.discovery_window is None and (requested or now >= self.next_discovery):
            self.discovery_window = now
            self.next_discovery = now + DISCOVERY_INTERVAL
        patterns = self.registered | {""} if self.discovery_window is not None else self.registered
        await controller.sync(patterns)

    async def govee_scan_window(self, stop_event: asyncio.Event, adapter: str) -> None:
        now = time.monotonic()
        due = {mac: timing for mac, timing in self.govee.items() if timing.next_scan <= now}
        if not due:
            return
        try:
            async with ble_connection_slot(min(due), stop_event, adapter):
                started = time.monotonic()
                self.govee_priority_after = started + GOVEE_SCAN_INTERVAL
                deadline = started + GOVEE_SCAN_WINDOW
                while (not stop_event.is_set() and time.monotonic() < deadline
                       and any(self.govee.get(mac) is timing and timing.next_scan <= now for mac, timing in due.items())):
                    await asyncio.sleep(PUBLISH_CHECK_INTERVAL)
        except OSError as error:
            LOG.warning("Govee active-scan priority unavailable: %s", error)
            self.govee_priority_after = time.monotonic() + GOVEE_SCAN_INTERVAL

    async def publish_loop(
        self, stop_event: asyncio.Event, controller: BlueZDiscovery | None = None, adapter: str | None = None
    ) -> None:
        govee_priority = False
        if sys.platform == "linux":
            if adapter is None:
                adapter = await BlueZDiscovery().adapter(require_pattern=False)
            self.govee_reports = BlueZManufacturerReports(adapter, self.govee_manufacturer)
            govee_priority = ble_connection_slot is not None and SERVICE.is_file() and internal_adapter(adapter)
        govee_scan = None
        next_report_retry = 0.0
        try:
            while not stop_event.is_set():
                now = time.monotonic()
                if self.govee_reports is not None and now >= next_report_retry:
                    try:
                        await self.govee_reports.sync(set(self.govee))
                    except (BlueZDiscoveryError, DBusError, OSError, asyncio.TimeoutError) as error:
                        LOG.warning("Govee manufacturer reports unavailable: %s", error)
                        self.govee_reports.close()
                        next_report_retry = now + DEVICE_REFRESH
                self.publish_due(now)
                await self.update_discovery(now, controller)
                if (govee_priority and now >= self.govee_priority_after and self.mqtt.is_connected()
                        and any(timing.next_scan <= now for timing in self.govee.values())):
                    if govee_scan is None or govee_scan.done():
                        if govee_scan is not None:
                            govee_scan.result()
                        govee_scan = asyncio.create_task(self.govee_scan_window(stop_event, adapter))
                try:
                    await asyncio.wait_for(stop_event.wait(), PUBLISH_CHECK_INTERVAL)
                except asyncio.TimeoutError:
                    pass
        finally:
            if govee_scan is not None:
                govee_scan.cancel()
                await asyncio.gather(govee_scan, return_exceptions=True)
            if self.govee_reports is not None:
                self.govee_reports.close()
                self.govee_reports = None

    async def scan_filtered(self, stop_event: asyncio.Event) -> None:
        controller = BlueZDiscovery()
        self.filtered = True
        try:
            adapter = await controller.adapter()
            # Signals are shared. This Bleak client consumes them while the separate
            # clients above decide which addresses BlueZ reports.
            async with BleakScanner(self.advertisement, bluez={
                "adapter": adapter, "filters": {"DuplicateData": True, "Pattern": BLUEZ_LISTENER_PATTERN},
            }):
                LOG.info("BlueZ address filters active on %s", adapter)
                await self.publish_loop(stop_event, controller, adapter)
        finally:
            controller.close()
            self.discovery_window = None
            self.filtered = False

    async def run(self, stop_event: asyncio.Event) -> None:
        loop = asyncio.get_running_loop()

        def connected(client, _userdata, _flags, reason_code, _properties) -> None:
            if reason_code.is_failure:
                return
            loop.call_soon_threadsafe(lambda: self.registered.clear())
            client.subscribe([(REGISTERED_TOPIC, 1), (DISCOVERY_REQUEST_TOPIC, 1), (GOVEE_TOPIC_ROOT + "+", 0)])

        def received(_client, _userdata, message) -> None:
            loop.call_soon_threadsafe(self.mqtt_message, message.topic, message.payload, message.retain)

        self.mqtt.on_connect = connected
        self.mqtt.on_message = received
        self.mqtt.connect_async(MQTT_HOST, MQTT_PORT, 60)
        self.mqtt.loop_start()
        try:
            if sys.platform == "linux" and os.getenv("BLE_SCAN_FILTERED", "1") != "0":
                try:
                    await self.scan_filtered(stop_event)
                    return
                except (BlueZDiscoveryError, BleakError, DBusError, OSError, asyncio.TimeoutError) as error:
                    LOG.warning("BlueZ address filtering unavailable, using continuous discovery: %s", error)
                    self.next_discovery = time.monotonic() + DISCOVERY_START_DELAY
            if stop_event.is_set():
                return
            async with BleakScanner(self.advertisement, bluez={"filters": {"DuplicateData": True}}):
                LOG.info("Continuous BLE discovery active on %s/<MAC>", DEVICE_ROOT)
                await self.publish_loop(stop_event)
        finally:
            self.mqtt.disconnect()
            self.mqtt.loop_stop()


async def run() -> None:
    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    if os.name != "nt":
        loop.add_signal_handler(signal.SIGTERM, stop_event.set)
    await Publisher().run(stop_event)


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    try:
        asyncio.run(run())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
