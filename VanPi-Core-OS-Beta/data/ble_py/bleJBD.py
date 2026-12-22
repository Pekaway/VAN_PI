"""Read-only JBD BLE reader; legacy VanPi JSON and -d/-v CLI preserved.

Protocol references: github.com/FurTrader/OverkillSolarBMS and
github.com/fl4p/batmon-ha (JBD framing/register layout). No factory or MOS writes.
"""
import argparse
import asyncio
import contextlib
import datetime
import json
import logging
import re
import signal
import sys

from bleak import BleakClient, BleakScanner

RX = '0000ff01-0000-1000-8000-00805f9b34fb'
TX = '0000ff02-0000-1000-8000-00805f9b34fb'
LOG = logging.getLogger('jbd')
PROTECTIONS = ('CellBlockOverVolt', 'CellBlockUnderVol', 'BatteryOverVol',
               'BatteryUnderVol', 'ChargingOverTemp', 'ChargingLowTemp',
               'DischargingOverTemp', 'DischargingLowTemp', 'ChargingOverCurrent',
               'DischargingOverCurrent', 'ShortCircuit', 'ForeEndICError',
               'MOSSoftwareLockIn')


def command(register):
    if register not in (3, 4, 5):
        raise ValueError('Only telemetry reads are supported')
    return bytes((0xdd, 0xa5, register, 0)) + ((-register) & 65535).to_bytes(2, 'big') + b'\x77'


class Frames:
    def __init__(self):
        self.buffer = bytearray()

    def feed(self, data):
        self.buffer.extend(data)
        result = []
        while self.buffer:
            start = self.buffer.find(0xdd)
            if start < 0:
                self.buffer.clear()
                break
            del self.buffer[:start]
            if len(self.buffer) < 4:
                break
            length = self.buffer[3] + 7
            if len(self.buffer) < length:
                break
            frame = bytes(self.buffer[:length])
            checksum = (-sum(frame[2:-3])) & 65535
            if frame[-1] != 0x77 or int.from_bytes(frame[-3:-1], 'big') != checksum:
                LOG.warning('Discarding invalid JBD frame')
                del self.buffer[0]
                continue
            del self.buffer[:length]
            result.append((frame[1], frame[2], frame[4:-3]))
        return result


def decode(basic, cells):
    if len(basic) < 23:
        raise ValueError('Short basic telemetry packet')
    u16 = lambda offset: int.from_bytes(basic[offset:offset + 2], 'big')
    count, ntc = basic[21], basic[22]
    if len(basic) < 23 + ntc * 2 or len(cells) != count * 2 or count == 0:
        raise ValueError('Temperature/cell count does not match packet length')
    temps = [round((u16(23 + 2 * i) - 2731) / 10, 1) for i in range(ntc)]
    voltages = [int.from_bytes(cells[i:i + 2], 'big') / 1000 for i in range(0, len(cells), 2)]
    faults = u16(16)
    active = [name for bit, name in enumerate(PROTECTIONS) if faults & (1 << bit)]
    unknown = faults & ~((1 << len(PROTECTIONS)) - 1)
    if unknown:
        active.append(f'UnknownProtection0x{unknown:04X}')
    current = int.from_bytes(basic[2:4], 'big', signed=True) / 100
    result = dict(Vmain=u16(0) / 100, Imain=current, RemainAh=u16(4) / 100,
                  NominalAh=u16(6) / 100, SoC=basic[19], NumberCycles=u16(8),
                  ProtectState=faults, ProtectStateBin=f'{faults:016b}',
                  ProtectStateText=','.join(active) or 'ok',
                  TempMOS=temps[0] if temps else None,
                  TempC1=temps[1] if len(temps) > 1 else None,
                  TempC2=temps[2] if len(temps) > 2 else None,
                  Temperatures=temps, CellCount=count, CellVoltages=voltages,
                  CellMinV=min(voltages), CellMaxV=max(voltages),
                  CellDeltaV=round(max(voltages) - min(voltages), 4),
                  BalanceState=u16(12) | (u16(14) << 16),
                  ChargingEnabled=bool(basic[20] & 1),
                  DischargingEnabled=bool(basic[20] & 2),
                  SoftwareVersion=f'{basic[18] >> 4}.{basic[18] & 15}',
                  PowerW=round(u16(0) / 100 * current, 2),
                  Timestamp=datetime.datetime.now(datetime.timezone.utc).isoformat())
    result.update({f'Vcell{i + 1}': value for i, value in enumerate(voltages)})
    return result


class Reader:
    def __init__(self, client, timeout):
        self.client, self.timeout = client, timeout
        self.frames = Frames()
        self.pending = None
        self.writer = client.services.get_characteristic(TX)
        if self.writer is None or client.services.get_characteristic(RX) is None:
            raise ValueError('JBD FF01/FF02 characteristics are missing')

    def notification(self, _, data):
        LOG.debug('RX %s', data.hex())
        for register, status, payload in self.frames.feed(data):
            if self.pending and self.pending[0] == register:
                future = self.pending[1]
                if not future.done():
                    if status:
                        future.set_exception(ValueError(f'JBD rejected register {register:02x}: {status:02x}'))
                    else:
                        future.set_result(payload)

    async def query(self, register):
        self.frames.buffer.clear()
        future = asyncio.get_running_loop().create_future()
        self.pending = register, future
        try:
            await self.client.write_gatt_char(self.writer, command(register),
                                            response='write-without-response' not in self.writer.properties)
            return await asyncio.wait_for(future, self.timeout)
        finally:
            self.pending = None


async def pause(stop, seconds):
    with contextlib.suppress(asyncio.TimeoutError):
        await asyncio.wait_for(stop.wait(), seconds)


async def run(args):
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop.set)
    task = asyncio.create_task(poll(args, stop))
    waiter = asyncio.create_task(stop.wait())
    try:
        done, _ = await asyncio.wait((task, waiter), return_when=asyncio.FIRST_COMPLETED)
        if task in done:
            return await task
        task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await task
        return 0
    finally:
        waiter.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await waiter


async def poll(args, stop):
    delay, attempts = 3, 0
    while not stop.is_set():
        client = None
        try:
            attempts += 1
            LOG.info('Connecting to %s (attempt %s)', args.device, attempts)
            options = {'adapter': args.adapter} if args.adapter else {}
            device = await BleakScanner.find_device_by_address(args.device, timeout=10, **options)
            if device is None:
                raise ConnectionError('BMS not advertising / out of range')
            client = BleakClient(device, timeout=args.connect_timeout, **options)
            await client.connect()
            reader = Reader(client, args.timeout)
            await client.start_notify(RX, reader.notification)
            LOG.info('JBD notifications ready')
            while client.is_connected and not stop.is_set():
                basic = await reader.query(3)
                cells = await reader.query(4)
                sample = decode(basic, cells)
                sample['Address'] = args.device.upper()
                # One complete JSON object per write for Node-RED spawn output.
                print(json.dumps(sample, allow_nan=False), flush=True)
                delay = 3
                if args.once:
                    return 0
                await pause(stop, args.time)
            if not stop.is_set():
                raise ConnectionError('BMS disconnected')
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            # The legacy Node-RED stderr filter kills the reader on "Error".
            # Recoverable connection issues are handled by our reconnect loop.
            detail = re.sub('error', 'issue', str(exc), flags=re.IGNORECASE)
            LOG.warning('BMS read failed: %s: %s', type(exc).__name__.replace('Error', 'Issue'), detail,
                        exc_info=args.verbose > 1)
            if args.once:
                return 1
        finally:
            if client is not None:
                with contextlib.suppress(Exception):
                    await asyncio.wait_for(client.disconnect(), 6)
        await pause(stop, delay)
        delay = min(delay * 2, 30)
    return 0


def main():
    parser = argparse.ArgumentParser(description='Read-only JBD BMS BLE telemetry')
    parser.add_argument('-d', '--device', required=True, metavar='MAC')
    parser.add_argument('-v', '--verbose', action='count', default=0)
    parser.add_argument('--time', type=float, default=18, help='Polling interval in seconds')
    parser.add_argument('--timeout', type=float, default=8, help='Reply timeout')
    parser.add_argument('--connect-timeout', type=float, default=25)
    parser.add_argument('--adapter', help='Optional BlueZ adapter, e.g. hci0')
    parser.add_argument('--once', action='store_true', help='Read one sample then exit')
    args = parser.parse_args()
    if min(args.time, args.timeout, args.connect_timeout) <= 0:
        parser.error('Intervals and timeouts must be positive')
    logging.basicConfig(level=logging.DEBUG if args.verbose > 1 else logging.INFO,
                        format='%(asctime)s %(levelname)s %(name)s: %(message)s')
    return asyncio.run(run(args))


if __name__ == '__main__':
    sys.exit(main())
