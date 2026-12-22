#!/usr/bin/env python3
"""Regression tests for the benchmark WebSocket client (#97)."""
from __future__ import annotations

import json
import pathlib
import socket
import struct
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import loadgen


def frame(payload: str, opcode: int = 1) -> bytes:
    body = payload.encode()
    n = len(body)
    if n < 126:
        return bytes([0x80 | opcode, n]) + body
    return bytes([0x80 | opcode, 126]) + struct.pack(">H", n) + body


class FakeSock:
    def __init__(self, chunks: list[object]):
        self.chunks = list(chunks)
        self.sent = bytearray()
        self.closed = False
        self.timeout = None

    def settimeout(self, timeout):
        self.timeout = timeout

    def sendall(self, data: bytes):
        self.sent.extend(data)

    def recv(self, _n: int) -> bytes:
        if not self.chunks:
            raise socket.timeout("empty")
        chunk = self.chunks.pop(0)
        if isinstance(chunk, BaseException):
            raise chunk
        return chunk

    def close(self):
        self.closed = True


class WSConnTests(unittest.TestCase):
    def test_handshake_leftover_snapshot_is_immediately_visible(self):
        snap = frame(json.dumps({"type": "snapshot", "seq": 1}, separators=(",", ":")))
        sock = FakeSock([b"HTTP/1.1 101 Switching Protocols\r\n\r\n" + snap])
        with mock.patch.object(socket, "create_connection", return_value=sock):
            conn = loadgen.WSConn.open("127.0.0.1", 1, "/live", "tok")
        msgs = conn.read_buffered()
        self.assertEqual(len(msgs), 1)
        self.assertIn('"type":"snapshot"', msgs[0])
        # read() must not block on recv when a buffered frame is available.
        second = loadgen.WSConn(FakeSock([snap]), leftover=snap)
        self.assertEqual(len(second.read_buffered()), 1)
        self.assertEqual(len(second.read()), 1)

    def test_timeout_flushes_buffered_complete_frame(self):
        conn = loadgen.WSConn(FakeSock([socket.timeout("timeout")]), leftover=frame('{"type":"snapshot"}'))
        # Simulate a timeout while buf already holds a complete frame.
        msgs = conn.read()
        self.assertEqual(len(msgs), 1)
        self.assertIn('"type":"snapshot"', msgs[0])

    def test_partial_frame_reassembles_and_drains_multiple(self):
        snap = frame('{"type":"snapshot","n":1}')
        upd = frame('{"type":"update","n":2}')
        combined = snap + upd
        conn = loadgen.WSConn(FakeSock([combined[3:]]), leftover=combined[:3])
        # Partial leftover + the rest arriving in one recv completes both frames.
        msgs = conn.read()
        self.assertEqual(len(msgs), 2)
        self.assertIn('"snapshot"', msgs[0])
        self.assertIn('"update"', msgs[1])
        self.assertEqual(conn.buf, b"")

    def test_timeout_keeps_partial_frame_for_next_read(self):
        snap = frame('{"type":"snapshot"}')
        conn = loadgen.WSConn(FakeSock([socket.timeout("timeout"), snap[4:]]), leftover=snap[:4])
        self.assertEqual(conn.read(), [])
        self.assertEqual(conn.buf, snap[:4])
        msgs = conn.read()
        self.assertEqual(len(msgs), 1)


if __name__ == "__main__":
    unittest.main()
