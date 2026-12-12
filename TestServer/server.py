#!/usr/bin/env python3
"""
Lotus Download - Independent HTTP Test & Fault-Injection Server

Supports:
- Deterministic virtual files of arbitrary size (0B, 1MB, 100MB, 1GB, 10GB, 50GB, 100GB+)
  with zero server-side disk allocation and unique 4KB page stamps so any byte offset
  corruption or misaligned segment merge is guaranteed to fail SHA256 verification.
- RFC 9110 Range, Content-Range, If-Range, ETag, Last-Modified, Content-Disposition.
- Fault injection:
  - /files/<size>               Full Range support + optional per-connection rate limit (?conn_rate_kbps=)
  - /no-range/<size>            Ignores Range, always serves 200 OK
  - /fault/drop/<size>          Abruptly resets TCP connection mid-stream (?id=&drop_after_kb=&drops=)
  - /fault/429/<size>           Returns 429 Too Many Requests + Retry-After (?id=&fail_count=&retry_after=&max_conn=)
  - /fault/503/<size>           Returns 503 Service Unavailable + Retry-After (?id=&fail_count=&retry_after=)
  - /fault/etag-change/<size>   Mutates ETag & content seed mid-download (?id=&switch_after=&mode=ifrange|etag206)
  - /fault/headers/<size>       302 Redirect -> /fault/headers-target/<size> enforcing Cookie, Referer, UA, custom header
  - /fault/416                  Returns 416 Range Not Satisfiable
  - /sha256/<size>              Computes & returns exact SHA256 JSON (?seed=1)
  - /health                     Health check JSON
"""

import argparse
import hashlib
import json
import os
import re
import socket
import struct
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PAGE_SIZE = 4096
CHUNK_PAGES = 16
CHUNK_SIZE = PAGE_SIZE * CHUNK_PAGES  # 64 KB streaming chunks
LAST_MODIFIED_V1 = "Wed, 01 Jan 2025 00:00:00 GMT"
LAST_MODIFIED_V2 = "Thu, 02 Jan 2025 00:00:00 GMT"

_TEMPLATE_CACHE = {}
_TEMPLATE_LOCK = threading.Lock()
_SHA256_CACHE = {}
_SHA256_LOCK = threading.Lock()


def parse_size_token(token: str) -> int:
    token = token.strip().lower()
    if token.endswith(".bin"):
        token = token[:-4]
    if token in ("0", "0b"):
        return 0
    m = re.fullmatch(r"(\d+)(b|k|kb|m|mb|g|gb)?", token)
    if not m:
        raise ValueError(f"Invalid size token: {token}")
    num = int(m.group(1))
    unit = m.group(2) or "b"
    mult = {
        "b": 1,
        "k": 1024,
        "kb": 1024,
        "m": 1024 ** 2,
        "mb": 1024 ** 2,
        "g": 1024 ** 3,
        "gb": 1024 ** 3,
    }[unit]
    return num * mult


def get_page_template(seed: int) -> bytes:
    with _TEMPLATE_LOCK:
        tpl = _TEMPLATE_CACHE.get(seed)
        if tpl is not None:
            return tpl
        # Build deterministic pseudo-random 4096-byte page template from SHA256 stream
        out = bytearray()
        counter = 0
        while len(out) < PAGE_SIZE:
            out.extend(hashlib.sha256(f"lotus-seed-{seed}-{counter}".encode("ascii")).digest())
            counter += 1
        tpl = bytes(out[:PAGE_SIZE])
        _TEMPLATE_CACHE[seed] = tpl
        return tpl


def iter_virtual_bytes(start: int, end: int, seed: int = 1):
    """Yields deterministic bytes for inclusive range [start, end] with unique 8-byte page index stamps."""
    if start > end:
        return
    tpl = get_page_template(seed)
    cursor = start
    while cursor <= end:
        page_idx = cursor // PAGE_SIZE
        page_off = cursor % PAGE_SIZE
        # Build up to CHUNK_PAGES contiguous pages at a time for high throughput
        pages_needed = min(CHUNK_PAGES, ((end // PAGE_SIZE) - page_idx) + 1)
        buf = bytearray(tpl * pages_needed)
        for i in range(pages_needed):
            struct.pack_into("<Q", buf, i * PAGE_SIZE, page_idx + i)
        total_available = pages_needed * PAGE_SIZE - page_off
        remaining = (end - cursor) + 1
        take = min(total_available, remaining)
        yield memoryview(buf)[page_off : page_off + take]
        cursor += take


def compute_virtual_sha256(size: int, seed: int = 1) -> str:
    key = (size, seed)
    with _SHA256_LOCK:
        cached = _SHA256_CACHE.get(key)
        if cached is not None:
            return cached
    h = hashlib.sha256()
    if size > 0:
        for chunk in iter_virtual_bytes(0, size - 1, seed=seed):
            h.update(chunk)
    digest = h.hexdigest()
    with _SHA256_LOCK:
        _SHA256_CACHE[key] = digest
    return digest


def parse_http_range(range_header: str, total_size: int):
    """Parses `Range: bytes=start-end`. Returns (start, end) inclusive, or None if invalid/unsatisfiable."""
    if not range_header:
        return None
    val = range_header.strip()
    if not val.lower().startswith("bytes="):
        return None
    spec = val[6:].split(",")[0].strip()
    if "-" not in spec:
        return None
    s_part, e_part = spec.split("-", 1)
    s_part = s_part.strip()
    e_part = e_part.strip()

    if total_size == 0:
        return "unsatisfiable"

    if s_part == "":
        # Suffix range: bytes=-N
        if not e_part.isdigit():
            return None
        suffix = int(e_part)
        if suffix <= 0:
            return "unsatisfiable"
        start = max(0, total_size - suffix)
        end = total_size - 1
        return (start, end)

    if not s_part.isdigit():
        return None
    start = int(s_part)
    if start >= total_size:
        return "unsatisfiable"

    if e_part == "":
        end = total_size - 1
    else:
        if not e_part.isdigit():
            return None
        end = min(int(e_part), total_size - 1)

    if end < start:
        return "unsatisfiable"
    return (start, end)


class FaultState:
    def __init__(self):
        self.lock = threading.Lock()
        self.counters = {}
        self.active_connections = {}

    def increment(self, key: str) -> int:
        with self.lock:
            val = self.counters.get(key, 0) + 1
            self.counters[key] = val
            return val

    def enter_conn(self, key: str) -> int:
        with self.lock:
            val = self.active_connections.get(key, 0) + 1
            self.active_connections[key] = val
            return val

    def leave_conn(self, key: str):
        with self.lock:
            val = max(0, self.active_connections.get(key, 1) - 1)
            self.active_connections[key] = val


class LotusTestServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address, handler_class):
        self.fault_state = FaultState()
        super().__init__(server_address, handler_class)


class LotusRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        if os.environ.get("LOTUS_TEST_SERVER_VERBOSE") == "1":
            super().log_message(format, *args)

    def setup(self):
        super().setup()
        try:
            self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass

    def _send_json(self, code: int, payload: dict):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _send_error_status(self, code: int, message: str, extra_headers: dict = None):
        body = message.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_HEAD(self):
        self._handle_request(send_body=False)

    def do_GET(self):
        self._handle_request(send_body=True)

    def _handle_request(self, send_body: bool):
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)

        def q_int(name: str, default: int) -> int:
            try:
                return int(qs.get(name, [str(default)])[0])
            except (ValueError, IndexError):
                return default

        def q_float(name: str, default: float) -> float:
            try:
                return float(qs.get(name, [str(default)])[0])
            except (ValueError, IndexError):
                return default

        def q_str(name: str, default: str = "") -> str:
            return qs.get(name, [default])[0]

        if path == "/health":
            self._send_json(200, {"status": "ok", "server": "LotusTestServer"})
            return

        if path.startswith("/sha256/"):
            size_tok = path[len("/sha256/"):]
            try:
                size = parse_size_token(size_tok)
            except ValueError as exc:
                self._send_error_status(400, str(exc))
                return
            seed = q_int("seed", 1)
            digest = compute_virtual_sha256(size, seed=seed)
            self._send_json(200, {
                "size": size,
                "seed": seed,
                "sha256": digest,
                "etag": f'"lotus-v{seed}-{size}"',
            })
            return

        if path == "/fault/416":
            self._send_error_status(416, "Range Not Satisfiable", {"Content-Range": "bytes */1024"})
            return

        if path.startswith("/fault/headers/"):
            size_tok = path[len("/fault/headers/"):]
            target = f"/fault/headers-target/{size_tok}"
            if parsed.query:
                target += "?" + parsed.query
            self.send_response(302)
            self.send_header("Location", target)
            self.send_header("Set-Cookie", "lotus_redirect=verified; Path=/")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if path.startswith("/fault/headers-target/"):
            size_tok = path[len("/fault/headers-target/"):]
            ua = self.headers.get("User-Agent", "")
            ref = self.headers.get("Referer", "")
            cookie = self.headers.get("Cookie", "")
            token = self.headers.get("X-Lotus-Token", "")
            if "LotusCustomUA" not in ua or "lotus.example" not in ref or "session=abc123" not in cookie or token != "secret-42":
                self._send_error_status(
                    403,
                    f"Header validation failed: UA={ua!r}, Referer={ref!r}, Cookie={cookie!r}, Token={token!r}",
                )
                return
            size = parse_size_token(size_tok)
            self._serve_virtual_file(size=size, seed=q_int("seed", 1), supports_range=True, send_body=send_body, filename=f"headers_{size_tok}.bin")
            return

        if path.startswith("/no-range/"):
            size_tok = path[len("/no-range/"):]
            size = parse_size_token(size_tok)
            self._serve_virtual_file(
                size=size,
                seed=q_int("seed", 1),
                supports_range=False,
                send_body=send_body,
                filename=f"norange_{size_tok}.bin",
                conn_rate_kbps=q_float("conn_rate_kbps", 0.0),
            )
            return

        if path.startswith("/fault/429/"):
            size_tok = path[len("/fault/429/"):]
            size = parse_size_token(size_tok)
            fault_id = q_str("id", "default-429")
            fail_count = q_int("fail_count", 3)
            retry_after = q_str("retry_after", "1")
            max_conn = q_int("max_conn", 0)
            is_probe = (self.headers.get("Range", "").strip() == "bytes=0-0")

            if not is_probe:
                if max_conn > 0:
                    active = self.server.fault_state.enter_conn(f"429conn:{fault_id}")
                    try:
                        if active > max_conn:
                            self._send_error_status(429, "Too Many Concurrent Requests", {"Retry-After": retry_after})
                            return
                        self._serve_virtual_file(
                            size=size,
                            seed=q_int("seed", 1),
                            supports_range=True,
                            send_body=send_body,
                            filename=f"ratelimit_{size_tok}.bin",
                            conn_rate_kbps=q_float("conn_rate_kbps", 0.0),
                        )
                    finally:
                        self.server.fault_state.leave_conn(f"429conn:{fault_id}")
                    return
                else:
                    n = self.server.fault_state.increment(f"429:{fault_id}")
                    if n <= fail_count:
                        self._send_error_status(429, "Too Many Requests", {"Retry-After": retry_after})
                        return

            self._serve_virtual_file(
                size=size,
                seed=q_int("seed", 1),
                supports_range=True,
                send_body=send_body,
                filename=f"ratelimit_{size_tok}.bin",
                conn_rate_kbps=q_float("conn_rate_kbps", 0.0),
            )
            return

        if path.startswith("/fault/503/"):
            size_tok = path[len("/fault/503/"):]
            size = parse_size_token(size_tok)
            fault_id = q_str("id", "default-503")
            fail_count = q_int("fail_count", 2)
            retry_after = q_str("retry_after", "1")
            is_probe = (self.headers.get("Range", "").strip() == "bytes=0-0")
            if not is_probe:
                n = self.server.fault_state.increment(f"503:{fault_id}")
                if n <= fail_count:
                    self._send_error_status(503, "Service Temporarily Unavailable", {"Retry-After": retry_after})
                    return
            self._serve_virtual_file(size=size, seed=q_int("seed", 1), supports_range=True, send_body=send_body, filename=f"err503_{size_tok}.bin")
            return

        if path.startswith("/fault/drop/"):
            size_tok = path[len("/fault/drop/"):]
            size = parse_size_token(size_tok)
            fault_id = q_str("id", "default-drop")
            drops = q_int("drops", 2)
            drop_after_bytes = q_int("drop_after_kb", 256) * 1024
            is_probe = (self.headers.get("Range", "").strip() == "bytes=0-0")
            should_drop = False
            if not is_probe:
                n = self.server.fault_state.increment(f"drop:{fault_id}")
                should_drop = (n <= drops)
            self._serve_virtual_file(
                size=size,
                seed=q_int("seed", 1),
                supports_range=True,
                send_body=send_body,
                filename=f"drop_{size_tok}.bin",
                drop_after_bytes=drop_after_bytes if should_drop else None,
            )
            return

        if path.startswith("/fault/etag-change/"):
            size_tok = path[len("/fault/etag-change/"):]
            size = parse_size_token(size_tok)
            fault_id = q_str("id", "default-etag")
            switch_after = q_int("switch_after", 2)
            mode = q_str("mode", "ifrange")  # "ifrange" or "etag206"
            n = self.server.fault_state.increment(f"etag:{fault_id}")
            seed = 1 if n <= switch_after else 2
            last_mod = LAST_MODIFIED_V1 if seed == 1 else LAST_MODIFIED_V2
            self._serve_virtual_file(
                size=size,
                seed=seed,
                supports_range=True,
                send_body=send_body,
                filename=f"etag_{size_tok}.bin",
                last_modified=last_mod,
                enforce_if_range=(mode == "ifrange"),
            )
            return

        if path.startswith("/files/"):
            size_tok = path[len("/files/"):]
            try:
                size = parse_size_token(size_tok)
            except ValueError as exc:
                self._send_error_status(400, str(exc))
                return
            self._serve_virtual_file(
                size=size,
                seed=q_int("seed", 1),
                supports_range=True,
                send_body=send_body,
                filename=q_str("name", f"lotus_{size_tok}.bin"),
                conn_rate_kbps=q_float("conn_rate_kbps", 0.0),
            )
            return

        self._send_error_status(404, f"Unknown endpoint: {path}")

    def _serve_virtual_file(
        self,
        size: int,
        seed: int,
        supports_range: bool,
        send_body: bool,
        filename: str,
        last_modified: str = LAST_MODIFIED_V1,
        enforce_if_range: bool = True,
        conn_rate_kbps: float = 0.0,
        drop_after_bytes: int = None,
    ):
        etag = f'"lotus-v{seed}-{size}"'
        range_header = self.headers.get("Range")
        if_range = self.headers.get("If-Range")

        use_range = supports_range and bool(range_header)
        if use_range and enforce_if_range and if_range:
            trimmed = if_range.strip()
            if trimmed != etag and trimmed != last_modified:
                # RFC 9110 §13.1.5: If-Range mismatch -> ignore Range and serve full 200 OK
                use_range = False

        if use_range:
            parsed_range = parse_http_range(range_header, size)
            if parsed_range == "unsatisfiable":
                self._send_error_status(416, "Range Not Satisfiable", {"Content-Range": f"bytes */{size}"})
                return
            if parsed_range is not None:
                start, end = parsed_range
                content_length = (end - start) + 1
                self.send_response(206)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                self.send_header("Content-Length", str(content_length))
                self.send_header("ETag", etag)
                self.send_header("Last-Modified", last_modified)
                self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                if send_body:
                    self._stream_range(start, end, seed, conn_rate_kbps, drop_after_bytes)
                return

        # Full 200 OK response
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        if supports_range:
            self.send_header("Accept-Ranges", "bytes")
        else:
            self.send_header("Accept-Ranges", "none")
        self.send_header("Content-Length", str(size))
        self.send_header("ETag", etag)
        self.send_header("Last-Modified", last_modified)
        self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        if send_body and size > 0:
            self._stream_range(0, size - 1, seed, conn_rate_kbps, drop_after_bytes)

    def _stream_range(self, start: int, end: int, seed: int, conn_rate_kbps: float, drop_after_bytes: int):
        rate_bps = conn_rate_kbps * 1024.0 if conn_rate_kbps > 0 else 0.0
        sent = 0
        t0 = time.monotonic()

        try:
            for chunk in iter_virtual_bytes(start, end, seed=seed):
                if drop_after_bytes is not None and sent >= drop_after_bytes:
                    # Abruptly close TCP socket to simulate mid-stream network drop
                    self.close_connection = True
                    try:
                        self.connection.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                    self.connection.close()
                    return

                data = chunk
                if drop_after_bytes is not None and sent + len(data) > drop_after_bytes:
                    data = data[: drop_after_bytes - sent]

                self.wfile.write(data)
                sent += len(data)

                if drop_after_bytes is not None and sent >= drop_after_bytes:
                    self.wfile.flush()
                    self.close_connection = True
                    try:
                        self.connection.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                    self.connection.close()
                    return

                if rate_bps > 0:
                    expected_elapsed = sent / rate_bps
                    actual_elapsed = time.monotonic() - t0
                    sleep_time = expected_elapsed - actual_elapsed
                    if sleep_time > 0.002:
                        time.sleep(sleep_time)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
            self.close_connection = True


def main():
    parser = argparse.ArgumentParser(description="Lotus Download HTTP Test & Fault-Injection Server")
    parser.add_argument("--host", default="127.0.0.1", help="Bind address (use 0.0.0.0 for LAN iPhone testing)")
    parser.add_argument("--port", type=int, default=18080, help="Listen port")
    args = parser.parse_args()

    server = LotusTestServer((args.host, args.port), LotusRequestHandler)
    print(f"LotusTestServer listening on http://{args.host}:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
