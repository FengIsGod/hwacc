import os
import plistlib
import socket
import struct
import tempfile
import threading
import unittest

from yt4klib import usbmux


def _recvall(s, n):
    b = b""
    while len(b) < n:
        d = s.recv(n - len(b))
        if not d:
            raise ConnectionError
        b += d
    return b


class FakeUsbmuxd:
    """Speaks the usbmuxd plist protocol; after a successful Connect it echoes bytes."""

    def __init__(self, devices, listening_ports):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "usbmuxd")
        self.devices, self.ports = devices, listening_ports
        self.srv = socket.socket(socket.AF_UNIX)
        self.srv.bind(self.path)
        self.srv.listen(8)
        threading.Thread(target=self._loop, daemon=True).start()

    def _loop(self):
        while True:
            try:
                conn, _ = self.srv.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _reply(self, conn, tag, msg):
        body = plistlib.dumps(msg)
        conn.sendall(struct.pack("<IIII", 16 + len(body), 1, 8, tag) + body)

    def _serve(self, conn):
        with conn:
            length, version, mtype, tag = struct.unpack("<IIII", _recvall(conn, 16))
            msg = plistlib.loads(_recvall(conn, length - 16))
            assert version == 1 and mtype == 8
            if msg["MessageType"] == "ListDevices":
                self._reply(conn, tag, {"DeviceList": [
                    {"DeviceID": d, "MessageType": "Attached", "Properties": {"ConnectionType": t, "DeviceID": d}}
                    for d, t in self.devices]})
            elif msg["MessageType"] == "Connect":
                ok = msg["PortNumber"] == socket.htons(msg.get("_expect", 0) or 0) or \
                    socket.ntohs(msg["PortNumber"]) in self.ports
                self._reply(conn, tag, {"MessageType": "Result", "Number": 0 if ok else 3})
                if ok:
                    while d := conn.recv(4096):
                        conn.sendall(d)

    def close(self):
        self.srv.close()
        self.dir.cleanup()


class UsbmuxTest(unittest.TestCase):
    def test_lists_usb_devices_only(self):
        fake = FakeUsbmuxd([(7, "USB"), (9, "Network")], [])
        self.addCleanup(fake.close)
        self.assertEqual(usbmux.list_devices(fake.path), [7])

    def test_connect_tunnels_to_device_port(self):
        fake = FakeUsbmuxd([(7, "USB")], [5555])
        self.addCleanup(fake.close)
        s = usbmux.connect(5555, socket_path=fake.path)
        with s:
            s.sendall(b"hello")
            self.assertEqual(_recvall(s, 5), b"hello")

    def test_connect_refused_when_app_not_listening(self):
        fake = FakeUsbmuxd([(7, "USB")], [])
        self.addCleanup(fake.close)
        with self.assertRaises(ConnectionRefusedError):
            usbmux.connect(5555, socket_path=fake.path)

    def test_no_device(self):
        fake = FakeUsbmuxd([], [])
        self.addCleanup(fake.close)
        with self.assertRaises(usbmux.NoDeviceError):
            usbmux.connect(5555, socket_path=fake.path)

    def test_usbmuxd_not_running(self):
        with self.assertRaises(OSError):
            usbmux.list_devices("/nonexistent/usbmuxd")


if __name__ == "__main__":
    unittest.main()
