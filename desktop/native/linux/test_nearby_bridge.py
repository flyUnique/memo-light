"""Exercise the helper process against a private D-Bus BlueZ fixture without a radio.

Run on Ubuntu:
    dbus-run-session -- /usr/bin/python3 -B desktop/native/linux/test_nearby_bridge.py
"""

import base64
from contextlib import contextmanager
import os
from pathlib import Path
import runpy
import select
import subprocess
from threading import Thread
import time
import unittest
from unittest.mock import patch

import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop, threads_init
from gi.repository import GLib

HELPER = Path(__file__).with_name("NearbyBridge")
PROTOCOL = runpy.run_path(str(HELPER))
BLUEZ = PROTOCOL["BLUEZ"]
ADAPTER = PROTOCOL["ADAPTER"]
DEVICE = PROTOCOL["DEVICE"]
GATT_MANAGER = PROTOCOL["GATT_MANAGER"]
GATT_SERVICE = PROTOCOL["GATT_SERVICE"]
GATT_CHARACTERISTIC = PROTOCOL["GATT_CHARACTERISTIC"]
PROPERTIES = PROTOCOL["PROPERTIES"]
ADVERTISEMENT_MANAGER = PROTOCOL["ADVERTISEMENT_MANAGER"]
ADVERTISEMENT = PROTOCOL["ADVERTISEMENT"]
OBJECT_MANAGER = PROTOCOL["OBJECT_MANAGER"]
L = PROTOCOL["SERVICES"]["L"]
W = PROTOCOL["SERVICES"]["W"]
OFFER = PROTOCOL["OFFER"]
REMOTE_OFFER = b"memolight-nearby:1:123abc00-0000-4000-8000-000000000000|" + b"A" * 43 + b"=|1999999999|255"
DOWNLINK = PROTOCOL["READ"]
UPLINK = PROTOCOL["WRITE"]
ADAPTER_PATH = "/org/bluez/hci0"
DEVICE_PATH = ADAPTER_PATH + "/dev_00_00_00_00_00_01"
SERVICE_PATH = DEVICE_PATH + "/service1"
MOCK = "org.memolight.Test"


class RemoteCharacteristic(dbus.service.Object):
    def __init__(self, bus, path, value):
        super().__init__(bus, path)
        self.value = value

    @dbus.service.method(GATT_CHARACTERISTIC, in_signature="a{sv}", out_signature="ay")
    def ReadValue(self, _options):
        return dbus.ByteArray(self.value)

    @dbus.service.method(GATT_CHARACTERISTIC, in_signature="aya{sv}", byte_arrays=True)
    def WriteValue(self, value, _options):
        if value != b"tls":
            raise ValueError("unexpected upstream bytes")

    @dbus.service.method(PROPERTIES, in_signature="ss", out_signature="v")
    def Get(self, _interface, name):
        if name == "MTU":
            return dbus.UInt16(247)
        raise ValueError("unknown property")


class Objects(dbus.service.Object):
    def __init__(self, bus, remote_mode):
        super().__init__(bus, "/")
        self.remote_mode = remote_mode
        self.peer = {
            "Address": "00:00:00:00:00:01",
            "AddressType": "public",
            "UUIDs": dbus.Array([remote_mode], signature="s"),
            "RSSI": dbus.Int16(-55),
        }
        self.remote = {
            SERVICE_PATH + "/offer": (OFFER, REMOTE_OFFER),
            SERVICE_PATH + "/read": (DOWNLINK, b"\x01reply"),
            SERVICE_PATH + "/write": (UPLINK, b""),
        }
        self.objects = [RemoteCharacteristic(bus, path, value) for path, (_, value) in self.remote.items()]

    @dbus.service.method(OBJECT_MANAGER, out_signature="a{oa{sa{sv}}}")
    def GetManagedObjects(self):
        result = {
            ADAPTER_PATH: {
                ADAPTER: {"Powered": True},
                ADVERTISEMENT_MANAGER: {"SupportedInstances": dbus.Byte(1)},
                GATT_MANAGER: {},
            },
            DEVICE_PATH: {DEVICE: self.peer},
            SERVICE_PATH: {GATT_SERVICE: {"UUID": self.remote_mode, "Device": dbus.ObjectPath(DEVICE_PATH)}},
        }
        result.update({
            path: {GATT_CHARACTERISTIC: {"UUID": uuid, "Service": dbus.ObjectPath(SERVICE_PATH)}}
            for path, (uuid, _) in self.remote.items()
        })
        return result

    @dbus.service.signal(OBJECT_MANAGER, signature="oa{sa{sv}}")
    def InterfacesAdded(self, _path, _interfaces):
        pass


class Device(dbus.service.Object):
    def __init__(self, bus, objects):
        super().__init__(bus, DEVICE_PATH)
        self.objects = objects

    @dbus.service.method(PROPERTIES, in_signature="ss", out_signature="v")
    def Get(self, _interface, name):
        return self.objects.peer.get(name, True)

    @dbus.service.method(PROPERTIES, in_signature="s", out_signature="a{sv}")
    def GetAll(self, _interface):
        return self.objects.peer


class Adapter(dbus.service.Object):
    def __init__(self, bus, remote_mode):
        super().__init__(bus, ADAPTER_PATH)
        self.bus = bus
        self.owner = None
        self.root = Objects(bus, remote_mode)
        self.device = Device(bus, self.root)
        self.characteristics = {}
        self.uuid = None
        self.local_name = None

    @dbus.service.method(ADAPTER, in_signature="a{sv}")
    def SetDiscoveryFilter(self, filters):
        if filters.get("Transport") != "le" or set(filters.get("UUIDs", ())) != {L, W}:
            raise ValueError("unexpected filters")

    @dbus.service.method(ADAPTER)
    def StartDiscovery(self):
        self.root.InterfacesAdded(DEVICE_PATH, {DEVICE: self.root.peer})

    @dbus.service.method(ADAPTER)
    def StopDiscovery(self):
        pass

    @dbus.service.method(GATT_MANAGER, in_signature="oa{sv}", sender_keyword="sender")
    def RegisterApplication(self, path, _options, sender):
        self.owner = sender
        proxy = self.bus.get_object(sender, path, introspect=False)
        declarations = proxy.GetManagedObjects(dbus_interface=OBJECT_MANAGER, timeout=3)
        self.characteristics = {
            interfaces[GATT_CHARACTERISTIC]["UUID"]: self.bus.get_object(sender, path, introspect=False)
            for path, interfaces in declarations.items()
            if GATT_CHARACTERISTIC in interfaces
        }

    @dbus.service.method(ADVERTISEMENT_MANAGER, in_signature="oa{sv}")
    def RegisterAdvertisement(self, path, _options):
        proxy = self.bus.get_object(self.owner, path, introspect=False)
        props = proxy.GetAll(ADVERTISEMENT, dbus_interface=PROPERTIES, timeout=3)
        self.uuid = props["ServiceUUIDs"][0]
        self.local_name = props["LocalName"]

    @dbus.service.method(ADVERTISEMENT_MANAGER, in_signature="o")
    def UnregisterAdvertisement(self, _path):
        self.uuid = ""

    @dbus.service.method(MOCK, out_signature="s")
    def LocalName(self):
        return self.local_name

    @dbus.service.method(MOCK, out_signature="s")
    def Mode(self):
        return self.uuid

    @dbus.service.method(MOCK, in_signature="sn", out_signature="ay")
    def Read(self, characteristic, offset):
        return self.characteristics[characteristic].ReadValue(
            dbus.Dictionary({
                "device": dbus.ObjectPath(DEVICE_PATH),
                "offset": dbus.UInt16(offset),
                "mtu": dbus.UInt16(23),
            }, signature="sv"), dbus_interface=GATT_CHARACTERISTIC, byte_arrays=True, timeout=3,
        )

    @dbus.service.method(MOCK, in_signature="ayo", byte_arrays=True)
    def Write(self, value, device):
        self.characteristics[UPLINK].WriteValue(
            value, dbus.Dictionary({"device": device}, signature="sv"),
            dbus_interface=GATT_CHARACTERISTIC, timeout=3,
        )


class TransferTest(unittest.TestCase):
    def test_read_offer_retries_transient_failures_once(self):
        class Characteristic:
            def __init__(self, frames):
                self.frames = list(frames)

            def ReadValue(self, *_args, **_kwargs):
                frame = self.frames.pop(0)
                if isinstance(frame, Exception):
                    raise frame
                return frame

        read = PROTOCOL["read_offer"]
        for bad in (b"", REMOTE_OFFER[:9], REMOTE_OFFER[:63], REMOTE_OFFER[:-3], TimeoutError()):
            self.assertEqual(read(Characteristic([bad, REMOTE_OFFER])), base64.b64encode(REMOTE_OFFER).decode())
        with self.assertRaises(OSError):
            read(Characteristic([b"", b"", REMOTE_OFFER]))
        with self.assertRaises(PermissionError):
            read(Characteristic([PermissionError(), REMOTE_OFFER]))


    def simulate(self, frames, write_time=0.001, short=False):
        writes, reads = [], []
        pending = iter(frames)

        class Pipe:
            def WriteValue(self, value, *_args, **_kwargs):
                writes.append(bytes(value))

            def ReadValue(self, *_args, **_kwargs):
                reads.append(len(writes))
                return next(pending)

        with patch.object(select, "select", return_value=([0], [], [])), \
                patch.object(os, "read", return_value=b"x" * (19 if short else 20)), \
                patch.object(time, "monotonic", side_effect=lambda: len(writes) * write_time), \
                patch("sys.stdout") as output:
            PROTOCOL["transfer"](Pipe(), Pipe(), 20)
        return reads, output.buffer

    def test_empty_reads_are_bounded_without_delaying_active_downlink(self):
        reads, output = self.simulate([
            PROTOCOL["WAITING"], PROTOCOL["DATA"] + b"receipt", PROTOCOL["FINISHED"],
        ])
        self.assertEqual([1, 5, 6], reads)
        output.write.assert_called_once_with(b"receipt")
        output.flush.assert_called_once_with()

    def test_short_packets_and_slow_writes_check_immediately(self):
        frames = [PROTOCOL["WAITING"], PROTOCOL["FINISHED"]]
        self.assertEqual([1, 2], self.simulate(frames, short=True)[0])
        self.assertEqual([1, 2], self.simulate(frames, write_time=0.04)[0])


class NearbyTest(unittest.TestCase):
    @contextmanager
    def mock_bluez(self, mode):
        bus = dbus.SessionBus(private=True)
        bus.set_exit_on_disconnect(False)
        name = dbus.service.BusName(BLUEZ, bus=bus, do_not_queue=True)
        adapter = Adapter(bus, mode)
        loop = GLib.MainLoop()
        service = Thread(target=loop.run, daemon=True)
        service.start()
        caller = dbus.SessionBus(private=True)
        caller.set_exit_on_disconnect(False)
        try:
            yield dbus.Interface(caller.get_object(BLUEZ, ADAPTER_PATH, introspect=False), MOCK)
        finally:
            caller.close()
            loop.quit()
            service.join(3)
            del adapter, name
            bus.close()

    @contextmanager
    def helper(self, *args):
        environment = os.environ.copy()
        environment["DBUS_SYSTEM_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]
        with subprocess.Popen([str(HELPER), *args], env=environment, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, bufsize=0) as process:
            try:
                yield process
            finally:
                if process.poll() is None:
                    process.kill()

    def read(self, process, expected):
        # Check the child exit status via EOF and fail promptly if the expected output never arrives.
        output = bytearray()
        deadline = time.monotonic() + 5
        while len(output) < len(expected):
            remaining = deadline - time.monotonic()
            self.assertGreater(remaining, 0)
            self.assertTrue(select.select([process.stdout], [], [], remaining)[0], "helper output timed out")
            chunk = process.stdout.read(len(expected) - len(output))
            self.assertTrue(chunk, f"helper stopped, exit status: {process.poll()}")
            output.extend(chunk)
        self.assertEqual(output, expected)

    def test_scan_only_returns_current_known_offer(self):
        with self.mock_bluez(L), self.helper("scan") as process:
            output, _ = process.communicate(timeout=15)
            self.assertEqual(process.returncode, 0)
            encoded = base64.b64encode(REMOTE_OFFER)
            self.assertEqual(output, b"L 1 P " + encoded + b"\n")

    def test_publish_and_transfer(self):
        offer = b"memolight-nearby:1:123abc00-0000-0000-0000-000000000000|fingerprint|9999999999|255"
        with self.mock_bluez(W) as bluez, self.helper("publish", "W", str(int(time.time() + 30))) as process:
            process.stdin.write(bytes([len(offer)]) + offer)
            process.stdin.flush()
            self.read(process, b"READY\n")
            self.assertEqual(bluez.Mode(timeout=3), W)
            self.assertEqual(bluez.LocalName(timeout=3), "ML123ABCB")
            self.assertEqual(bluez.Read(OFFER, dbus.Int16(8), byte_arrays=True, timeout=3), offer[8:])
            bluez.Write(dbus.ByteArray(b"tls upstream"), dbus.ObjectPath(DEVICE_PATH), timeout=3)
            self.read(process, b"LINK\ntls upstream")
            self.assertEqual(bluez.Mode(timeout=3), "")
            with self.assertRaises(dbus.DBusException):
                bluez.Write(dbus.ByteArray(b"rejected"), dbus.ObjectPath(DEVICE_PATH + "other"), timeout=3)
            with self.assertRaises(dbus.DBusException):
                bluez.Read(OFFER, dbus.Int16(0), timeout=3)
            process.stdin.write(b"downstream")
            process.stdin.flush()
            self.assertEqual(bluez.Read(DOWNLINK, dbus.Int16(0), byte_arrays=True, timeout=3), b"\x01downstream")

    def test_connect_rereads_offer_before_opening_stream(self):
        with self.mock_bluez(W), self.helper("connect", "1", "P") as process:
            self.read(process, b"OFFER " + base64.b64encode(REMOTE_OFFER) + b"\n")
            process.stdin.write(b"tls")
            process.stdin.flush()
            self.read(process, b"reply")


if __name__ == "__main__":
    DBusGMainLoop(set_as_default=True)
    threads_init()
    unittest.main()
