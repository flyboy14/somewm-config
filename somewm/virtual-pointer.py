#!/usr/bin/env python3
"""Virtual mouse for remotedesktop.lua (zwlr_virtual_pointer_v1, no deps).

root.fake_input sends apps a button without the wl_pointer.frame that ends the
event, so many apps ignore it, and it skips click-to-focus and popups. A
virtual pointer takes the same path as a real mouse. Reads lines on stdin:
  m DX DY   relative motion      b CODE 0|1   button (evdev code)
  s AXIS N  N wheel steps (axis 0 vertical, 1 horizontal)
Exits when stdin closes.
"""
import os
import select
import socket
import struct
import sys
import time

REGISTRY, SYNC, MANAGER, POINTER = 2, 3, 4, 5
STEP = 15.0   # axis distance of one wheel click


def now():
    return time.monotonic_ns() // 1_000_000 & 0xFFFFFFFF


def fixed(v):
    return int(round(v * 256))


class Wayland:
    def __init__(self):
        name = os.environ.get("WAYLAND_DISPLAY", "wayland-0")
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(os.path.join(os.environ["XDG_RUNTIME_DIR"], name))
        self.buf = b""

    def send(self, obj, opcode, fmt="", *args):
        body = struct.pack("=" + fmt, *args)
        self.sock.sendall(struct.pack("=II", obj, (len(body) + 8) << 16 | opcode) + body)

    def events(self):
        data = self.sock.recv(65536)
        if not data:
            sys.exit("compositor closed the connection")
        self.buf += data
        while len(self.buf) >= 8:
            obj, word = struct.unpack_from("=II", self.buf)
            size = word >> 16
            if len(self.buf) < size:
                break
            body, self.buf = self.buf[8:size], self.buf[size:]
            if obj == 1 and word & 0xFFFF == 0:
                sys.exit("wayland error: %r" % body)
            yield obj, word & 0xFFFF, body


def connect():
    w = Wayland()
    w.send(1, 1, "I", REGISTRY)
    w.send(1, 0, "I", SYNC)
    want = b"zwlr_virtual_pointer_manager_v1"
    name, done = None, False
    while not done:
        for obj, op, body in w.events():
            if obj == REGISTRY and op == 0:
                gid, n = struct.unpack_from("=II", body)
                if body[8:8 + n - 1] == want:
                    name = gid
            elif obj == SYNC:
                done = True
    if name is None:
        sys.exit("compositor has no virtual pointer support")
    s = want + b"\0"
    w.send(REGISTRY, 0, "II%dsII" % ((len(s) + 3) // 4 * 4), name, len(s), s, 1, MANAGER)
    w.send(MANAGER, 0, "II", 0, POINTER)
    return w


def main():
    w = connect()
    held, pending = set(), b""
    while True:
        ready = select.select([0, w.sock], [], [])[0]
        if w.sock in ready:
            for _ in w.events():
                pass
        if 0 not in ready:
            continue
        data = os.read(0, 65536)
        if not data:
            break
        *lines, pending = (pending + data).split(b"\n")
        for line in lines:
            try:
                cmd, a, b = line.split()
                a, b = float(a), float(b)
            except ValueError:
                continue
            if cmd == b"m":
                w.send(POINTER, 0, "Iii", now(), fixed(a), fixed(b))
            elif cmd == b"b":
                (held.add if b else held.discard)(int(a))
                w.send(POINTER, 2, "III", now(), int(a), int(b))
            elif cmd == b"s":
                w.send(POINTER, 5, "I", 0)   # source: wheel
                w.send(POINTER, 7, "IIii", now(), int(a), fixed(b * STEP), int(b))
            else:
                continue
            w.send(POINTER, 4)
    for code in held:   # never leave a button stuck
        w.send(POINTER, 2, "III", now(), code, 0)
        w.send(POINTER, 4)


if __name__ == "__main__":
    main()
