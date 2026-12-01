#!/usr/bin/env python3
"""Stand-in for the HWAcc iPhone app, for tests: config line + IVF (AV1) in, HEVC Annex B out.

Behaves like the app behind usbmuxd: the stream ends only at the in-band IVF end marker
(frame size 0, pts -1). A TCP half-close/EOF before that is treated as an abort (usbmuxd turns
it into a reset), so the PC must never rely on half-close. Uses ffmpeg (libdav1d + libx265)."""
import argparse
import socket
import struct
import subprocess
import threading
import time

FFMPEG = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "ivf", "-i", "pipe:0",
          "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "bframes=0:log-level=error",
          "-f", "hevc", "pipe:1"]
EOS = b"\x00\x00\x00\x00" + b"\xff" * 8


def reset(conn: socket.socket) -> None:
    conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))


class Conn:
    def __init__(self, conn: socket.socket):
        self.conn, self.buf = conn, b""

    def read(self, n: int) -> bytes | None:
        while len(self.buf) < n:
            data = self.conn.recv(1 << 16)
            if not data:
                return None
            self.buf += data
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def read_line(self) -> bytes | None:
        while b"\n" not in self.buf:
            data = self.conn.recv(4096)
            if not data:
                return None
            self.buf += data
        line, self.buf = self.buf.split(b"\n", 1)
        return line


def handle(conn: socket.socket, close_after: int | None, hang_after: int | None) -> None:
    c = Conn(conn)
    if c.read_line() is None:
        return
    if close_after is not None or hang_after is not None:
        limit = close_after if close_after is not None else hang_after
        got = len(c.buf)
        while got < limit:
            data = conn.recv(4096)
            if not data:
                break
            got += len(data)
        if hang_after is not None:
            time.sleep(3600)  # stop reading and writing, keep the socket open
        reset(conn)
        return

    proc = subprocess.Popen(FFMPEG, stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def pump_out() -> None:
        try:
            while chunk := proc.stdout.read1(1 << 16):
                conn.sendall(chunk)
        except OSError:
            pass

    out = threading.Thread(target=pump_out, daemon=True)
    out.start()
    try:
        header = c.read(32)
        if header is None:
            raise ConnectionAbortedError("EOF before IVF header")
        proc.stdin.write(header)
        while True:
            fh = c.read(12)
            if fh is None:
                raise ConnectionAbortedError("EOF before end marker")
            if fh == EOS:
                break
            size = struct.unpack("<I", fh[:4])[0]
            payload = c.read(size)
            if payload is None:
                raise ConnectionAbortedError("EOF inside a frame")
            proc.stdin.write(fh + payload)
    except (OSError, ConnectionAbortedError):
        proc.kill()
        proc.wait()
        reset(conn)
        return
    proc.stdin.close()
    out.join()
    proc.wait()


def serve(conn: socket.socket, close_after: int | None, hang_after: int | None) -> None:
    with conn:  # closing after reset() sends the RST
        handle(conn, close_after, hang_after)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=5555)
    ap.add_argument("--close-after", type=int, help="reset the connection after N input bytes")
    ap.add_argument("--hang-after", type=int, help="go silent (no reads/writes) after N input bytes")
    args = ap.parse_args()
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", args.port))
    srv.listen(4)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=serve, args=(conn, args.close_after, args.hang_after), daemon=True).start()


if __name__ == "__main__":
    main()
