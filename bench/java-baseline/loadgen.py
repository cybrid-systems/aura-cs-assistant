#!/usr/bin/env python3
"""Same-machine, same-database load generator for Java baseline vs Aura.

Pure Python stdlib: persistent HTTP/1.1 connections, a minimal RFC6455 client
for the 50-connection WebSocket phase, client-side latency percentiles, and
/proc sampling of the process tree (JVM + sidecar) for RSS/threads peaks.
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import http.client
import itertools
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

    def request(self, method: str, path: str, body: dict | None = None) -> tuple[int, bytes, float, dict]:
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
                headers_out = {k.lower(): v for k, v in res.getheaders()}
                return res.status, data, (time.perf_counter() - t0) * 1000.0, headers_out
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

    def _parse_buffered(self) -> list[str]:
        """Consume every complete frame already in self.buf; keep partial bytes."""
        out: list[str] = []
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

    def read_buffered(self) -> list[str]:
        """Frames already complete in user space (e.g. leftover after 101)."""
        return self._parse_buffered()

    def read(self) -> list[str]:
        # Never block for socket readability when a complete frame is already
        # buffered (notably the snapshot in handshake leftover).
        out = self._parse_buffered()
        if out or self.closed:
            return out
        try:
            chunk = self.sock.recv(65536)
            if not chunk:
                self.closed = True
                return self._parse_buffered()
            self.buf += chunk
        except socket.timeout:
            # Timeout must still flush any complete frames in self.buf.
            return self._parse_buffered()
        except OSError:
            self.closed = True
            return self._parse_buffered()
        out.extend(self._parse_buffered())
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


def read_smaps_rollup(pid: int) -> dict[str, int]:
    out = {"rss_kb": 0, "pss_kb": 0, "anonymous_kb": 0, "private_dirty_kb": 0}
    try:
        with open(f"/proc/{pid}/smaps_rollup") as fh:
            for line in fh:
                if line.startswith("Rss:"):
                    out["rss_kb"] = int(line.split()[1])
                elif line.startswith("Pss:"):
                    out["pss_kb"] = int(line.split()[1])
                elif line.startswith("Anonymous:"):
                    out["anonymous_kb"] = int(line.split()[1])
                elif line.startswith("Private_Dirty:"):
                    out["private_dirty_kb"] = int(line.split()[1])
    except Exception:
        pass
    return out


class Sample:
    def __init__(self, pids: list[int], stop: threading.Event):
        self.pids = pids
        self.stop = stop
        self.rss_peak = 0
        self.threads_peak = 0
        self.smaps_peak = {"rss_kb": 0, "pss_kb": 0, "anonymous_kb": 0, "private_dirty_kb": 0}
        self.per = {
            str(p): {
                "rss_peak_kb": 0,
                "threads_peak": 0,
                "smaps_peak": {"rss_kb": 0, "pss_kb": 0, "anonymous_kb": 0, "private_dirty_kb": 0},
            }
            for p in pids
        }
        self.t = threading.Thread(target=self.run, daemon=True)

    def start(self):
        self.t.start()

    def sample_once(self):
        total_rss = 0
        total_threads = 0
        total_smaps = {"rss_kb": 0, "pss_kb": 0, "anonymous_kb": 0, "private_dirty_kb": 0}
        for pid in self.pids:
            try:
                with open(f"/proc/{pid}/statm") as fh:
                    rss = int(fh.read().split()[1]) * 4
                total_rss += rss
                self.per[str(pid)]["rss_peak_kb"] = max(
                    self.per[str(pid)]["rss_peak_kb"], rss)
            except Exception:
                pass
            sm = read_smaps_rollup(pid)
            for k, v in sm.items():
                total_smaps[k] += v
                self.per[str(pid)]["smaps_peak"][k] = max(
                    self.per[str(pid)]["smaps_peak"][k], v)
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
        for k, v in total_smaps.items():
            self.smaps_peak[k] = max(self.smaps_peak[k], v)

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
    # Fixed-arrival (open-loop) HTTP phase. 0 keeps the historical closed
    # loop; >0 emits jobs at this total rate regardless of response time, so
    # a faster stack cannot silently raise offered load and hide latency.
    ap.add_argument("--open-loop-rate", type=float, default=0.0)
    ap.add_argument("--open-loop-session-share", type=float, default=0.12)
    ap.add_argument("--open-loop-health-rate", type=float, default=10.0)
    ap.add_argument("--open-loop-concurrency", type=int, default=64)
    ap.add_argument("--open-loop-grace", type=float, default=60.0)
    ap.add_argument("--open-loop-min-sessions", type=int, default=0,
                    help="Extend open-loop duration so at least this many sessions are offered (avoids n=12 P95/P99 noise)")
    # Completion polling: "suggestions" hits the one-query poll endpoint;
    # "snapshot" keeps the historical full-view poll for A/B evidence.
    ap.add_argument("--completion-probe", choices=("suggestions", "snapshot"),
                    default="suggestions")
    # #98 scheme B: the old fixed 20 ms sleep left a whole 20 ms blind gap when
    # the first poll missed; poll at 4 ms so an asynchronous pipeline result is
    # visible promptly now that each poll is ~1 ms.
    ap.add_argument("--completion-poll-ms", type=float, default=4.0)
    # Aura /suggestions supports ?wait_ms= channel-driven long-poll. Completion
    # uses it instead of client-side 4 ms polling; the server reports the time
    # spent waiting in X-Aura-Wait-Ms so the suggestions metric still measures
    # handler/DB latency rather than intentional blocking.
    ap.add_argument("--completion-wait-ms", type=float, default=1000.0)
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
            status, data, ms, hdrs = conn.request(method, path, body)
            waited_ms = 0.0
            if name == "suggestions":
                try:
                    waited_ms = max(0.0, float(hdrs.get("x-aura-wait-ms", "0") or "0"))
                except ValueError:
                    waited_ms = 0.0
            with lock:
                total_requests += 1
                lat[name].append(max(0.0, ms - waited_ms))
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

    open_loop = args.open_loop_rate > 0.0
    open_conns = threading.local()

    def local_conn(name: str) -> HttpConn:
        conn = getattr(open_conns, name, None)
        if conn is None:
            conn = HttpConn(host, port, args.token)
            setattr(open_conns, name, conn)
        return conn

    def health_once(conn: HttpConn | None = None):
        do(conn or local_conn("health"), "health", "GET", "/api/v1/health")

    def search_once(w: int, i: int, conn: HttpConn | None = None):
        q = QUERIES[(w + i) % len(QUERIES)]
        do(conn or local_conn("search"), "search", "POST", "/api/v1/kb/search",
           {"query": q, "top_k": 5})

    def session_once(w: int, i: int, conn: HttpConn | None = None,
                     poll_stop: threading.Event | None = None):
        conn = conn or local_conn("session")
        call = f"bench-{tag}-{w}-{i}"
        status, _ = do(conn, "session_start", "POST", "/api/v1/sessions", {
            "call_id": call, "agent_id": f"agent-{w}", "started_at_ms": int(time.time() * 1000)})
        if status != 200:
            return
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
            return
        # End-to-end completion: the customer final segment is visible in a
        # snapshot with at least one suggestion (Aura: LLM stage; Java:
        # after the sequential LLM+DB write).  Open-loop jobs keep polling
        # after the arrival window: their latency is part of the result.
        deadline = time.time() + 20.0
        probe_path = (f"/api/v1/sessions/{call}/suggestions"
                      if args.completion_probe == "suggestions"
                      else f"/api/v1/sessions/{call}")
        probe_name = "suggestions" if args.completion_probe == "suggestions" else "snapshot"
        longpoll = (args.stack == "aura" and args.completion_probe == "suggestions"
                    and args.completion_wait_ms > 0)
        if longpoll:
            probe_path += f"?wait_ms={int(max(1, args.completion_wait_ms))}"
        while time.time() < deadline and (poll_stop is None or not poll_stop.is_set()):
            poll_t0 = time.perf_counter()
            st, view = do(conn, probe_name, "GET", probe_path)
            if st == 200 and view.get("suggestions"):
                with lock:
                    lat["completion"].append((time.perf_counter() - s0) * 1000.0)
                break
            if longpoll:
                # Normally the request itself consumed wait_ms; only guard against
                # a server that rejected/ignored ?wait_ms and returned immediately.
                if time.perf_counter() - poll_t0 < 0.002:
                    time.sleep(0.001)
            else:
                time.sleep(max(0.0005, args.completion_poll_ms / 1000.0))
        do(conn, "session_snapshot", "GET", f"/api/v1/sessions/{call}")

    def health_worker():
        conn = HttpConn(host, port, args.token)
        while not stop.is_set():
            health_once(conn)
            time.sleep(0.005)
        conn.close()

    def search_worker(w: int):
        conn = HttpConn(host, port, args.token)
        i = 0
        while not stop.is_set():
            search_once(w, i, conn)
            i += 1
        conn.close()

    def session_worker(w: int):
        conn = HttpConn(host, port, args.token)
        i = 0
        while not stop.is_set():
            session_once(w, i, conn, stop)
            i += 1
            if stop.is_set():
                break
        conn.close()

    threads: list[threading.Thread] = []
    executor: concurrent.futures.ThreadPoolExecutor | None = None
    open_futures: list[concurrent.futures.Future] = []
    open_sem = threading.BoundedSemaphore(max(1, args.open_loop_concurrency))
    open_search_seq = itertools.count()
    open_session_seq = itertools.count()
    open_admitted = 0
    open_overload = 0

    def submit_open(job) -> None:
        nonlocal open_admitted, open_overload
        if not open_sem.acquire(blocking=False):
            with lock:
                open_overload += 1
            return
        open_admitted += 1

        def wrapped():
            try:
                job()
            finally:
                open_sem.release()

        open_futures.append(executor.submit(wrapped))

    def paced(job, rate: float):
        interval = 1.0 / rate
        next_t = time.perf_counter()
        while not stop.is_set():
            now = time.perf_counter()
            if next_t > now:
                if stop.wait(timeout=min(next_t - now, 0.05)):
                    break
                continue
            submit_open(job)
            next_t += interval
            now = time.perf_counter()
            if next_t < now - interval:
                # Do not accumulate a burst after a scheduler stall; keep the
                # offered rate fixed from here on.
                next_t = now + interval

    t0 = time.perf_counter()
    if open_loop:
        session_rate = args.open_loop_rate * args.open_loop_session_share
        search_rate = args.open_loop_rate * (1.0 - args.open_loop_session_share)
        executor = concurrent.futures.ThreadPoolExecutor(
            max_workers=max(1, args.open_loop_concurrency))
        if args.open_loop_health_rate > 0:
            threads.append(threading.Thread(
                target=paced, args=(lambda: health_once(), args.open_loop_health_rate),
                daemon=True))
        if search_rate > 0:
            threads.append(threading.Thread(
                target=paced,
                args=(lambda: search_once(0, next(open_search_seq)), search_rate),
                daemon=True))
        if session_rate > 0:
            threads.append(threading.Thread(
                target=paced,
                args=(lambda: session_once(0, next(open_session_seq), poll_stop=None),
                      session_rate),
                daemon=True))
    else:
        threads.append(threading.Thread(target=health_worker, daemon=True))
        for w in range(args.sessions):
            threads.append(threading.Thread(target=session_worker, args=(w,), daemon=True))
        for w in range(args.search_workers):
            threads.append(threading.Thread(target=search_worker, args=(w,), daemon=True))
    effective_duration = args.duration
    if open_loop and args.open_loop_min_sessions > 0:
        session_rate = args.open_loop_rate * args.open_loop_session_share
        if session_rate > 0:
            effective_duration = max(effective_duration, args.open_loop_min_sessions / session_rate)
    for t in threads:
        t.start()
    time.sleep(effective_duration)
    # Stop HTTP load before the WS phase so the two phases are comparable.
    stop.set()
    for t in threads:
        t.join(timeout=5)
    open_unfinished = 0
    if executor is not None:
        done, not_done = concurrent.futures.wait(open_futures, timeout=args.open_loop_grace)
        open_unfinished = len(not_done)
        executor.shutdown(wait=True)

    # ---- WebSocket phase: 50 connections, one room, server-side expected count ----
    ws_conn = HttpConn(host, port, args.token)
    ws_call = f"bench-ws-{tag}"
    do(ws_conn, "ws_setup", "POST", "/api/v1/sessions", {
        "call_id": ws_call, "agent_id": "agent-ws", "started_at_ms": int(time.time() * 1000)})
    # metrics is text/plain, not JSON: fetch raw separately
    try:
        status, raw0, _, _ = ws_conn.request("GET", "/api/v1/metrics")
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
            # Drain user-space buffers before waiting on socket readability:
            # a snapshot can arrive in the same TCP segment as the 101 reply.
            buffered = False
            for w in list(wss):
                if w.closed:
                    continue
                for msg in w.read_buffered():
                    buffered = True
                    with ws_lock:
                        received += 1
                        if '"type":"snapshot"' in msg:
                            snaps += 1
                        elif '"type":"update"' in msg:
                            pushes += 1
            if buffered:
                continue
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
        status, raw1, _, _ = ws_conn.request("GET", "/api/v1/metrics")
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
        "open_loop": None if not open_loop else {
            "rate": args.open_loop_rate,
            "session_share": args.open_loop_session_share,
            "search_rate": args.open_loop_rate * (1.0 - args.open_loop_session_share),
            "session_rate": args.open_loop_rate * args.open_loop_session_share,
            "health_rate": args.open_loop_health_rate,
            "concurrency": args.open_loop_concurrency,
            "admitted": open_admitted,
            "overload_drops": open_overload,
            "unfinished": open_unfinished,
        },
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
        "smaps_peak": sampler.smaps_peak,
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
