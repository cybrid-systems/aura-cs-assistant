#!/usr/bin/env python3
"""Same-machine, same-database load generator for Java baseline vs Aura.

Pure Python stdlib: persistent HTTP/1.1 connections, a minimal RFC6455 client
for the 50-connection WebSocket phase, client-side latency percentiles, and
/proc sampling of the process tree (JVM + sidecar) for RSS/threads peaks.
"""
from __future__ import annotations

import argparse
import base64
import http.client
import json
import os
import select
import socket
import struct
import threading
import time
import urllib.parse
from collections import defaultdict

QUERIES = ["退款多久到账", "安装需要预约", "保修范围", "投诉怎么处理", "订单查询"]
CUSTOMER_TEXTS = [
    "我要投诉，退款一直没到账。",
    "订单安装需要预约，什么时候能上门？",
    "保修范围包括哪些，屏幕坏了能换吗？",
    "退款三个工作日还没到账，帮我查一下。",
]
WS_TEXT = "合成 WS 推送帧，不含真实客户信息。"


def pct(xs: list[float], p: float) -> float:
    if not xs:
        return 0.0
    s = sorted(xs)
    i = min(len(s) - 1, max(0, int(p * (len(s) - 1))))
    return s[i]


def summary(xs: list[float]) -> dict:
    if not xs:
        return {"n": 0, "p50_ms": 0.0, "p95_ms": 0.0, "p99_ms": 0.0, "avg_ms": 0.0}
    return {
        "n": len(xs),
        "p50_ms": pct(xs, 0.50),
        "p95_ms": pct(xs, 0.95),
        "p99_ms": pct(xs, 0.99),
        "avg_ms": sum(xs) / len(xs),
    }


class HttpConn:
    def __init__(self, host: str, port: int, token: str):
        self.host = host
        self.port = port
        self.token = token
        self.conn: http.client.HTTPConnection | None = None

    def _connect(self) -> None:
        self.conn = http.client.HTTPConnection(self.host, self.port, timeout=20)

    def request(self, method: str, path: str, body: dict | None = None) -> tuple[int, bytes, float]:
        payload = None if body is None else json.dumps(body, ensure_ascii=False).encode()
        # Do not force Accept: application/json. `/metrics` is text/plain on
        # both stacks and Spring returns 406 for a JSON-only Accept.
        headers = {"Authorization": f"Bearer {self.token}"}
        if payload is not None:
            headers["Content-Type"] = "application/json"
        last_err: Exception | None = None
        for _ in range(2):
            try:
                if self.conn is None:
                    self._connect()
                t0 = time.perf_counter()
                self.conn.request(method, path, body=payload, headers=headers)
                res = self.conn.getresponse()
                data = res.read()
                return res.status, data, (time.perf_counter() - t0) * 1000.0
            except Exception as exc:  # reconnect once on a dropped keep-alive
                last_err = exc
                try:
                    if self.conn:
                        self.conn.close()
                except Exception:
                    pass
                self.conn = None
        raise last_err if last_err else RuntimeError("request failed")

    def close(self) -> None:
        try:
            if self.conn:
                self.conn.close()
        except Exception:
            pass


def parse_json(data: bytes) -> dict:
    try:
        v = json.loads(data.decode() or "{}")
        return v if isinstance(v, dict) else {}
    except Exception:
        return {}


class WSConn:
    def __init__(self, sock: socket.socket, leftover: bytes = b""):
        self.sock = sock
        self.buf = leftover
        self.closed = False

    @staticmethod
    def open(host: str, port: int, path: str, token: str, timeout: float = 5.0) -> "WSConn":
        sock = socket.create_connection((host, port), timeout=timeout)
        sock.settimeout(timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        req = (f"GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\n"
               f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
               f"Authorization: Bearer {token}\r\n\r\n")
        sock.sendall(req.encode())
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = sock.recv(4096)
            if not chunk:
                raise RuntimeError("ws handshake closed")
            data += chunk
        head, leftover = data.split(b"\r\n\r\n", 1)
        if b"101" not in head.split(b"\r\n", 1)[0]:
            raise RuntimeError("ws handshake status: " + head.decode(errors="replace")[:120])
        sock.settimeout(0.2)
        return WSConn(sock, leftover)

    def _pong(self, payload: bytes) -> None:
        mask = os.urandom(4)
        n = len(payload)
        hdr = bytes([0x8A]) + bytes([0x80 | n])
        self.sock.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def read(self) -> list[str]:
        out: list[str] = []
        try:
            chunk = self.sock.recv(65536)
            if not chunk:
                self.closed = True
                return out
            self.buf += chunk
        except socket.timeout:
            return out
        except OSError:
            self.closed = True
            return out
        while len(self.buf) >= 2:
            b1, b2 = self.buf[0], self.buf[1]
            opcode = b1 & 0x0F
            masked = bool(b2 & 0x80)
            ln = b2 & 0x7F
            pos = 2
            if ln == 126:
                if len(self.buf) < pos + 2:
                    break
                ln = struct.unpack(">H", self.buf[pos:pos + 2])[0]
                pos += 2
            elif ln == 127:
                if len(self.buf) < pos + 8:
                    break
                ln = struct.unpack(">Q", self.buf[pos:pos + 8])[0]
                pos += 8
            mask = b""
            if masked:
                if len(self.buf) < pos + 4:
                    break
                mask = self.buf[pos:pos + 4]
                pos += 4
            if len(self.buf) < pos + ln:
                break
            payload = self.buf[pos:pos + ln]
            self.buf = self.buf[pos + ln:]
            if masked:
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
            if opcode == 1:
                out.append(payload.decode(errors="replace"))
            elif opcode == 8:
                self.closed = True
            elif opcode == 9:
                try:
                    self._pong(payload)
                except Exception:
                    self.closed = True
        return out

    def close(self) -> None:
        try:
            self.sock.close()
        except Exception:
            pass


def metric(data: bytes, name: str) -> int:
    for line in data.decode(errors="replace").splitlines():
        if line.startswith(name + " "):
            try:
                return int(float(line.split()[1]))
            except Exception:
                return 0
    return 0


class Sample:
    def __init__(self, pids: list[int], stop: threading.Event):
        self.pids = pids
        self.stop = stop
        self.rss_peak = 0
        self.threads_peak = 0
        self.per = {str(p): {"rss_peak_kb": 0, "threads_peak": 0} for p in pids}
        self.t = threading.Thread(target=self.run, daemon=True)

    def start(self):
        self.t.start()

    def sample_once(self):
        total_rss = 0
        total_threads = 0
        for pid in self.pids:
            try:
                with open(f"/proc/{pid}/statm") as fh:
                    rss = int(fh.read().split()[1]) * 4
                total_rss += rss
                self.per[str(pid)]["rss_peak_kb"] = max(
                    self.per[str(pid)]["rss_peak_kb"], rss)
            except Exception:
                pass
            try:
                threads = 0
                with open(f"/proc/{pid}/status") as fh:
                    for line in fh:
                        if line.startswith("Threads:"):
                            threads = int(line.split()[1])
                            break
                total_threads += threads
                self.per[str(pid)]["threads_peak"] = max(self.per[str(pid)]["threads_peak"], threads)
            except Exception:
                pass
        self.rss_peak = max(self.rss_peak, total_rss)
        self.threads_peak = max(self.threads_peak, total_threads)

    def run(self):
        while not self.stop.is_set():
            self.sample_once()
            time.sleep(0.2)
        self.sample_once()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", required=True)
    ap.add_argument("--token", default="bench-token")
    ap.add_argument("--stack", default="stack")
    ap.add_argument("--round", type=int, default=1)
    ap.add_argument("--duration", type=float, default=12.0)
    ap.add_argument("--sessions", type=int, default=6)
    ap.add_argument("--search-workers", type=int, default=6)
    ap.add_argument("--ws-conns", type=int, default=50)
    ap.add_argument("--ws-seconds", type=float, default=8.0)
    ap.add_argument("--sample-pids", default="")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    u = urllib.parse.urlparse(args.base_url)
    host = u.hostname or "127.0.0.1"
    port = u.port or 80
    tag = f"{args.stack}-r{args.round}"

    lat: dict[str, list[float]] = defaultdict(list)
    errors: list[str] = []
    lock = threading.Lock()
    stop = threading.Event()
    sample_stop = threading.Event()
    total_requests = 0

    def note_error(msg: str):
        with lock:
            if len(errors) < 30:
                errors.append(msg)

    def do(conn: HttpConn, name: str, method: str, path: str, body: dict | None = None,
           ok=(200,)) -> tuple[int, dict]:
        nonlocal total_requests
        try:
            status, data, ms = conn.request(method, path, body)
            with lock:
                total_requests += 1
                lat[name].append(ms)
            if status not in ok:
                note_error(f"{method} {path} -> {status} {data[:160]!r}")
            return status, parse_json(data)
        except Exception as exc:
            with lock:
                total_requests += 1
            note_error(f"{method} {path} exception {exc}")
            return 0, {}

    pids = [int(x) for x in args.sample_pids.split(",") if x.strip().isdigit()]
    sampler = Sample(pids, sample_stop)
    sampler.start()

    def health_worker():
        conn = HttpConn(host, port, args.token)
        while not stop.is_set():
            do(conn, "health", "GET", "/api/v1/health")
            time.sleep(0.005)
        conn.close()

    def search_worker(w: int):
        conn = HttpConn(host, port, args.token)
        i = 0
        while not stop.is_set():
            q = QUERIES[(w + i) % len(QUERIES)]
            do(conn, "search", "POST", "/api/v1/kb/search", {"query": q, "top_k": 5})
            i += 1
        conn.close()

    def session_worker(w: int):
        conn = HttpConn(host, port, args.token)
        i = 0
        while not stop.is_set():
            call = f"bench-{tag}-{w}-{i}"
            t0 = time.perf_counter()
            status, _ = do(conn, "session_start", "POST", "/api/v1/sessions", {
                "call_id": call, "agent_id": f"agent-{w}", "started_at_ms": int(time.time() * 1000)})
            if status != 200:
                i += 1
                time.sleep(0.02)
                continue
            for k in range(2):
                do(conn, "segment", "POST", f"/api/v1/sessions/{call}/segments", {
                    "segment_index": k, "speaker": "agent",
                    "text": "我先帮您核对订单和退款进度。", "start_ms": k * 1000,
                    "end_ms": 1000 + k * 1000, "is_final": False})
            text = CUSTOMER_TEXTS[(w + i) % len(CUSTOMER_TEXTS)]
            s0 = time.perf_counter()
            st, _ = do(conn, "segment", "POST", f"/api/v1/sessions/{call}/segments", {
                "segment_index": 2, "speaker": "customer", "text": text,
                "start_ms": 2000, "end_ms": 3000, "is_final": True})
            if st != 200:
                i += 1
                continue
            # End-to-end completion: the customer final segment is visible in a
            # snapshot with at least one suggestion (Aura: LLM stage; Java:
            # after the sequential LLM+DB write).
            deadline = time.time() + 20.0
            while time.time() < deadline and not stop.is_set():
                st, view = do(conn, "snapshot", "GET", f"/api/v1/sessions/{call}")
                if st == 200 and view.get("suggestions"):
                    with lock:
                        lat["completion"].append((time.perf_counter() - s0) * 1000.0)
                    break
                time.sleep(0.02)
            do(conn, "session_snapshot", "GET", f"/api/v1/sessions/{call}")
            i += 1
        conn.close()

    threads: list[threading.Thread] = []
    threads.append(threading.Thread(target=health_worker, daemon=True))
    for w in range(args.sessions):
        threads.append(threading.Thread(target=session_worker, args=(w,), daemon=True))
    for w in range(args.search_workers):
        threads.append(threading.Thread(target=search_worker, args=(w,), daemon=True))
    t0 = time.perf_counter()
    for t in threads:
        t.start()
    time.sleep(args.duration)
    # Stop HTTP load before the WS phase so the two phases are comparable.
    stop.set()
    for t in threads:
        t.join(timeout=5)

    # ---- WebSocket phase: 50 connections, one room, server-side expected count ----
    ws_conn = HttpConn(host, port, args.token)
    ws_call = f"bench-ws-{tag}"
    do(ws_conn, "ws_setup", "POST", "/api/v1/sessions", {
        "call_id": ws_call, "agent_id": "agent-ws", "started_at_ms": int(time.time() * 1000)})
    # metrics is text/plain, not JSON: fetch raw separately
    try:
        status, raw0, _ = ws_conn.request("GET", "/api/v1/metrics")
        snap_before = metric(raw0, "ws_snapshot_ok_total")
        push_before = metric(raw0, "push_frames_total")
    except Exception:
        snap_before = push_before = 0

    wss: list[WSConn] = []
    open_fail = 0
    path_q = "/live?call_id=" + urllib.parse.quote(ws_call)
    for _ in range(args.ws_conns):
        try:
            wss.append(WSConn.open(host, port, path_q, args.token))
        except Exception as exc:
            open_fail += 1
            note_error(f"ws open: {exc}")
    received = 0
    snaps = 0
    pushes = 0
    ws_lock = threading.Lock()
    ws_stop = threading.Event()

    def ws_reader():
        nonlocal received, snaps, pushes
        while not ws_stop.is_set():
            readable = []
            try:
                readable, _, _ = select.select([w.sock for w in wss if not w.closed], [], [], 0.05)
            except Exception:
                break
            for sock in readable:
                for w in wss:
                    if w.sock is sock:
                        for msg in w.read():
                            with ws_lock:
                                received += 1
                                if '"type":"snapshot"' in msg:
                                    snaps += 1
                                elif '"type":"update"' in msg:
                                    pushes += 1
                        break

    rt = threading.Thread(target=ws_reader, daemon=True)
    rt.start()
    # Every socket gets an on-open snapshot. Wait briefly so those frames are
    # part of the expected count, not a race in the delta.
    deadline = time.time() + 10.0
    while time.time() < deadline and snaps < len(wss):
        time.sleep(0.05)
    end = time.time() + args.ws_seconds
    k = 0
    while time.time() < end:
        do(ws_conn, "ws_push", "POST", f"/api/v1/sessions/{ws_call}/segments", {
            "segment_index": k, "speaker": "agent", "text": WS_TEXT,
            "start_ms": k * 1000, "end_ms": k * 1000 + 1000, "is_final": False})
        k += 1
        time.sleep(0.1)
    time.sleep(0.4)
    try:
        status, raw1, _ = ws_conn.request("GET", "/api/v1/metrics")
        snap_after = metric(raw1, "ws_snapshot_ok_total")
        push_after = metric(raw1, "push_frames_total")
    except Exception:
        snap_after = snap_before
        push_after = push_before
    expected = max(0, snap_after - snap_before) + max(0, push_after - push_before)
    # Liveness drain: in-flight frames can arrive after the last push.
    drain_deadline = time.time() + 5.0
    while time.time() < drain_deadline and received < expected:
        time.sleep(0.05)
    ws_stop.set()
    rt.join(timeout=2)
    # Drain frames already queued in the kernel buffers.
    for w in wss:
        try:
            while True:
                msgs = w.read()
                if not msgs:
                    break
                with ws_lock:
                    received += len(msgs)
        except Exception:
            pass
        w.close()
    lost = max(0, expected - received)
    ws_conn.close()

    sample_stop.set()
    sampler.t.join(timeout=2)
    stop.set()
    duration_ms = (time.perf_counter() - t0) * 1000.0
    out = {
        "stack": args.stack,
        "round": args.round,
        "duration_ms": duration_ms,
        "total_requests": total_requests,
        "workloads": {k: summary(v) for k, v in lat.items()},
        "ws": {
            "connections": len(wss),
            "open_failures": open_fail,
            "received": received,
            "expected": expected,
            "snapshots": snaps,
            "updates": pushes,
            "lost": lost,
            "push_requests": k,
        },
        "rss_peak_kb": sampler.rss_peak,
        "threads_peak": sampler.threads_peak,
        "per_pid": sampler.per,
        "errors": errors,
    }
    with open(args.out, "w", encoding="utf-8") as fh:
        json.dump(out, fh, ensure_ascii=False, indent=2)
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
