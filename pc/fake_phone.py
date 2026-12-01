#!/usr/bin/env python3
"""Stand-in for the HWAcc iPhone app, for tests: config line + IVF (AV1) in, HEVC Annex B out.
Uses ffmpeg (libdav1d decode, libx265 encode). One connection at a time."""
import argparse
import socket
import struct
import subprocess
import threading

FFMPEG = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "ivf", "-i", "pipe:0",
          "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "bframes=0:log-level=error",
          "-f", "hevc", "pipe:1"]


def read_config(conn: socket.socket) -> bytes | None:
    buf = b""
    while b"\n" not in buf:
        data = conn.recv(4096)
        if not data:
            return None
        buf += data
    return buf.split(b"\n", 1)[1]


def handle(conn: socket.socket, close_after: int | None) -> None:
    rest = read_config(conn)
    if rest is None:
        return
    if close_after is not None:
        got = len(rest)
        while got < close_after:
            data = conn.recv(4096)
            if not data:
                break
            got += len(data)
        conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))  # abrupt reset
        return
    proc = subprocess.Popen(FFMPEG, stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def pump_in() -> None:
        try:
            proc.stdin.write(rest)
            while data := conn.recv(1 << 16):
                proc.stdin.write(data)
        except OSError:
            pass
        finally:
            try:
                proc.stdin.close()
            except OSError:
                pass

    threading.Thread(target=pump_in, daemon=True).start()
    try:
        while chunk := proc.stdout.read1(1 << 16):
            conn.sendall(chunk)
        conn.shutdown(socket.SHUT_WR)
    except OSError:
        proc.kill()
    proc.wait()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=5555)
    ap.add_argument("--close-after", type=int, help="drop the connection after N input bytes")
    args = ap.parse_args()
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", args.port))
    srv.listen(1)
    while True:
        conn, _ = srv.accept()
        with conn:
            handle(conn, args.close_after)


if __name__ == "__main__":
    main()
