"""Minimal usbmuxd client: open a direct socket to a TCP port on a USB-connected iPhone.

This replaces `iproxy`, which relays each connection with blocking writes in one thread and can
deadlock a full-duplex stream (phone waits to send, PC waits to send, nobody reads)."""
import plistlib
import socket
import struct

SOCKET_PATH = "/var/run/usbmuxd"
_VERSION_PLIST = 1
_TYPE_PLIST = 8


class NoDeviceError(ConnectionError):
    pass


def _recvall(s: socket.socket, n: int) -> bytes:
    buf = b""
    while len(buf) < n:
        data = s.recv(n - len(buf))
        if not data:
            raise ConnectionError("usbmuxd closed the connection")
        buf += data
    return buf


def _request(s: socket.socket, msg: dict, tag: int) -> dict:
    body = plistlib.dumps({**msg, "ClientVersionString": "yt4k", "ProgName": "yt4k"})
    s.sendall(struct.pack("<IIII", 16 + len(body), _VERSION_PLIST, _TYPE_PLIST, tag) + body)
    length, _, _, _ = struct.unpack("<IIII", _recvall(s, 16))
    return plistlib.loads(_recvall(s, length - 16))


def _open(socket_path: str) -> socket.socket:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.connect(socket_path)
    except OSError:
        s.close()
        raise
    return s


def list_devices(socket_path: str = SOCKET_PATH) -> list[int]:
    """DeviceIDs of iPhones connected by USB (raises OSError if usbmuxd is not running)."""
    with _open(socket_path) as s:
        reply = _request(s, {"MessageType": "ListDevices"}, 1)
    return [d["DeviceID"] for d in reply.get("DeviceList", [])
            if d.get("Properties", {}).get("ConnectionType") == "USB"]


def connect(port: int, device_id: int | None = None, socket_path: str = SOCKET_PATH) -> socket.socket:
    """Returns a socket connected straight to `port` on the iPhone."""
    if device_id is None:
        devices = list_devices(socket_path)
        if not devices:
            raise NoDeviceError("no iPhone connected by USB")
        device_id = devices[0]
    s = _open(socket_path)
    try:
        reply = _request(s, {"MessageType": "Connect", "DeviceID": device_id,
                             "PortNumber": socket.htons(port)}, 2)
    except Exception:
        s.close()
        raise
    if reply.get("Number") != 0:
        s.close()
        raise ConnectionRefusedError(f"iPhone port {port} refused (usbmuxd result {reply.get('Number')})")
    return s
